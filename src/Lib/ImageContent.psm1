<#
.SYNOPSIS
    Plans which provisioned apps, capabilities and language packages leave the image.

.DESCRIPTION
    Pure planning over records shaped like Get-AppxProvisionedPackage, Get-WindowsCapability
    and Get-WindowsPackage output, so every decision is testable without a mounted image and
    the DISM calls stay in the stage that owns them.

    Two rules do the real work here.

    A target that is absent, or already removed, is not-applicable rather than failed. That
    is what lets one catalog serve every Windows release: an app that this build of Windows
    never shipped is simply nothing to do.

    The same package is never planned twice. Two catalog entries can legitimately match one
    package (a wildcard and a specific name, say), and removing it twice would report a
    failure on the second attempt that means nothing at all.
#>

Set-StrictMode -Version Latest

function Resolve-AppxRemovalPlan {
    <#
    .SYNOPSIS
        Matches appx catalog entries against the image's provisioned packages.

    .OUTPUTS
        Remove: one record per package, carrying the entry id that selected it so the build
        report can attribute the removal. NotApplicable: the entries that matched nothing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Provisioned,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries
    )

    $packages = @($Provisioned)
    $remove = @()
    $notApplicable = @()
    $alreadyPlanned = @{}

    foreach ($entry in @($Entries)) {
        $pattern = [string]$entry['packageFamily']
        $matched = $false

        foreach ($package in $packages) {
            if ([string]$package.DisplayName -notlike $pattern) { continue }
            $matched = $true

            $key = [string]$package.PackageName
            if ($alreadyPlanned.ContainsKey($key)) { continue }
            $alreadyPlanned[$key] = $true

            $remove += [pscustomobject]@{
                EntryId = [string]$entry['id']
                Package = $package
            }
        }

        if (-not $matched) { $notApplicable += $entry }
    }

    return [pscustomobject]@{
        Remove        = $remove
        NotApplicable = $notApplicable
    }
}

function Resolve-CapabilityRemovalPlan {
    <#
    .SYNOPSIS
        Matches capability catalog entries against the image's capabilities.

    .DESCRIPTION
        Only capabilities reporting State 'Installed' are planned for removal. A capability
        that is already NotPresent has nothing to remove, and asking DISM to remove it just
        produces a failure that carries no information.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Capabilities,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries
    )

    $available = @($Capabilities)
    $remove = @()
    $notApplicable = @()
    $alreadyPlanned = @{}

    foreach ($entry in @($Entries)) {
        if ($entry['type'] -eq 'feature') {
            throw ("Optional feature '{0}' ({1} {2}) is not supported by capability removal." -f
                $entry['id'], $entry['state'], $entry['name'])
        }

        $pattern = [string]$entry['name']
        $matchedInstalled = $false

        foreach ($capability in $available) {
            if ([string]$capability.Name -notlike $pattern) { continue }
            if ([string]$capability.State -ne 'Installed') { continue }
            $matchedInstalled = $true

            $key = [string]$capability.Name
            if ($alreadyPlanned.ContainsKey($key)) { continue }
            $alreadyPlanned[$key] = $true

            $remove += [pscustomobject]@{
                EntryId    = [string]$entry['id']
                Capability = $capability
            }
        }

        if (-not $matchedInstalled) { $notApplicable += $entry }
    }

    return [pscustomobject]@{
        Remove        = $remove
        NotApplicable = $notApplicable
    }
}

function Get-PackageLanguage {
    <#
    .SYNOPSIS
        The locale a package belongs to, or empty when it is not language-specific.

    .DESCRIPTION
        Package identities look like
            Name~PublicKeyToken~Architecture~Language~Version
        so the language field is usually the fourth segment. Language feature packages leave
        that field empty and carry the locale inside the name instead, which is the second
        form handled here.

        Returning empty for anything unrecognised is the safety property that matters: the
        caller never removes a package whose locale it could not read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $PackageName)

    if ([string]::IsNullOrWhiteSpace($PackageName)) { return '' }

    $segments = $PackageName -split '~'

    if ($segments.Count -ge 4) {
        $field = [string]$segments[3]
        if ($field -and $field -ne 'neutral' -and $field -match '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})+$') {
            return $field
        }
    }

    # Language feature packages: ...-LanguageFeatures-Basic-de-de-Package~...
    if ($segments[0] -match '-([A-Za-z]{2,3}-[A-Za-z]{2,4})-Package$') {
        return $Matches[1]
    }

    return ''
}

function Resolve-LanguageRemovalPlan {
    <#
    .SYNOPSIS
        Decides which language packages leave the image.

    .DESCRIPTION
        Only installed packages that look like language packages and carry a readable locale
        are ever considered. A cumulative update package is not a language pack, and removing one
        because its name happened to parse would be unrecoverable.

        Re-adding a language later needs the full checkpoint chain plus the target cumulative
        update, so this is a one-way door in practice.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Packages,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Keep
    )

    $keepList = @($Keep)
    if ($keepList.Count -eq 0) {
        throw ('languages.keep is empty. That would strip every language from the image, ' +
            'including the one Setup needs to display itself.')
    }

    $keepLookup = @{}
    foreach ($locale in $keepList) { $keepLookup[([string]$locale).ToLowerInvariant()] = $true }

    $remove = @()
    $keptLanguagePack = $false

    foreach ($package in @($Packages)) {
        $name = [string]$package.PackageName

        # Name guard first: only packages that are actually language content qualify.
        if ($name -notmatch 'LanguagePack|LanguageFeatures|LanguageExperience') { continue }

        $language = Get-PackageLanguage -PackageName $name
        if ([string]::IsNullOrEmpty($language)) { continue }
        $state = ([pscustomobject]$package).PSObject.Properties['PackageState']
        if (-not $state -or [string]$state.Value -ne 'Installed') { continue }

        if ($keepLookup.ContainsKey($language.ToLowerInvariant())) {
            # A matching feature (e.g. speech) alone cannot retain a display language.
            if ($name -match '^Microsoft-Windows-Client-LanguagePack-Package~') { $keptLanguagePack = $true }
            continue
        }

        $remove += [pscustomobject]@{
            PackageName = $name
            Language    = $language
            Package     = $package
        }
    }

    if ($remove.Count -gt 0 -and -not $keptLanguagePack) {
        throw ("No installed client language pack matches languages.keep ({0}); refusing language removal." -f ($keepList -join ', '))
    }

    return [pscustomobject]@{
        Remove = $remove
        Keep   = [string[]]$keepList
    }
}

Export-ModuleMember -Function @(
    'Resolve-AppxRemovalPlan',
    'Resolve-CapabilityRemovalPlan',
    'Resolve-LanguageRemovalPlan',
    'Get-PackageLanguage'
)
