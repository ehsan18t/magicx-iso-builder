<#
.SYNOPSIS
    Loads, validates and filters the tweak catalog.

.DESCRIPTION
    The engine holds no knowledge of any specific tweak. Everything it does comes from
    catalog entries, which is what makes the builder version-agnostic: an entry that does
    not apply to the image in front of it is reported as not-applicable rather than failing.

    Two failures are deliberately loud and happen at load time, before anything is mounted:
    a schema-invalid entry, and an entry targeting a protected service. Both are cheap to
    catch here and expensive to discover on a machine that will not boot.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -DisableNameChecking

# Services that no catalog entry may touch, at any tier, for any reason.
#
# This is a hardcoded guard rather than catalog data on purpose: the whole point is that a
# mistake in the catalog cannot reach it. Offline service editing has no primary Microsoft
# documentation, a wrong Start value produces an image that fails to boot with no error at
# build time, and the aggressive tier is exactly where someone will eventually paste a list
# from a forum.
$script:ProtectedServices = @(
    # Boot, RPC, PnP, profiles, logging. Disabling any of these produces an unbootable or
    # unlogonable image.
    'DcomLaunch', 'RpcSs', 'RpcEptMapper', 'PlugPlay', 'Power', 'ProfSvc', 'EventLog',
    'EventSystem', 'SamSs', 'LSM', 'UserManager', 'SystemEventsBroker',
    'CoreMessagingRegistrar', 'BrokerInfrastructure', 'Schedule', 'DeviceInstall',
    'DsmSvc', 'StorSvc', 'gpsvc', 'Winmgmt', 'CryptSvc', 'KeyIso',

    # Network baseline. mpssvc is the Windows Firewall service: disabling it does not
    # "turn off the firewall", it breaks the filtering platform the network stack sits on.
    'BFE', 'mpssvc', 'nsi', 'Dhcp', 'Dnscache', 'NlaSvc', 'netprofm',

    # The serviceability floor chosen for this project: Windows Update and Defender keep
    # working. TrustedInstaller is the servicing stack itself, so disabling it breaks every
    # future update as well as the build's own /Add-Package.
    'TrustedInstaller', 'wuauserv', 'BITS', 'UsoSvc', 'WaaSMedicSvc',
    'WinDefend', 'SecurityHealthService', 'wscsvc',

    # Store and App Installer are kept by decision, and these are what they run on.
    'AppXSvc', 'ClipSVC', 'StateRepository', 'InstallService', 'TokenBroker', 'LicenseManager'
)

function Get-ProtectedServiceName {
    <#
    .SYNOPSIS
        The services no catalog entry may target.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    return , ([string[]]$script:ProtectedServices)
}

function Test-ProtectedService {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Name)

    foreach ($p in $script:ProtectedServices) {
        if ($p -ieq $Name) { return $true }
    }
    return $false
}

function Import-Catalog {
    <#
    .SYNOPSIS
        Loads every catalog file in a directory, validates it, and returns a flat entry list.

    .DESCRIPTION
        Validation happens against the file as loaded, before SourceFile is attached, so the
        schema can keep additionalProperties false and still catch a misspelled key.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [string] $SchemaPath
    )

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "Catalog directory not found: $Directory"
    }

    $schema = Read-JsonFile -Path $SchemaPath
    $all = New-Object System.Collections.Generic.List[object]
    $seen = @{}

    foreach ($file in (Get-ChildItem -LiteralPath $Directory -Filter '*.json' -File | Sort-Object Name)) {
        $doc = Read-JsonFile -Path $file.FullName -RequireUniqueObject

        $violations = @(Test-JsonSchema -Data $doc -Schema $schema)
        if ($violations.Count -gt 0) {
            $shown = $violations | Select-Object -First 5
            $more = if ($violations.Count -gt 5) { "`n  ... and $($violations.Count - 5) more" } else { '' }
            throw ("Catalog file '$($file.Name)' failed validation with $($violations.Count) problem(s):`n  " +
                ($shown -join "`n  ") + $more)
        }

        foreach ($entry in @($doc['entries'])) {
            $id = [string]$entry['id']

            if ($seen.ContainsKey($id)) {
                throw "Duplicate catalog entry id '$id': defined in both '$($seen[$id])' and '$($file.Name)'."
            }
            $seen[$id] = $file.Name

            if ($entry['type'] -eq 'service') {
                $svc = [string]$entry['name']
                if (Test-ProtectedService -Name $svc) {
                    throw ("Catalog entry '$id' in '$($file.Name)' targets the protected service '$svc'. " +
                        'Protected services cannot be changed by any entry at any tier, because a wrong ' +
                        'Start value there produces an image that fails to boot or to service itself.')
                }
            }

            $entry['SourceFile'] = $file.FullName
            $all.Add($entry)
        }
    }

    return $all.ToArray()
}

function Test-EntryAppliesToImage {
    <#
    .SYNOPSIS
        Whether an entry's applicability filters match this image.

    .DESCRIPTION
        Absent or null bounds mean unbounded. This is the mechanism that lets one catalog
        serve every Windows version: an entry that does not apply is simply not selected.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] $Entry,
        [Parameter(Mandatory)] [int] $ImageBuild,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition
    )

    if (-not $Entry.Contains('applies') -or $null -eq $Entry['applies']) { return $true }
    $applies = $Entry['applies']

    if ($applies.Contains('minBuild') -and $null -ne $applies['minBuild']) {
        if ($ImageBuild -lt [int]$applies['minBuild']) { return $false }
    }
    if ($applies.Contains('maxBuild') -and $null -ne $applies['maxBuild']) {
        if ($ImageBuild -gt [int]$applies['maxBuild']) { return $false }
    }

    if ($applies.Contains('editions') -and $null -ne $applies['editions']) {
        $patterns = @($applies['editions'])
        if ($patterns.Count -gt 0) {
            $matched = $false
            foreach ($p in $patterns) {
                if ($Edition -like [string]$p) { $matched = $true; break }
            }
            if (-not $matched) { return $false }
        }
    }

    return $true
}

function Get-CatalogOverrides {
    param([hashtable] $Known, [string] $Scope, [string[]] $Include, [string[]] $Exclude)

    $overrides = @{}
    foreach ($action in 'include', 'exclude') {
        $ids = if ($action -eq 'include') { $Include } else { $Exclude }
        foreach ($id in $ids) {
            if (-not $Known.ContainsKey($id)) {
                throw "Unknown catalog id '$id' in $Scope.$action."
            }
            if ($overrides[$id] -eq $action) {
                throw "Duplicate catalog id '$id' in $Scope.$action."
            }
            if ($overrides.ContainsKey($id)) {
                throw "Conflicting catalog id '$id' in both $Scope.include and $Scope.exclude."
            }
            $overrides[$id] = $action
        }
    }
    return $overrides
}

function Resolve-CatalogSelection {
    <#
    .SYNOPSIS
        Validates the requested choices and previews them in catalog order, without an image.

    .DESCRIPTION
        Explicit config choices override profile choices, which override tier membership.
        Both scopes must be internally consistent, even where one overrides the other.
        Selected entries are requests only. Phase, build and edition still have to match
        when Select-CatalogEntries receives the effective Include and Exclude lists.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [Alias('Profile')] $CatalogProfile,
        [string[]] $Include = @(),
        [string[]] $Exclude = @()
    )

    $tiers = @{}
    foreach ($tier in $CatalogProfile.Tiers) {
        if ($tier -notin 'safe', 'moderate', 'aggressive') { throw "Unknown profile tier '$tier'." }
        if ($tiers.ContainsKey($tier)) { throw "Duplicate profile tier '$tier'." }
        $tiers[$tier] = $true
    }

    $known = @{}
    foreach ($entry in $Entries) {
        if ($known.ContainsKey($entry.id)) { throw "Duplicate catalog entry id '$($entry.id)'." }
        $known[$entry.id] = $true
    }
    $defaults = Get-CatalogOverrides $known 'profile' $CatalogProfile.Include $CatalogProfile.Exclude
    $config = Get-CatalogOverrides $known 'catalog' $Include $Exclude

    $explicit = @{ include = New-Object 'System.Collections.Generic.List[string]'
                   exclude = New-Object 'System.Collections.Generic.List[string]' }
    $selected = New-Object System.Collections.Generic.List[object]
    $decisions = foreach ($entry in $Entries) {
        $id = $entry.id
        $action = $defaults[$id]
        $reason = "profile.$action"
        if ($config.ContainsKey($id)) {
            $action = $config[$id]
            $reason = "catalog.$action"
            if ($defaults.ContainsKey($id) -and $defaults[$id] -ne $action) {
                $reason += " overrides profile.$($defaults[$id])"
            }
        }
        if ($action) {
            $explicit[$action].Add($id)
            $requested = $action -eq 'include'
        } else {
            $requested = $tiers.ContainsKey($entry.tier)
            $reason = if ($requested) { "Profile includes tier '$($entry.tier)'" }
                      else { "Profile omits tier '$($entry.tier)'" }
        }
        if ($requested) { $selected.Add($entry) }
        [pscustomobject]@{
            Id = $id; Type = $entry.type; Tier = $entry.tier; Phase = $entry.phase
            Selected = $requested; Reason = $reason; Applicability = 'unverified'
        }
    }

    return [pscustomobject]@{
        Decisions = @($decisions)
        Selected  = $selected.ToArray()
        Include   = $explicit.include.ToArray()
        Exclude   = $explicit.exclude.ToArray()
    }
}

function Select-CatalogEntries {
    <#
    .SYNOPSIS
        Filters catalog entries for one phase of one build.

    .DESCRIPTION
        Precedence, highest first:
          1. Applicability. An entry that does not apply to this image is never selected,
             not even by Include, because it has nothing to act on.
          2. Exclude. Always wins over Include.
          3. Include. Overrides the tier selection only.
          4. Tier membership.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [AllowEmptyCollection()] [string[]] $Tiers = @(),
        [AllowEmptyCollection()] [string[]] $Include = @(),
        [AllowEmptyCollection()] [string[]] $Exclude = @(),
        [Parameter(Mandatory)] [int] $ImageBuild,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition,
        [Parameter(Mandatory)] [ValidateSet('offline', 'postinstall')] [string] $Phase
    )

    $selected = New-Object System.Collections.Generic.List[object]

    foreach ($entry in @($Entries)) {
        if ([string]$entry['phase'] -ne $Phase) { continue }

        if (-not (Test-EntryAppliesToImage -Entry $entry -ImageBuild $ImageBuild -Edition $Edition)) { continue }

        $id = [string]$entry['id']
        if ($Exclude -contains $id) { continue }

        if ($Include -contains $id) {
            $selected.Add($entry)
            continue
        }

        if ($Tiers -contains [string]$entry['tier']) {
            $selected.Add($entry)
        }
    }

    return $selected.ToArray()
}

Export-ModuleMember -Function @(
    'Import-Catalog',
    'Resolve-CatalogSelection',
    'Select-CatalogEntries',
    'Get-ProtectedServiceName',
    'Test-ProtectedService',
    'Test-EntryAppliesToImage'
)
