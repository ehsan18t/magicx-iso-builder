<#
.SYNOPSIS
    Builds a debloated, updated, size-reduced Windows 11 ISO from an official one.

.DESCRIPTION
    Everything is driven by a JSON config and a JSON catalog. No Windows build number,
    edition name, KB or package name appears in this code: the builder inspects the image
    it is given and the catalog decides what applies to it.

    Preflight runs before anything is mounted. A typo in the config, a missing profile, a
    protected service in the catalog or a full disk costs a second here rather than forty
    minutes and a wedged mount point.

.PARAMETER Config
    Path to the build config. Relative paths inside it resolve against its own directory.

.PARAMETER PreflightOnly
    Validate everything and stop without touching an image. Safe to run any time.

.PARAMETER NoResume
    Re-run every stage even if its inputs are unchanged.

.EXAMPLE
    .\Build-Iso.ps1 -Config .\config.json -PreflightOnly

.EXAMPLE
    .\Build-Iso.ps1 -Config .\config.json
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string] $Config = (Join-Path $PSScriptRoot 'config.json'),
    [switch] $PreflightOnly,
    [switch] $NoResume
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$LibRoot = Join-Path $RepoRoot 'src\Lib'
$StageRoot = Join-Path $RepoRoot 'src\Stages'

foreach ($module in @(
        'Json', 'StageRunner', 'Report', 'Catalog', 'BuildConfig', 'Dism',
        'OfflineHive', 'RegistryApplier', 'ImageContent', 'UpdatePackage',
        'EditionPlan', 'Unattend', 'PostInstall'
    )) {
    Import-Module (Join-Path $LibRoot "$module.psm1") -Force -DisableNameChecking
}
foreach ($module in @('ImageStages', 'UpdateStages', 'CatalogStages', 'MediaStages')) {
    Import-Module (Join-Path $StageRoot "$module.psm1") -Force -DisableNameChecking
}

function Write-Banner {
    param([string] $Text)
    Write-Host ''
    Write-Host "=== $Text " -NoNewline
    Write-Host ('=' * [Math]::Max(0, 62 - $Text.Length))
}

# --- Preflight ----------------------------------------------------------------
# Deliberately outside the stage pipeline: it must run every time, and it must run
# before anything is mounted.
Write-Banner 'Preflight'

if (-not (Test-Path -LiteralPath $Config -PathType Leaf)) {
    throw "Build config not found: $Config. Copy config.example.json to config.json and edit it."
}

$configDirectory = Split-Path -Parent ([System.IO.Path]::GetFullPath($Config))
$settings = Import-BuildConfig -Path $Config -SchemaPath (Join-Path $RepoRoot 'schema\config.schema.json')
$settings = Resolve-BuildConfigPath -Config $settings -BaseDirectory $configDirectory
Write-Host "  config        $Config"

$sourceIso = [string]$settings['source']['isoPath']
if (-not (Test-Path -LiteralPath $sourceIso -PathType Leaf)) {
    throw "Source ISO not found: $sourceIso"
}
Write-Host "  source ISO    $sourceIso"

if ($settings['source']['sha256']) {
    Write-Host '  verifying source ISO hash'
    $actual = (Get-FileHash -LiteralPath $sourceIso -Algorithm SHA256).Hash
    if ($actual -ne ([string]$settings['source']['sha256']).ToUpperInvariant()) {
        throw "Source ISO SHA256 does not match config. Expected $($settings['source']['sha256']), got $actual."
    }
}

$workDirectory = [string]$settings['build']['workDirectory']
if (-not (Test-Path -LiteralPath $workDirectory)) {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
}
Assert-FreeSpace -Path $workDirectory -RequiredGb ([double]$settings['build']['minimumFreeGb'])
Write-Host "  work          $workDirectory"

# A mount point left behind by a killed build wedges DISM for the whole machine, not
# just for this run.
Write-Host '  reconciling DISM mount points'
$mountedImages = @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue)
if ($mountedImages.Count -gt 0) {
    foreach ($image in $mountedImages) {
        Write-Warning "  an image is already mounted at $($image.Path) (status $($image.MountStatus))"
    }
    Clear-WindowsCorruptMountPoint -ErrorAction SilentlyContinue | Out-Null
}

$adkRoots = @()
if ($settings['build']['adkPath']) { $adkRoots += [string]$settings['build']['adkPath'] }
$adkRoots += Get-DefaultAdkSearchRoot

$oscdimg = Assert-DeploymentTool -Name 'oscdimg.exe' -SearchRoots $adkRoots
Write-Host "  oscdimg       $oscdimg"

$dism = Find-DeploymentTool -Name 'dism.exe' -SearchRoots $adkRoots
if (-not $dism) {
    # In-box DISM is the fallback. Microsoft's guidance is to use the ADK version that
    # matches the target OS, so this is a warning rather than a hard stop.
    $dism = Join-Path $env:SystemRoot 'System32\dism.exe'
    Write-Warning "  ADK DISM not found; falling back to the in-box $dism. Microsoft recommends the ADK version matching the target image."
}
Write-Host "  dism          $dism"

$profilesDirectory = Join-Path $RepoRoot 'profiles'
$catalogProfile = Import-CatalogProfile -ProfilesDirectory $profilesDirectory -Name ([string]$settings['catalog']['profile'])
Write-Host "  profile       $($catalogProfile.Name) (tiers: $($catalogProfile.Tiers -join ', '))"

# Validates every entry against the schema and enforces the boot-critical service
# deny-list. This is where a bad catalog stops the build.
$catalogEntries = @(Import-Catalog -Directory ([string]$settings['catalog']['directory']) `
        -SchemaPath (Join-Path $RepoRoot 'schema\catalog.schema.json'))
Write-Host "  catalog       $($catalogEntries.Count) entries from $($settings['catalog']['directory'])"

if ($PreflightOnly) {
    Write-Banner 'Preflight only'
    Write-Host 'Everything validated. No image was touched.'
    exit 0
}

# --- Context ------------------------------------------------------------------
$report = New-BuildReport -SourceIso $sourceIso

$context = @{
    Config     = $settings
    Report     = $report
    RepoRoot   = $RepoRoot
    Paths      = @{
        Work      = $workDirectory
        Media     = Join-Path $workDirectory 'media'
        Staging   = Join-Path $workDirectory 'staging'
        MountRoot = Join-Path $workDirectory 'mount'
        State     = Join-Path $workDirectory '.state'
        Out       = [string]$settings['output']['directory']
    }
    Tools      = @{
        Dism    = $dism
        Oscdimg = $oscdimg
    }
    Catalog    = @{
        Entries = $catalogEntries
        Profile = $catalogProfile
    }
    ImageBuild = 0
    Editions   = @()
}

foreach ($key in @('Media', 'Staging', 'MountRoot', 'State', 'Out')) {
    $path = [string]$context.Paths[$key]
    if (-not (Test-Path -LiteralPath $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
}

# --- Pipeline -----------------------------------------------------------------
Write-Banner 'Build'

$stages = @(
    New-ExtractIsoStage -Context $context
    New-SelectEditionsStage -Context $context
    New-ApplyUpdatesStage -Context $context
    New-ApplyCatalogStage -Context $context
    New-ExportFinalStage -Context $context
    New-ComposeMediaStage -Context $context
    New-BuildIsoStage -Context $context
    New-VerifyOfflineStage -Context $context
)

$resume = [bool]$settings['build']['resume']
if ($NoResume) { $resume = $false }

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$results = $null
try {
    $results = Invoke-StagePipeline -Stages $stages -Context $context `
        -StateDirectory ([string]$context.Paths.State) -Resume $resume
}
finally {
    $stopwatch.Stop()

    # Written even on failure: a report of a partial build is what tells you where it died.
    $reportPath = Join-Path ([string]$context.Paths.Out) (([string]$settings['output']['isoName']) + '.report.json')
    try {
        Save-BuildReport -Report $report -Path $reportPath
    }
    catch {
        Write-Warning "Could not write the build report: $($_.Exception.Message)"
    }
}

# --- Summary ------------------------------------------------------------------
Write-Banner 'Summary'

$summary = Get-ReportSummary -Report $report
Write-Host ("  entries       {0} applied, {1} not applicable, {2} failed" -f `
        $summary['applied'], $summary['skipped-not-applicable'], $summary['failed'])

foreach ($sample in @(Get-SizeAccounting -Report $report)) {
    # Alignment in a composite format string is a plain signed integer; "+8" is not valid
    # and throws at format time.
    Write-Host ("  {0,-26} {1,8:N2} GB  ({2,8:N2} GB, {3,5:N1}% total)" -f `
            $sample.Label, ($sample.Bytes / 1GB), ($sample.DeltaBytes / 1GB), $sample.TotalReductionPercent)
}

foreach ($stage in @($results)) {
    Write-Host ("  {0,-20} {1,-8} {2,6:N1}s" -f $stage.Id, $stage.Status, $stage.DurationSeconds)
}

$failedAssertions = @(Get-FailedAssertion -Report $report)
if ($failedAssertions.Count -gt 0) {
    Write-Host ''
    Write-Warning "$($failedAssertions.Count) verification assertion(s) failed:"
    foreach ($assertion in ($failedAssertions | Select-Object -First 10)) {
        Write-Host ("    {0}: expected '{1}', got '{2}'" -f $assertion.Id, $assertion.Expected, $assertion.Actual)
    }
}

Write-Host ''
Write-Host ("  elapsed       {0:hh\:mm\:ss}" -f $stopwatch.Elapsed)
Write-Host ("  ISO           {0}" -f (Join-Path ([string]$context.Paths.Out) ([string]$settings['output']['isoName'])))

if (Test-ReportHasFailure -Report $report) {
    Write-Host ''
    Write-Warning 'The build completed with failures. See the report for details.'
    exit 1
}

exit 0
