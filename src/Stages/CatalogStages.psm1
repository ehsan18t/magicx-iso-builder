<#
.SYNOPSIS
    Stage factory for everything applied to the mounted image: removals, registry, services,
    the post-install payload, WinRE servicing, and component cleanup.

.DESCRIPTION
    Order inside the mount is fixed and deliberate:

        1. appx, capabilities and language packs come out
        2. registry and service values go in
        3. the post-install payload is written
        4. winre.wim is serviced and cleaned
        5. /StartComponentCleanup /ResetBase runs last

    Removals must precede cleanup so the cleanup purges what they orphaned. Cleanup must
    follow the cumulative update, which happened in the previous stage, so it also purges
    what the update superseded. That ordering is where the size reduction actually comes
    from; cleaning first, as an online-system habit suggests, mostly cleans nothing.

    Registry hives are unloaded before the image is unmounted. A hive left loaded holds the
    image open, and the unmount then fails with an error that points nowhere near the cause.
#>

Set-StrictMode -Version Latest

$libRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib'
Import-Module (Join-Path $libRoot 'StageRunner.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Catalog.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'OfflineHive.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'RegistryApplier.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'ImageContent.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'PostInstall.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Report.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Dism.psm1') -DisableNameChecking

function Invoke-OfflineRegistryPass {
    <#
    .SYNOPSIS
        Loads every available hive, applies registry and service entries, unloads them all.

    .DESCRIPTION
        The unload runs in a finally block for each hive that was actually loaded. Leaving
        one loaded blocks the image unmount and wedges DISM for the whole machine.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RegistryEntries,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ServiceEntries,
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition
    )

    $hiveFiles = Get-HiveFilePath -MountPath $MountPath
    $prefix = 'MAGICX_' + [guid]::NewGuid().ToString('n').Substring(0, 8)
    $mounted = @{}

    try {
        foreach ($hive in @('SOFTWARE', 'SYSTEM', 'DEFAULT', 'DEFAULTUSER')) {
            $file = [string]$hiveFiles[$hive]
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
                Write-Host "    hive $hive not present in this image; entries for it will be reported not applicable"
                continue
            }

            $mountName = "${prefix}_$hive"
            Mount-OfflineHive -HivePath $file -MountName $mountName | Out-Null
            $mounted[$hive] = $mountName
        }

        if (@($RegistryEntries).Count -gt 0) {
            Write-Host "    applying $(@($RegistryEntries).Count) registry entry(ies)"
            Invoke-RegistryEntries -Entries $RegistryEntries -HiveMounts $mounted -Report $Report -Edition $Edition
        }

        if (@($ServiceEntries).Count -gt 0) {
            if ($mounted.ContainsKey('SYSTEM')) {
                Write-Host "    applying $(@($ServiceEntries).Count) service entry(ies)"
                Invoke-ServiceEntries -Entries $ServiceEntries -SystemMountName $mounted['SYSTEM'] -Report $Report -Edition $Edition
            }
            else {
                foreach ($entry in $ServiceEntries) {
                    Add-EntryOutcome -Report $Report -Id ([string]$entry['id']) -Type 'service' `
                        -Status 'skipped-not-applicable' -Edition $Edition -Detail 'SYSTEM hive not present in this image.'
                }
            }
        }
    }
    finally {
        foreach ($hive in @($mounted.Keys)) {
            try {
                Dismount-OfflineHive -MountName $mounted[$hive]
            }
            catch {
                # Surfaced rather than swallowed: the unmount that follows is about to fail
                # and this is the real reason why.
                Write-Warning "Failed to unload hive $hive : $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-ImageRemoval {
    <#
    .SYNOPSIS
        Removes provisioned apps, capabilities and language packages from a mounted image.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountPath,
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $AppxEntries,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $CapabilityEntries,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition
    )

    $report = $Context.Report

    # --- provisioned apps ---------------------------------------------------
    if (@($AppxEntries).Count -gt 0) {
        $provisioned = @(Get-AppxProvisionedPackage -Path $MountPath -ErrorAction Stop)
        $plan = Resolve-AppxRemovalPlan -Provisioned $provisioned -Entries $AppxEntries

        foreach ($entry in $plan.NotApplicable) {
            Add-EntryOutcome -Report $report -Id ([string]$entry['id']) -Type 'appx' `
                -Status 'skipped-not-applicable' -Edition $Edition -Detail 'No provisioned package matches in this image.'
        }

        foreach ($item in $plan.Remove) {
            try {
                Remove-AppxProvisionedPackage -Path $MountPath -PackageName $item.Package.PackageName -ErrorAction Stop | Out-Null
                Add-EntryOutcome -Report $report -Id $item.EntryId -Type 'appx' `
                    -Status 'applied' -Edition $Edition -Detail ([string]$item.Package.DisplayName)
            }
            catch {
                Add-EntryOutcome -Report $report -Id $item.EntryId -Type 'appx' `
                    -Status 'failed' -Edition $Edition -Detail $_.Exception.Message
            }
        }
    }

    # --- capabilities and features on demand --------------------------------
    if (@($CapabilityEntries).Count -gt 0) {
        $capabilities = @(Get-WindowsCapability -Path $MountPath -ErrorAction Stop)
        $plan = Resolve-CapabilityRemovalPlan -Capabilities $capabilities -Entries $CapabilityEntries

        foreach ($entry in $plan.NotApplicable) {
            Add-EntryOutcome -Report $report -Id ([string]$entry['id']) -Type 'capability' `
                -Status 'skipped-not-applicable' -Edition $Edition -Detail 'Not installed in this image.'
        }

        foreach ($item in $plan.Remove) {
            try {
                Remove-WindowsCapability -Path $MountPath -Name $item.Capability.Name -ErrorAction Stop | Out-Null
                Add-EntryOutcome -Report $report -Id $item.EntryId -Type 'capability' `
                    -Status 'applied' -Edition $Edition -Detail ([string]$item.Capability.Name)
            }
            catch {
                Add-EntryOutcome -Report $report -Id $item.EntryId -Type 'capability' `
                    -Status 'failed' -Edition $Edition -Detail $_.Exception.Message
            }
        }
    }

    # --- language packages --------------------------------------------------
    $languages = $Context.Config['languages']
    if ([bool]$languages['removeOthers']) {
        $packages = @(Get-WindowsPackage -Path $MountPath -ErrorAction Stop)
        $plan = Resolve-LanguageRemovalPlan -Packages $packages -Keep @($languages['keep'])

        if (@($plan.Remove).Count -eq 0) {
            Add-EntryOutcome -Report $report -Id 'languages' -Type 'language' `
                -Status 'skipped-not-applicable' -Edition $Edition -Detail 'No removable language packages present.'
        }

        foreach ($item in $plan.Remove) {
            try {
                Remove-WindowsPackage -Path $MountPath -PackageName $item.PackageName -ErrorAction Stop | Out-Null
                Add-EntryOutcome -Report $report -Id "language-$($item.Language)" -Type 'language' `
                    -Status 'applied' -Edition $Edition -Detail $item.PackageName
            }
            catch {
                Add-EntryOutcome -Report $report -Id "language-$($item.Language)" -Type 'language' `
                    -Status 'failed' -Edition $Edition -Detail $_.Exception.Message
            }
        }
    }
}

function Invoke-WinReServicing {
    <#
    .SYNOPSIS
        Applies the Safe OS dynamic update to winre.wim and cleans it.

    .DESCRIPTION
        WinRE is serviced and cleaned rather than deleted, so Reset This PC and startup
        repair keep working. /ResetBase /Defer is what Microsoft's own media script uses on
        the recovery and PE images specifically.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountPath,
        [Parameter(Mandatory)] [hashtable] $Context
    )

    $winre = Join-Path $MountPath 'Windows\System32\Recovery\winre.wim'
    if (-not (Test-Path -LiteralPath $winre -PathType Leaf)) {
        Write-Host '    winre.wim not present in this image; skipping recovery servicing'
        Add-EntryOutcome -Report $Context.Report -Id 'winre' -Type 'winre' `
            -Status 'skipped-not-applicable' -Detail 'winre.wim not present.'
        return
    }

    $winreMount = Join-Path ([string]$Context.Paths.Work) 'mount-winre'
    if (-not (Test-Path -LiteralPath $winreMount)) {
        New-Item -ItemType Directory -Path $winreMount -Force | Out-Null
    }

    # winre.wim inside a mounted image is read-only on disk.
    Set-ItemProperty -LiteralPath $winre -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue

    Write-Host '    servicing winre.wim'
    Mount-WindowsImage -ImagePath $winre -Index 1 -Path $winreMount -ErrorAction Stop | Out-Null
    try {
        if ($Context.ContainsKey('SafeOsPackage') -and $Context.SafeOsPackage) {
            Write-Host "      applying Safe OS dynamic update $($Context.SafeOsPackage.FileName)"
            Add-WindowsPackage -Path $winreMount -PackagePath $Context.SafeOsPackage.Path -ErrorAction Stop | Out-Null
        }

        Invoke-DismExe -DismPath ([string]$Context.Tools.Dism) -Activity 'WinRE component cleanup' -Arguments @(
            "/Image:$winreMount", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase', '/Defer'
        ) | Out-Null
    }
    finally {
        Dismount-WindowsImage -Path $winreMount -Save -ErrorAction Stop | Out-Null
    }

    Add-EntryOutcome -Report $Context.Report -Id 'winre' -Type 'winre' `
        -Status 'applied' -Detail 'Safe OS update applied and component store cleaned.'
}

function New-ApplyCatalogStage {
    <#
    .SYNOPSIS
        Services every kept edition: removals, registry, services, payload, WinRE, cleanup.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $staging = [string]$Context.Paths.Staging

    return New-BuildStage -Id '40-apply-catalog' -Name 'Apply catalog and clean' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $staging 'updated.wim') }
        @{ Kind = 'Directory'; Path = [string]$Context.Config['catalog']['directory'] }
        @{ Kind = 'Value'; Name = 'profile'; Value = $Context.Catalog.Profile.Name }
        @{ Kind = 'Value'; Name = 'tiers'; Value = @($Context.Catalog.Profile.Tiers) }
        @{ Kind = 'Value'; Name = 'include'; Value = @($Context.Config['catalog']['include']) }
        @{ Kind = 'Value'; Name = 'exclude'; Value = @($Context.Config['catalog']['exclude']) }
        @{ Kind = 'Value'; Name = 'languages'; Value = $Context.Config['languages'] }
        @{ Kind = 'Value'; Name = 'cleanup'; Value = $Context.Config['cleanup'] }
        @{ Kind = 'Value'; Name = 'winre'; Value = $Context.Config['winre'] }
        @{ Kind = 'Value'; Name = 'postInstall'; Value = $Context.Config['postInstall'] }
    ) `
        -Outputs @((Join-Path $staging 'customized.wim')) `
        -Action {
        param($Context)

        $staging = [string]$Context.Paths.Staging
        $source = Join-Path $staging 'updated.wim'
        $destination = Join-Path $staging 'customized.wim'
        $mount = [string]$Context.Paths.MountRoot

        if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force }
        if (-not (Test-Path -LiteralPath $mount)) { New-Item -ItemType Directory -Path $mount -Force | Out-Null }

        # Not $profile: that is an automatic variable holding the PowerShell profile path.
        $catalogProfile = $Context.Catalog.Profile
        $entries = @($Context.Catalog.Entries)
        $build = [int]$Context.ImageBuild

        $indices = @(Get-WindowsImage -ImagePath $source -ErrorAction Stop)

        foreach ($imageInfo in $indices) {
            $edition = [string]$imageInfo.ImageName
            Write-Host "  --- servicing index $($imageInfo.ImageIndex): $edition"

            $selected = @(Select-CatalogEntries -Entries $entries -Tiers @($catalogProfile.Tiers) `
                    -Include @($Context.Config['catalog']['include']) -Exclude @($Context.Config['catalog']['exclude']) `
                    -ImageBuild $build -Edition $edition -Phase 'offline')

            $appx = @($selected | Where-Object { $_['type'] -eq 'appx' })
            $capability = @($selected | Where-Object { $_['type'] -in @('capability', 'feature') })
            $registry = @($selected | Where-Object { $_['type'] -eq 'registry' })
            $service = @($selected | Where-Object { $_['type'] -eq 'service' })

            Write-Host ("    selected {0} entries: {1} appx, {2} capability, {3} registry, {4} service" -f `
                    $selected.Count, $appx.Count, $capability.Count, $registry.Count, $service.Count)

            Mount-WindowsImage -ImagePath $source -Index $imageInfo.ImageIndex -Path $mount -ErrorAction Stop | Out-Null
            try {
                Invoke-ImageRemoval -MountPath $mount -Context $Context -AppxEntries $appx `
                    -CapabilityEntries $capability -Edition $edition

                Invoke-OfflineRegistryPass -MountPath $mount -RegistryEntries $registry `
                    -ServiceEntries $service -Report $Context.Report -Edition $edition

                if ([bool]$Context.Config['postInstall']['enabled']) {
                    $postEntries = @(Select-CatalogEntries -Entries $entries -Tiers @($catalogProfile.Tiers) `
                            -Include @($Context.Config['catalog']['include']) -Exclude @($Context.Config['catalog']['exclude']) `
                            -ImageBuild $build -Edition $edition -Phase 'postinstall')

                    Write-Host "    injecting post-install payload ($($postEntries.Count) entry(ies))"
                    Save-PostInstallPayload -Directory (Join-Path $mount 'Windows\Setup\Scripts') `
                        -Entries $postEntries -LogPath ([string]$Context.Config['postInstall']['logPath'])
                }

                if ([bool]$Context.Config['winre']['service']) {
                    Invoke-WinReServicing -MountPath $mount -Context $Context
                }

                if ([bool]$Context.Config['cleanup']['startComponentCleanup']) {
                    $cleanupArgs = @("/Image:$mount", '/Cleanup-Image', '/StartComponentCleanup')
                    if ([bool]$Context.Config['cleanup']['resetBase']) { $cleanupArgs += '/ResetBase' }

                    Write-Host '    component cleanup (after the update and after removals, which is where the space is)'
                    Invoke-DismExe -DismPath ([string]$Context.Tools.Dism) -Activity 'Component cleanup' -Arguments $cleanupArgs | Out-Null
                }
            }
            finally {
                Write-Host '    unmounting and saving'
                Dismount-WindowsImage -Path $mount -Save -ErrorAction Stop | Out-Null
            }

            Write-Host "    exporting index $($imageInfo.ImageIndex)"
            Export-WindowsImage -SourceImagePath $source -SourceIndex $imageInfo.ImageIndex `
                -DestinationImagePath $destination -CompressionType Fast -ErrorAction Stop | Out-Null
        }

        Add-SizeSample -Report $Context.Report -Label 'after-catalog-and-cleanup' `
            -Bytes (Get-Item -LiteralPath $destination).Length
    }
}

Export-ModuleMember -Function @(
    'New-ApplyCatalogStage',
    'Invoke-OfflineRegistryPass',
    'Invoke-ImageRemoval',
    'Invoke-WinReServicing'
)
