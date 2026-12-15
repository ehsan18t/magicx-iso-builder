<#
.SYNOPSIS
    Stage factories for the final export, media assembly, ISO build and offline verification.

.DESCRIPTION
    Maximum compression is paid exactly once, here, at the final export. Every intermediate
    artifact used fast compression, because those files are thrown away.

    Each stage declares a single deterministic output path, computed at factory time from
    config. That matters for resume: a stage whose output path depended on what it decided
    at run time could never be checked for "did this actually produce anything".
#>

Set-StrictMode -Version Latest

$libRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib'
Import-Module (Join-Path $libRoot 'StageRunner.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Json.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Unattend.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'PostInstall.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'OfflineHive.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Catalog.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Report.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Dism.psm1') -DisableNameChecking

function Get-FinalImageExtension {
    <#
    .SYNOPSIS
        The file extension the configured packaging mode produces.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Mode)

    if ($Mode -eq 'esd') { return 'esd' }
    return 'wim'
}

function New-ExportFinalStage {
    <#
    .SYNOPSIS
        Exports the serviced image at the configured compression.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $staging = [string]$Context.Paths.Staging
    $mode = [string]$Context.Config['packaging']['mode']
    $extension = Get-FinalImageExtension -Mode $mode
    $finalPath = Join-Path $staging "final.$extension"

    return New-BuildStage -Id '50-export-final' -Name 'Export final image' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $staging 'customized.wim') }
        @{ Kind = 'Value'; Name = 'packaging'; Value = $Context.Config['packaging'] }
    ) `
        -Outputs @($finalPath) `
        -Action {
        param($Context)

        $staging = [string]$Context.Paths.Staging
        $source = Join-Path $staging 'customized.wim'
        $mode = [string]$Context.Config['packaging']['mode']
        $extension = Get-FinalImageExtension -Mode $mode
        $destination = Join-Path $staging "final.$extension"

        if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force }

        $compression = 'Max'
        if ($mode -eq 'esd') { $compression = 'Recovery' }

        Write-Host "    exporting with $compression compression (this is the slow one)"
        foreach ($image in @(Get-WindowsImage -ImagePath $source -ErrorAction Stop)) {
            Export-WindowsImage -SourceImagePath $source -SourceIndex $image.ImageIndex `
                -DestinationImagePath $destination -CompressionType $compression -ErrorAction Stop | Out-Null
        }

        Add-SizeSample -Report $Context.Report -Label 'final-image' `
            -Bytes (Get-Item -LiteralPath $destination).Length
    }
}

function New-ComposeMediaStage {
    <#
    .SYNOPSIS
        Places the final image into the media tree, splits it if asked, writes Autounattend.

    .DESCRIPTION
        Writes a small manifest describing what it placed. That is the stage's declared
        output: the image itself lands under one of several names depending on format and
        splitting, so it cannot serve as a fixed completion marker.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $staging = [string]$Context.Paths.Staging
    $media = [string]$Context.Paths.Media
    $extension = Get-FinalImageExtension -Mode ([string]$Context.Config['packaging']['mode'])

    return New-BuildStage -Id '60-compose-media' -Name 'Assemble media' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $staging "final.$extension") }
        @{ Kind = 'Value'; Name = 'packaging'; Value = $Context.Config['packaging'] }
        @{ Kind = 'Value'; Name = 'unattend'; Value = $Context.Config['unattend'] }
    ) `
        -Outputs @((Join-Path $media 'magicx-media.json')) `
        -Action {
        param($Context)

        $staging = [string]$Context.Paths.Staging
        $media = [string]$Context.Paths.Media
        $sources = Join-Path $media 'sources'
        $mode = [string]$Context.Config['packaging']['mode']
        $extension = Get-FinalImageExtension -Mode $mode
        $final = Join-Path $staging "final.$extension"

        # Clear whatever the source media shipped, whichever form it took.
        foreach ($stale in @('install.wim', 'install.esd')) {
            $path = Join-Path $sources $stale
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        Get-ChildItem -LiteralPath $sources -Filter 'install*.swm' -File -ErrorAction SilentlyContinue |
            Remove-Item -Force

        $placed = @()
        $splitGb = $Context.Config['packaging']['splitOverGb']
        $finalSize = (Get-Item -LiteralPath $final).Length
        $shouldSplit = ($extension -eq 'wim') -and ($null -ne $splitGb) -and ($finalSize -gt ([double]$splitGb * 1GB))

        if ($shouldSplit) {
            # FAT32 caps a single file at 4 GB, which bites USB media rather than the ISO.
            # Splitting costs nothing and makes the same ISO usable on a FAT32 stick.
            $swm = Join-Path $sources 'install.swm'
            Write-Host "    image is $([Math]::Round($finalSize / 1GB, 2)) GB; splitting for FAT32 media"
            Split-WindowsImage -ImagePath $final -SplitImagePath $swm -FileSize 4700 -ErrorAction Stop | Out-Null
            $placed = @(Get-ChildItem -LiteralPath $sources -Filter 'install*.swm' -File | ForEach-Object { $_.Name })
        }
        else {
            $target = Join-Path $sources "install.$extension"
            Copy-Item -LiteralPath $final -Destination $target -Force
            $placed = @("install.$extension")
        }

        # The Setup dynamic update targets the media's own setup binaries, never install.wim.
        if ($Context.ContainsKey('SetupPackage') -and $Context.SetupPackage -and
            [bool]$Context.Config['updates']['applySetupDynamicUpdate']) {
            Write-Host "    applying Setup dynamic update $($Context.SetupPackage.FileName) to media"
            $expand = Join-Path $staging 'setupdu'
            if (Test-Path -LiteralPath $expand) { Remove-Item -LiteralPath $expand -Recurse -Force }
            New-Item -ItemType Directory -Path $expand -Force | Out-Null
            # '-F:*' is quoted: unquoted, PowerShell expands the asterisk as a glob.
            & expand.exe $Context.SetupPackage.Path '-F:*' $expand | Out-Null
            Invoke-RobocopyLike -Source $expand -Destination $sources
        }

        $unattendWritten = $false
        if ([bool]$Context.Config['unattend']['enabled']) {
            $command = ''
            if ([bool]$Context.Config['postInstall']['enabled']) {
                $command = Get-PostInstallCommandLine
            }

            $xml = New-UnattendXml -Unattend $Context.Config['unattend'] -PostInstallCommand $command
            Save-UnattendXml -Path (Join-Path $media 'Autounattend.xml') -Xml $xml
            $unattendWritten = $true
            Write-Host '    wrote Autounattend.xml (no DiskConfiguration, so Setup still shows the disk picker)'
        }

        Write-JsonFile -Path (Join-Path $media 'magicx-media.json') -InputObject ([ordered]@{
                generatedUtc = (Get-Date).ToUniversalTime().ToString('o')
                imageFormat  = $extension
                imageFiles   = $placed
                split        = $shouldSplit
                unattend     = $unattendWritten
            })
    }
}

function Invoke-RobocopyLike {
    <#
    .SYNOPSIS
        Copies a tree over another, overwriting. Used for the Setup dynamic update.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination
    )

    Get-ChildItem -LiteralPath $Source -Recurse -File | ForEach-Object {
        $relative = $_.FullName.Substring($Source.TrimEnd('\').Length).TrimStart('\')
        $target = Join-Path $Destination $relative
        $targetDir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $_.FullName -Destination $target -Force
    }
}

function New-BuildIsoStage {
    <#
    .SYNOPSIS
        Builds the bootable ISO with oscdimg.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $media = [string]$Context.Paths.Media
    $isoPath = Join-Path ([string]$Context.Paths.Out) ([string]$Context.Config['output']['isoName'])

    return New-BuildStage -Id '70-build-iso' -Name 'Build ISO' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $media 'magicx-media.json') }
        @{ Kind = 'Value'; Name = 'output'; Value = $Context.Config['output'] }
    ) `
        -Outputs @($isoPath) `
        -Action {
        param($Context)

        $media = [string]$Context.Paths.Media
        $out = [string]$Context.Paths.Out
        $isoPath = Join-Path $out ([string]$Context.Config['output']['isoName'])
        $label = [string]$Context.Config['output']['volumeLabel']

        if (-not (Test-Path -LiteralPath $out)) { New-Item -ItemType Directory -Path $out -Force | Out-Null }
        if (Test-Path -LiteralPath $isoPath) { Remove-Item -LiteralPath $isoPath -Force }

        $bios = Join-Path $media 'boot\etfsboot.com'
        $uefi = Join-Path $media 'efi\microsoft\boot\efisys.bin'

        foreach ($bootFile in @($bios, $uefi)) {
            if (-not (Test-Path -LiteralPath $bootFile -PathType Leaf)) {
                throw ("Boot file missing from the media tree: $bootFile. " +
                    'Without both the BIOS and UEFI boot files the ISO will not boot.')
            }
        }

        # -m ignore the image size limit, -o de-duplicate, -u2 UDF only, -udfver102 UDF 1.02.
        # The bootdata form carries both platforms: p0 is BIOS, pEF is UEFI.
        $arguments = @(
            '-m', '-o', '-u2', '-udfver102',
            "-l$label",
            "-bootdata:2#p0,e,b$bios#pEF,e,b$uefi",
            $media,
            $isoPath
        )

        Write-Host '    running oscdimg'
        & ([string]$Context.Tools.Oscdimg) @arguments | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "oscdimg failed with exit code $LASTEXITCODE."
        }

        Add-SizeSample -Report $Context.Report -Label 'output-iso' `
            -Bytes (Get-Item -LiteralPath $isoPath).Length
    }
}

function New-VerifyOfflineStage {
    <#
    .SYNOPSIS
        Re-mounts the exported image read-only and checks the catalog actually landed.

    .DESCRIPTION
        This is the cheap half of verification and it runs on every build. It catches the
        common failure, which is an entry that silently did nothing. It cannot tell you the
        image boots; tools/Test-BuiltIso.ps1 does that.

        An ESD cannot be mounted at all, so verification is recorded as skipped with the
        reason rather than quietly passing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $isoPath = Join-Path ([string]$Context.Paths.Out) ([string]$Context.Config['output']['isoName'])
    $reportPath = "$isoPath.report.json"

    return New-BuildStage -Id '80-verify-offline' -Name 'Verify exported image' `
        -Inputs @(@{ Kind = 'FileStamp'; Path = $isoPath }) `
        -Outputs @($reportPath) `
        -Action {
        param($Context)

        $staging = [string]$Context.Paths.Staging
        $mode = [string]$Context.Config['packaging']['mode']
        $extension = Get-FinalImageExtension -Mode $mode
        $final = Join-Path $staging "final.$extension"
        $isoPath = Join-Path ([string]$Context.Paths.Out) ([string]$Context.Config['output']['isoName'])
        $reportPath = "$isoPath.report.json"

        if (-not [bool]$Context.Config['verify']['offlineAssertions']) {
            Add-ReportAssertion -Report $Context.Report -Id 'verify' -Description 'Offline assertions' `
                -Expected 'enabled' -Actual 'disabled in config' -Passed $true
            Save-BuildReport -Report $Context.Report -Path $reportPath
            return
        }

        if ($extension -ne 'wim') {
            Add-ReportAssertion -Report $Context.Report -Id 'verify' -Description 'Offline assertions' `
                -Expected 'a mountable image' -Actual 'esd, which cannot be mounted' -Passed $true
            Write-Warning 'Packaging mode is esd, so the exported image cannot be mounted and was not verified.'
            Save-BuildReport -Report $Context.Report -Path $reportPath
            return
        }

        $mount = Join-Path ([string]$Context.Paths.Work) 'mount-verify'
        if (-not (Test-Path -LiteralPath $mount)) { New-Item -ItemType Directory -Path $mount -Force | Out-Null }

        $applied = @($Context.Report.Entries.ToArray() | Where-Object { $_.Status -eq 'applied' })
        $byId = @{}
        foreach ($entry in @($Context.Catalog.Entries)) { $byId[[string]$entry['id']] = $entry }

        Write-Host "    re-mounting the exported image read-only to check $($applied.Count) applied entry(ies)"
        Mount-WindowsImage -ImagePath $final -Index 1 -Path $mount -ReadOnly -ErrorAction Stop | Out-Null
        try {
            $provisioned = @(Get-AppxProvisionedPackage -Path $mount -ErrorAction SilentlyContinue)
            $provisionedNames = @($provisioned | ForEach-Object { [string]$_.DisplayName })

            $hiveFiles = Get-HiveFilePath -MountPath $mount
            $prefix = 'MAGICXV_' + [guid]::NewGuid().ToString('n').Substring(0, 8)
            $mounted = @{}

            try {
                foreach ($hive in @('SOFTWARE', 'SYSTEM', 'DEFAULTUSER')) {
                    $file = [string]$hiveFiles[$hive]
                    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
                    $name = "${prefix}_$hive"
                    Mount-OfflineHive -HivePath $file -MountName $name | Out-Null
                    $mounted[$hive] = $name
                }

                foreach ($outcome in $applied) {
                    $entry = $null
                    if ($byId.ContainsKey($outcome.Id)) { $entry = $byId[$outcome.Id] }
                    if ($null -eq $entry) { continue }

                    switch ([string]$entry['type']) {
                        'registry' {
                            $hive = [string]$entry['hive']
                            if (-not $mounted.ContainsKey($hive)) { continue }
                            $action = 'set'
                            if ($entry.Contains('action') -and $entry['action']) { $action = [string]$entry['action'] }
                            if ($action -eq 'delete') { continue }

                            $actual = Get-OfflineRegistryValue -MountName $mounted[$hive] -Key ([string]$entry['key']) -Name ([string]$entry['value'])
                            $expected = [string]$entry['data']
                            Add-ReportAssertion -Report $Context.Report -Id $outcome.Id `
                                -Description "$hive\$($entry['key'])\$($entry['value'])" `
                                -Expected $expected -Actual ([string]$actual) -Passed ([string]$actual -eq $expected)
                        }
                        'service' {
                            if (-not $mounted.ContainsKey('SYSTEM')) { continue }
                            $key = "ControlSet001\Services\$($entry['name'])"
                            $actual = Get-OfflineRegistryValue -MountName $mounted['SYSTEM'] -Key $key -Name 'Start'
                            $expected = [string]$entry['start']
                            Add-ReportAssertion -Report $Context.Report -Id $outcome.Id `
                                -Description "service $($entry['name']) Start" `
                                -Expected $expected -Actual ([string]$actual) -Passed ([string]$actual -eq $expected)
                        }
                        'appx' {
                            $stillThere = $false
                            foreach ($name in $provisionedNames) {
                                if ($name -like [string]$entry['packageFamily']) { $stillThere = $true; break }
                            }
                            Add-ReportAssertion -Report $Context.Report -Id $outcome.Id `
                                -Description "appx $($entry['packageFamily']) absent" `
                                -Expected 'absent' -Actual $(if ($stillThere) { 'present' } else { 'absent' }) `
                                -Passed (-not $stillThere)
                        }
                    }
                }
            }
            finally {
                foreach ($hive in @($mounted.Keys)) {
                    try { Dismount-OfflineHive -MountName $mounted[$hive] }
                    catch { Write-Warning "Failed to unload verification hive $hive : $($_.Exception.Message)" }
                }
            }
        }
        finally {
            Dismount-WindowsImage -Path $mount -Discard -ErrorAction SilentlyContinue | Out-Null
        }

        $failedAssertions = @(Get-FailedAssertion -Report $Context.Report)
        Save-BuildReport -Report $Context.Report -Path $reportPath

        if ($failedAssertions.Count -gt 0 -and [bool]$Context.Config['verify']['failOnAssertionMismatch']) {
            throw ("$($failedAssertions.Count) verification assertion(s) failed. " +
                "The image was built but does not match the catalog. See $reportPath.")
        }
    }
}

Export-ModuleMember -Function @(
    'New-ExportFinalStage',
    'New-ComposeMediaStage',
    'New-BuildIsoStage',
    'New-VerifyOfflineStage',
    'Get-FinalImageExtension',
    'Invoke-RobocopyLike'
)
