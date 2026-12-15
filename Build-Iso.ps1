<#
.SYNOPSIS
    Preview MagicX settings or build a verified, unchanged repack of stock Windows media.

.PARAMETER Config
    Build config. Resolve relative paths against the actual config file.

.PARAMETER PreflightOnly
    Read and validate settings without creating directories, mounting media or changing the host.
    Combine with RepackOnly to check the source hash, destination, space and ADK.

.PARAMETER PlanJson
    Print the custom config preview as JSON. Requires PreflightOnly without RepackOnly.

.PARAMETER RepackOnly
    Explicit verification baseline: keep all editions and original media files. Does not
    apply servicing, catalog changes, unattended setup, or resume from existing work.
#>
#Requires -Version 5.1

[CmdletBinding()]
param(
    [string] $Config = (Join-Path $PSScriptRoot 'config.json'),
    [switch] $PreflightOnly,
    [switch] $RepackOnly,
    [switch] $PlanJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PlanJson -and (-not $PreflightOnly -or $RepackOnly)) {
    throw '-PlanJson requires -PreflightOnly without -RepackOnly.'
}

$lib = Join-Path $PSScriptRoot 'src\Lib'
foreach ($module in 'BuildConfig', 'Catalog') {
    Import-Module (Join-Path $lib "$module.psm1") -DisableNameChecking
}
if (-not (Test-Path -LiteralPath $Config -PathType Leaf)) {
    throw "Build config not found: $Config."
}

$configFile = Get-Item -LiteralPath $Config
$defaultsUsed = [Collections.Generic.List[string]]::new()
$settings = Import-BuildConfig -Path $configFile.FullName -SchemaPath (Join-Path $PSScriptRoot 'schema\config.schema.json') `
    -DefaultedKeys $defaultsUsed
$settings = Resolve-BuildConfigPath -Config $settings -BaseDirectory $configFile.DirectoryName

if (-not $RepackOnly) {
    if (-not $PreflightOnly) {
        throw ('Custom builds are paused in this safety checkpoint (including resume). ' +
            'Use -RepackOnly for an unchanged control build, or -PreflightOnly to validate config and catalog files.')
    }

    $profile = Import-CatalogProfile -ProfilesDirectory (Join-Path $PSScriptRoot 'profiles') `
        -Name ([string]$settings['catalog']['profile'])
    $catalog = @(Import-Catalog -Directory ([string]$settings['catalog']['directory']) `
            -SchemaPath (Join-Path $PSScriptRoot 'schema\catalog.schema.json'))
    Import-Module (Join-Path $lib 'ConfigPreview.psm1') -DisableNameChecking
    $preview = New-CustomConfigPreview -Settings $settings -CatalogProfile $profile -Entries $catalog `
        -DefaultsUsed $defaultsUsed.ToArray()
    if ($PlanJson) {
        $preview | ConvertTo-Json -Depth 10
    }
    else {
        Write-Host ("Config preview: profile '{0}', {1} catalog choices planned, {2} skipped, {3} unavailable." -f `
                $preview.Catalog.Profile, $preview.Catalog.Planned, $preview.Catalog.Skipped, $preview.Catalog.Unavailable)
        if ($preview.DefaultsUsed.Count) { Write-Host ("Defaults used: " + ($preview.DefaultsUsed -join ', ')) }
        Write-Host 'Custom build unavailable in this checkpoint. No image was checked, no operation applied or verified.'
        Write-Host 'Use -PlanJson with -PreflightOnly to see every selector result and reason.'
    }
    exit 0
}

foreach ($module in 'Dism', 'RepackPlan') {
    Import-Module (Join-Path $lib "$module.psm1") -DisableNameChecking
}
$plan = Get-RepackPlan -Settings $settings
$estimatedGiB = $plan.SourceLength / 1GB
$workRoot = [IO.Path]::GetPathRoot($plan.WorkDirectory)
$outputRoot = [IO.Path]::GetPathRoot($plan.OutputDirectory)
$sharedVolume = [string]::Equals($workRoot, $outputRoot, [StringComparison]::OrdinalIgnoreCase)
$estimatedWorkGiB = if ($sharedVolume) { 2 * $estimatedGiB } else { $estimatedGiB }
Assert-FreeSpace -Path $plan.WorkDirectory `
    -RequiredGb ([Math]::Max([double]$settings['build']['minimumFreeGb'], $estimatedWorkGiB))
if (-not $sharedVolume) {
    Assert-FreeSpace -Path $plan.OutputDirectory -RequiredGb $estimatedGiB
}

$adkOverride = [string]$settings['build']['adkPath']
$adkRoots = if ($adkOverride) { @($adkOverride) } else { @(Get-DefaultAdkSearchRoot) }
$oscdimg = Assert-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($adkRoots)

Write-Host "Source hash checked: $($plan.SourceIso)"
Write-Host "Output planned (must be new): $($plan.OutputIso)"
Write-Host "Using Oscdimg: $oscdimg"
Write-Host 'Not applied in RepackOnly: edition trimming, updates, catalog selections, language changes, cleanup, recovery servicing, unattended setup and post-install scripts.'
Write-Host 'All source editions and media files are retained. Output uses the configured volume label. RepackOnly does not resume.'
if ($PreflightOnly) {
    Write-Host 'Repack preflight complete. No media mounted, no output created, and no boot test performed.'
    exit 0
}

foreach ($module in 'IsoVerification', 'IsoMaster', 'Report') {
    Import-Module (Join-Path $lib "$module.psm1") -DisableNameChecking
}
Import-Module (Join-Path $PSScriptRoot 'src\Stages\ImageStages.psm1') -DisableNameChecking

[void][IO.Directory]::CreateDirectory($plan.WorkDirectory)
[void][IO.Directory]::CreateDirectory($plan.OutputDirectory)
$stage = Join-Path $plan.WorkDirectory ('magicx-repack-' + [guid]::NewGuid().ToString('N'))
New-Item -Path $stage -ItemType Directory | Out-Null
try {
    $media = Join-Path $stage 'media'
    $repack = @{
        Config     = $settings
        Paths      = @{ Media = $media }
        Report     = New-BuildReport -SourceIso $plan.SourceIso
        VerifyCopy = {
            param($MountedSource, $CopiedMedia, $CopyContext)
            # Bind the copied media to the configured input again while the source is attached.
            if ((Get-FileHash -LiteralPath $plan.SourceIso -Algorithm SHA256).Hash -ne $plan.ExpectedHash) {
                throw 'Source ISO changed since preview.'
            }
            $manifest = Get-MediaTreeManifest -Root $MountedSource
            Assert-MediaTreeMatchesExpected -ExpectedManifest $manifest -ActualRoot $CopiedMedia
            $CopyContext.ExpectedManifest = $manifest
        }
    }
    $settings['source']['isoPath'] = $plan.SourceIso
    $extract = New-ExtractIsoStage -Context $repack
    & $extract.Action $repack
    foreach ($required in @((Join-Path $media 'setup.exe'), (Get-SourceImagePath -MediaPath $media))) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf) -or
            (Get-Item -LiteralPath $required -Force).Length -le 0) {
            throw "Missing or empty installation file: $required"
        }
    }

    $built = New-BootableIso -MediaPath $media -OscdimgPath $oscdimg -OutputPath $plan.OutputIso `
        -VolumeLabel $plan.VolumeLabel -ExpectedManifest $repack.ExpectedManifest
    Write-Host "Published ISO: $($built.FullName)"
    Write-Host 'Verified boot-catalog entries and media bytes; booting and installing Windows are separate VM tests.'
}
finally {
    # This is the GUID directory created by this run, not a shared work/media tree.
    try { Remove-Item -LiteralPath $stage -Force -Recurse -ErrorAction Stop }
    catch { Write-Warning "Could not remove private repack directory '$stage': $($_.Exception.Message)" }
}
exit 0
