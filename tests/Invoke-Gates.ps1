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
#Requires -Version 5.1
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

# Walk from the project root. A checkout under C:\work still needs its gates;
# the generated work directory *inside* the project is not source.
function Get-ProjectScript {
    param([string] $Directory)
    foreach ($item in (Get-ChildItem -LiteralPath $Directory)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($item.PSIsContainer) {
            if ($item.Name -notin 'work', 'out', 'updates', '.git') {
                Get-ProjectScript -Directory $item.FullName
            }
        }
        elseif ($item.Extension -in '.ps1', '.psm1', '.psd1') {
            $item
        }
    }
}

if ($Gate -in 'All', 'Parse', 'Lint') {
    $files = @(Get-ProjectScript -Directory $RepoRoot)
    if ($files.Count -eq 0) { throw 'No PowerShell files found for the requested gate.' }
}

# --- Gate 1: Windows PowerShell 5.1 parse check -------------------------------
if ($Gate -in 'All', 'Parse') {
    Write-GateHeader 'Gate 1: Windows PowerShell 5.1 parse'
    if ($PSVersionTable.PSVersion.Major -eq 5) {
        $failed = 0
        foreach ($f in $files) {
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
            foreach ($e in $errors) {
                $failed++
                Write-Host ("PARSE {0}({1}): {2}" -f $f.FullName, $e.Extent.StartLineNumber, $e.Message)
            }
        }
        Write-Host ("{0} file(s), {1} parse error(s)" -f $files.Count, $failed)
        $results['Parse'] = if ($failed -eq 0) { 'PASS' } else { 'FAIL' }
    }
    else {
        $ps51 = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
        if ($ps51 -and (Test-Path -LiteralPath $ps51 -PathType Leaf)) {
            & $ps51 -NoProfile -NonInteractive -File $PSCommandPath -Gate Parse
            $results['Parse'] = if ($LASTEXITCODE -eq 0) { 'PASS' } else { 'FAIL' }
        }
        else {
            Write-Warning 'Windows PowerShell 5.1 is required to run the parse gate.'
            $results['Parse'] = 'FAIL'
        }
    }
}

# --- Gate 2: PSScriptAnalyzer -------------------------------------------------
if ($Gate -in 'All', 'Lint') {
    Write-GateHeader 'Gate 2: PSScriptAnalyzer'
    if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
        Write-Warning 'PSScriptAnalyzer is required to run the lint gate.'
        $results['Lint'] = 'FAIL'
    }
    else {
        Import-Module PSScriptAnalyzer -Force
        $settings = Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'
        $params = @{}
        if (Test-Path $settings) { $params['Settings'] = $settings }
        $issues = @(foreach ($f in $files) {
                Invoke-ScriptAnalyzer -Path $f.FullName @params
            })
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
        Write-Warning 'Pester 5+ is required to run the test gate.'
        $results['Test'] = 'FAIL'
    }
    else {
        Import-Module $pester.Path -Force
        $cfg = New-PesterConfiguration
        $cfg.Run.Path = $PSScriptRoot
        $cfg.Run.PassThru = $true
        $cfg.Output.Verbosity = 'Detailed'
        $cfg.Should.ErrorAction = 'Continue'
        $run = Invoke-Pester -Configuration $cfg
        # FailedCount alone omits discovery, container and block failures.
        $results['Test'] = if ($run.Result -eq 'Passed' -and $run.PassedCount -gt 0) { 'PASS' } else { 'FAIL' }
    }
}

Write-GateHeader 'Summary'
foreach ($k in $results.Keys) { Write-Host ("{0,-8} {1}" -f $k, $results[$k]) }
if ($results.Count -eq 0 -or $results.Values -contains 'FAIL') { exit 1 }
exit 0
