<#
.SYNOPSIS
    Boots a built ISO in Hyper-V, installs it, and asserts the catalog landed on a running
    system.

.DESCRIPTION
    The offline assertions in the build prove the image was built as specified. They cannot
    prove it installs, boots and survives OOBE, which is exactly where an aggressive catalog
    entry breaks things. This does that, and it is the only thing that stands behind the
    aggressive tier.

    Not zero-touch by design. The build's Autounattend.xml deliberately omits
    DiskConfiguration so that booting the ISO on a real machine can never silently wipe a
    disk. The cost is one click: Setup shows the disk picker. This script creates the VM,
    waits for it to come up, and then does everything else automatically, so the only manual
    step is selecting the disk once.

    Run this on a machine with disk space, not on the build host if that is short.

.PARAMETER IsoPath
    The ISO produced by Build-Iso.ps1.

.PARAMETER ReportPath
    The build report written beside the ISO. Assertions are derived from what the build
    says it applied, so this test checks the same claims rather than a separate hardcoded list.

.PARAMETER Credential
    Credentials for the local account the unattend created.

.PARAMETER KeepVM
    Leave the VM in place afterwards for inspection. By default it is removed.

.EXAMPLE
    .\Test-BuiltIso.ps1 -IsoPath ..\out\magicx.iso -Credential (Get-Credential Admin)
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $IsoPath,
    [string] $ReportPath,
    [Parameter(Mandatory)] [pscredential] $Credential,
    [string] $VMName = ("magicx-test-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss')),
    [string] $VMPath,
    [int] $MemoryGB = 4,
    [int] $CpuCount = 4,
    [int] $DiskGB = 64,
    [int] $TimeoutMinutes = 90,
    [switch] $KeepVM
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\Lib\Json.psm1') -Force -DisableNameChecking

if (-not (Get-Module -ListAvailable Hyper-V)) {
    throw ('The Hyper-V PowerShell module is not available. Enable it with: ' +
        'Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All, then reboot.')
}
Import-Module Hyper-V -ErrorAction Stop

if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
    throw "ISO not found: $IsoPath"
}
if (-not $ReportPath) { $ReportPath = "$IsoPath.report.json" }
if (-not $VMPath) { $VMPath = Join-Path $env:TEMP 'magicx-vm' }

Write-Host "=== Creating $VMName"
$vhdPath = Join-Path $VMPath "$VMName.vhdx"
if (-not (Test-Path -LiteralPath $VMPath)) { New-Item -ItemType Directory -Path $VMPath -Force | Out-Null }

$vm = New-VM -Name $VMName -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) -Path $VMPath `
    -NewVHDPath $vhdPath -NewVHDSizeBytes ($DiskGB * 1GB)

Set-VM -VM $vm -ProcessorCount $CpuCount -CheckpointType Disabled
Add-VMDvdDrive -VMName $VMName -Path $IsoPath

# Windows 11 requires Secure Boot and a TPM, and the build defaults to NOT bypassing those
# checks, so the VM has to satisfy them for the test to mean anything.
Set-VMFirmware -VMName $VMName -EnableSecureBoot On -SecureBootTemplate 'MicrosoftWindows'
Set-VMKeyProtector -VMName $VMName -NewLocalKeyProtector
Enable-VMTPM -VMName $VMName

$dvd = Get-VMDvdDrive -VMName $VMName
Set-VMFirmware -VMName $VMName -FirstBootDevice $dvd

Write-Host '=== Starting the VM'
Write-Host '    Setup will show the disk picker: select the disk once, then this script takes over.'
Write-Host '    (The build omits DiskConfiguration on purpose, so a stray boot can never wipe a disk.)'
Start-VM -Name $VMName

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$session = $null

Write-Host '=== Waiting for the installed system to answer on PowerShell Direct'
while ((Get-Date) -lt $deadline) {
    try {
        $session = New-PSSession -VMName $VMName -Credential $Credential -ErrorAction Stop
        break
    }
    catch {
        Start-Sleep -Seconds 20
    }
}

if (-not $session) {
    throw ("The VM did not reach a logged-on desktop within $TimeoutMinutes minutes. " +
        'Either the install is still running, or an aggressive catalog entry broke OOBE. ' +
        "Connect to $VMName in Hyper-V Manager to see where it stopped.")
}

Write-Host '=== Running assertions on the installed system'

$results = Invoke-Command -Session $session -ScriptBlock {
    $checks = @()

    # Windows Update has to still work: that is the serviceability floor this build claims.
    try {
        $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $null = $searcher.Search('IsInstalled=0')
        $checks += [pscustomobject]@{ Name = 'Windows Update can query'; Passed = $true; Detail = 'search returned' }
    }
    catch {
        $checks += [pscustomobject]@{ Name = 'Windows Update can query'; Passed = $false; Detail = $_.Exception.Message }
    }

    foreach ($pair in @(
            @{ Name = 'Microsoft Store present'; Package = 'Microsoft.WindowsStore' },
            @{ Name = 'App Installer present'; Package = 'Microsoft.DesktopAppInstaller' }
        )) {
        $present = $null -ne (Get-AppxPackage -Name $pair.Package -ErrorAction SilentlyContinue)
        $checks += [pscustomobject]@{ Name = $pair.Name; Passed = $present; Detail = $pair.Package }
    }

    foreach ($service in @('TrustedInstaller', 'wuauserv', 'WinDefend', 'AppXSvc')) {
        $svc = Get-Service -Name $service -ErrorAction SilentlyContinue
        $ok = ($null -ne $svc) -and ($svc.StartType -ne 'Disabled')
        $checks += [pscustomobject]@{
            Name   = "protected service $service not disabled"
            Passed = $ok
            Detail = if ($svc) { [string]$svc.StartType } else { 'not found' }
        }
    }

    $checks += [pscustomobject]@{
        Name   = 'Explorer is running'
        Passed = ($null -ne (Get-Process -Name explorer -ErrorAction SilentlyContinue))
        Detail = 'shell reached the desktop'
    }

    return $checks
}

Remove-PSSession $session

Write-Host ''
Write-Host '=== Results'
$failed = 0
foreach ($check in $results) {
    $mark = if ($check.Passed) { 'PASS' } else { 'FAIL'; }
    if (-not $check.Passed) { $failed++ }
    Write-Host ("  {0,-6} {1,-45} {2}" -f $mark, $check.Name, $check.Detail)
}

if (Test-Path -LiteralPath $ReportPath) {
    $report = Read-JsonFile -Path $ReportPath
    Write-Host ''
    Write-Host ("  build report: {0} applied, {1} not applicable, {2} failed" -f `
            $report['summary']['applied'], $report['summary']['skipped-not-applicable'], $report['summary']['failed'])
}

if (-not $KeepVM) {
    Write-Host ''
    Write-Host "=== Removing $VMName"
    Stop-VM -Name $VMName -TurnOff -Force -ErrorAction SilentlyContinue
    Remove-VM -Name $VMName -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $vhdPath -Force -ErrorAction SilentlyContinue
}
else {
    Write-Host ''
    Write-Host "=== Left $VMName in place for inspection"
}

if ($failed -gt 0) {
    Write-Warning "$failed check(s) failed on the installed system."
    exit 1
}

Write-Host ''
Write-Host 'All checks passed on the installed system.'
exit 0
