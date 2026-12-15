Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Catalog.psm1') -DisableNameChecking

function Assert-UniqueConfigNames {
    param([string] $Name, [string[]] $Values)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($value in $Values) {
        if ([string]::IsNullOrWhiteSpace($value) -or $value -cne $value.Trim()) {
            throw "Empty or space-padded value in $Name."
        }
        if (-not $seen.Add($value)) { throw "Duplicate value '$value' in $Name." }
    }
}

function New-CustomConfigPreview {
    <#
    .SYNOPSIS
        Validate and describe the requested configuration without reading or acting on an image.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [hashtable] $Settings,
        [Parameter(Mandatory)] $CatalogProfile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [AllowEmptyCollection()] [string[]] $DefaultsUsed = @()
    )

    $editions = @($Settings['editions']['keep'])
    Assert-UniqueConfigNames -Name 'editions.keep' -Values $editions
    if ($editions.Count -eq 0 -or ($editions.Count -gt 1 -and $editions -contains '*')) {
        throw "editions.keep must select named editions or '*' on its own."
    }

    $languages = $Settings['languages']
    $keep = @($languages['keep'])
    Assert-UniqueConfigNames -Name 'languages.keep' -Values $keep
    if ($languages['removeOthers'] -and $keep.Count -eq 0) {
        throw 'languages.removeOthers requires at least one locale to keep.'
    }

    $cleanup = $Settings['cleanup']
    if ($cleanup['resetBase'] -and -not $cleanup['startComponentCleanup']) {
        if ('cleanup.resetBase' -in $DefaultsUsed) {
            throw 'cleanup.resetBase defaults to true. Set it to false when disabling component cleanup.'
        }
        throw 'cleanup.resetBase requires cleanup.startComponentCleanup.'
    }

    $unattend = $Settings['unattend']
    if ($unattend['enabled'] -and (-not $unattend['localAccount'] -or
        [string]::IsNullOrWhiteSpace([string]$unattend['localAccount']['name']))) {
        throw 'unattend.enabled requires a named local account in the current builder.'
    }

    $packaging = $Settings['packaging']
    if ($packaging['mode'] -eq 'esd' -and $null -ne $packaging['splitOverGb']) {
        if ('packaging.splitOverGb' -in $DefaultsUsed) {
            throw 'ESD output cannot be split into SWM. Disable the inherited WIM split threshold with packaging.splitOverGb: null.'
        }
        throw 'ESD output cannot be split into SWM. Set packaging.splitOverGb to null or select WIM.'
    }

    $updates = $Settings['updates']
    $postInstall = $Settings['postInstall']
    $catalog = $Settings['catalog']
    $selection = Resolve-CatalogSelection -Entries $Entries -Profile $CatalogProfile `
        -Include @($catalog['include']) -Exclude @($catalog['exclude'])

    $decisions = @($selection.Decisions | ForEach-Object {
        $status = if ($_.Selected) { 'planned' } else { 'skipped' }
        $reason = $_.Reason
        if ($_.Selected -and $_.Phase -eq 'postinstall' -and -not $postInstall['enabled']) {
            $status = 'skipped'
            $reason += '; postInstall.enabled is false'
        }
        elseif ($_.Selected -and ($_.Type -eq 'feature' -or
            ($_.Phase -eq 'postinstall' -and $_.Type -notin 'registry', 'service'))) {
            $status = 'unavailable'
            $reason += '; no implementation for this operation and phase'
        }
        [pscustomobject][ordered]@{
            Id = $_.Id
            Type = $_.Type
            Phase = $_.Phase
            SelectedByConfig = $_.Selected
            Status = $status
            Reason = $reason
            Applicability = 'unchecked'
            Applied = $false
        }
    })

    # Only expose effective selectors and operation states. Never emit the underlying
    # config, executable payloads, raw registry values or unattended credentials.
    return [pscustomobject][ordered]@{
        Mode = 'config-preview'
        Execution = 'unavailable'
        ImageApplicability = 'unchecked'
        Applied = 0
        Verified = 0
        DefaultsUsed = @($DefaultsUsed | Sort-Object)
        EditionSelection = $editions
        RequestedLanguageKeep = $keep
        Catalog = [pscustomobject][ordered]@{
            Profile = [string]$CatalogProfile.Name
            Selected = $selection.Selected.Count
            Planned = @($decisions | Where-Object { $_.Status -eq 'planned' }).Count
            Skipped = @($decisions | Where-Object { $_.Status -eq 'skipped' }).Count
            Unavailable = @($decisions | Where-Object { $_.Status -eq 'unavailable' }).Count
            Decisions = $decisions
        }
        Options = @(
            [pscustomobject]@{ Group = 'editions'; Requested = $true; State = 'planned'; Reason = 'Edition selectors were validated. No image inventory was checked.' }
            [pscustomobject]@{
                Group = 'updates'
                Requested = [pscustomobject][ordered]@{
                    Required = [bool]$updates['required']
                    DotNet = [bool]$updates['applyDotNet']
                    SafeOsDynamicUpdate = [bool]$updates['applySafeOsDynamicUpdate']
                    SetupDynamicUpdate = [bool]$updates['applySetupDynamicUpdate']
                }
                State = 'unavailable'
                Reason = 'Package identity, applicability and checkpoint verification are not available in this checkpoint.'
            }
            [pscustomobject]@{ Group = 'languages'; Requested = [bool]$languages['removeOthers']; State = 'unavailable'; Reason = 'The retained packs and current UI language require image inventory.' }
            [pscustomobject]@{
                Group = 'cleanup'
                Requested = [pscustomobject][ordered]@{
                    StartComponentCleanup = [bool]$cleanup['startComponentCleanup']
                    ResetBase = [bool]$cleanup['resetBase']
                }
                State = 'unavailable'
                Reason = 'No component-store edits are enabled.'
            }
            [pscustomobject]@{ Group = 'winre'; Requested = [bool]$Settings['winre']['service']; State = 'unavailable'; Reason = 'Recovery servicing is not enabled.' }
            [pscustomobject]@{
                Group = 'setup'
                Requested = [pscustomobject][ordered]@{
                    Unattend = [bool]$unattend['enabled']
                    PostInstall = [bool]$postInstall['enabled']
                    WriteSetupComplete = [bool]$postInstall['writeSetupComplete']
                }
                State = 'unavailable'
                Reason = 'The builder will not generate answer files or post-install actions in this checkpoint.'
            }
            [pscustomobject]@{
                Group = 'packaging'
                Requested = [pscustomobject][ordered]@{ Mode = [string]$packaging['mode']; SplitOverGb = $packaging['splitOverGb'] }
                State = 'unavailable'
                Reason = 'Only the unchanged ISO repack is enabled, not custom format, compression or splitting.'
            }
            [pscustomobject]@{
                Group = 'verification'
                Requested = [pscustomobject][ordered]@{
                    OfflineAssertions = [bool]$Settings['verify']['offlineAssertions']
                    FailOnAssertionMismatch = [bool]$Settings['verify']['failOnAssertionMismatch']
                }
                State = 'unavailable'
                Reason = 'A configuration preview cannot inspect a finished custom image.'
            }
            [pscustomobject]@{ Group = 'resume'; Requested = [bool]$Settings['build']['resume']; State = 'unavailable'; Reason = 'Custom work has not been verified safe to resume.' }
        )
    }
}

Export-ModuleMember -Function New-CustomConfigPreview
