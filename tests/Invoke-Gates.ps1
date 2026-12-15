<#
.SYNOPSIS
    Runs every gate for magicx-iso-builder: Windows PowerShell 5.1 parse check, PSScriptAnalyzer, Pester.

.DESCRIPTION
    The 5.1 parse check exists because the build target is Windows PowerShell 5.1 while
    development may happen under PowerShell 7. It catches 7-only syntax (ternary, ??, ?.)
    that would otherwise fail only on a user's machine.

.PARAMETER ModulePath
    Optional directory holding saved copies of Pester and PSScriptAnalyzer, for running
    gates without installing anything machine-wide.
#>
[CmdletBinding()]
param(
    [string] $ModulePath,
    [ValidateSet('All', 'Parse', 'Lint', 'Test')]
    [string] $Gate = 'All'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$results = [ordered]@{}

if ($ModulePath -and (Test-Path $ModulePath)) {
    $env:PSModulePath = $ModulePath + [IO.Path]::PathSeparator + $env:PSModulePath
}

function Write-GateHeader {
    param([string] $Name)
    Write-Host ''
    Write-Host "=== $Name " -NoNewline
    Write-Host ('=' * [Math]::Max(0, 60 - $Name.Length))
}

# --- Gate 1: Windows PowerShell 5.1 parse check -------------------------------
if ($Gate -in 'All', 'Parse') {
    Write-GateHeader 'Gate 1: Windows PowerShell 5.1 parse'

    $files = Get-ChildItem -Path $RepoRoot -Recurse -Include '*.ps1', '*.psm1', '*.psd1' |
        Where-Object { $_.FullName -notmatch '\\(work|out|updates|\.git)\\' }

    $fileList = ($files | ForEach-Object { $_.FullName }) -join "`n"
    $tmp = [IO.Path]::GetTempFileName()
    Set-Content -LiteralPath $tmp -Value $fileList -Encoding UTF8

    $parseScript = @'
param([string] $ListFile)
$ErrorActionPreference = 'Stop'
$failed = 0
foreach ($f in (Get-Content -LiteralPath $ListFile)) {
    if ([string]::IsNullOrWhiteSpace($f)) { continue }
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $failed++
        foreach ($e in $errors) {
            Write-Host ("PARSE {0}({1}): {2}" -f $f, $e.Extent.StartLineNumber, $e.Message)
        }
    }
}
if ($failed -gt 0) { exit 1 } else { Write-Host "parse ok"; exit 0 }
'@
    $parseFile = [IO.Path]::GetTempFileName() -replace '\.tmp$', '.ps1'
    Set-Content -LiteralPath $parseFile -Value $parseScript -Encoding UTF8

    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path $ps51)) {
        Write-Warning 'Windows PowerShell 5.1 not found; parse gate skipped.'
        $results['Parse'] = 'SKIPPED'
    }
    else {
        & $ps51 -NoProfile -ExecutionPolicy Bypass -File $parseFile -ListFile $tmp
        $results['Parse'] = if ($LASTEXITCODE -eq 0) { 'PASS' } else { 'FAIL' }
    }
    Remove-Item $tmp, $parseFile -Force -ErrorAction SilentlyContinue
}

# --- Gate 2: PSScriptAnalyzer -------------------------------------------------
if ($Gate -in 'All', 'Lint') {
    Write-GateHeader 'Gate 2: PSScriptAnalyzer'
    if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
        Write-Warning 'PSScriptAnalyzer not available; lint gate skipped.'
        $results['Lint'] = 'SKIPPED'
    }
    else {
        Import-Module PSScriptAnalyzer -Force
        $settings = Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'
        $params = @{ Path = $RepoRoot; Recurse = $true }
        if (Test-Path $settings) { $params['Settings'] = $settings }
        $issues = @(Invoke-ScriptAnalyzer @params |
                Where-Object { $_.ScriptPath -notmatch '\\(work|out|updates|\.git)\\' })
        $errors = @($issues | Where-Object Severity -eq 'Error')
        $warnings = @($issues | Where-Object Severity -eq 'Warning')
        foreach ($i in $issues) {
            Write-Host ("{0,-11} {1}({2}): {3}" -f $i.Severity, (Resolve-Path -Relative $i.ScriptPath), $i.Line, $i.RuleName)
        }
        Write-Host ("{0} error(s), {1} warning(s)" -f $errors.Count, $warnings.Count)
        $results['Lint'] = if ($errors.Count -eq 0) { 'PASS' } else { 'FAIL' }
    }
}

# --- Gate 3: Pester -----------------------------------------------------------
if ($Gate -in 'All', 'Test') {
    Write-GateHeader 'Gate 3: Pester'
    $pester = Get-Module -ListAvailable Pester |
        Where-Object { $_.Version.Major -ge 5 } |
        Sort-Object Version -Descending |
        Select-Object -First 1
    if (-not $pester) {
        Write-Warning 'Pester 5+ not available; test gate skipped. Install-Module Pester -MinimumVersion 5.5.0 -Force -SkipPublisherCheck'
        $results['Test'] = 'SKIPPED'
    }
    else {
        Import-Module $pester.Path -Force
        $cfg = New-PesterConfiguration
        $cfg.Run.Path = $PSScriptRoot
        $cfg.Run.PassThru = $true
        $cfg.Output.Verbosity = 'Detailed'
        $cfg.Should.ErrorAction = 'Continue'
        $run = Invoke-Pester -Configuration $cfg
        $results['Test'] = if ($run.FailedCount -eq 0) { 'PASS' } else { 'FAIL' }
    }
}

Write-GateHeader 'Summary'
foreach ($k in $results.Keys) { Write-Host ("{0,-8} {1}" -f $k, $results[$k]) }
if ($results.Values -contains 'FAIL') { exit 1 } else { exit 0 }
