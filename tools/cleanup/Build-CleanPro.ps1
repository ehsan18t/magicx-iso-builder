#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Produce a smaller Windows 11 Pro ISO from known stock x64 en-US media.
.DESCRIPTION
    A fresh offline build only. Does not read the legacy build config, resume
    previous work, edit the running OS or run Setup. WorkRoot and OutputPath
    must be new, separate paths on one local NTFS volume.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SourceIso,
    [Parameter(Mandatory)] [ValidatePattern('^[a-fA-F0-9]{64}$')] [string] $Sha256,
    [Parameter(Mandatory)] [string] $WorkRoot,
    [Parameter(Mandatory)] [string] $OutputPath,
    [ValidatePattern('^[A-Za-z0-9_.-]{1,32}$')] [string] $VolumeLabel = 'MAGICX_X64FRE',
    [ValidateSet('Esd','Wim')] [string] $Format = 'Wim',
    [Parameter(Mandatory, ParameterSetName='Selected')] [string[]] $RemoveApp,
    [Parameter(Mandatory, ParameterSetName='AllOptional')] [switch] $AllOptionalApps,
    [string[]] $RemoveCapability = @(),
    [string] $OscdimgPath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
foreach ($module in 'CleanupHost','CleanupImage','IsoVerification','IsoMaster','CleanupMedia') {
    Import-Module (Join-Path $PSScriptRoot "$module.psm1") -DisableNameChecking
}
if (-not [Environment]::Is64BitProcess) { throw 'Use a 64-bit PowerShell host.' }
if ([IO.Path]::GetExtension($OutputPath) -ne '.iso') { throw 'Expected a new .iso output path.' }
Assert-CleanupPath -Path $OutputPath -NewDirectory
Assert-CleanupPath -Path $SourceIso
$sourceLength = (Get-Item -LiteralPath $SourceIso -Force).Length
Assert-CleanupPath -Path $WorkRoot -NewDirectory -RequiredBytes ([Math]::Max([long](64GB), [long](10 * $sourceLength)))
if ([IO.Path]::GetPathRoot($WorkRoot) -ne [IO.Path]::GetPathRoot($OutputPath) -or $WorkRoot -eq $OutputPath) {
    throw 'Use separate work and output paths on the same volume.'
}
if ($OscdimgPath) {
    Assert-CleanupPath -Path $OscdimgPath
    $signature = Get-AuthenticodeSignature -LiteralPath $OscdimgPath
    if ([IO.Path]::GetFileName($OscdimgPath) -ne 'oscdimg.exe' -or $signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation,') {
        throw 'Use a Microsoft signed Oscdimg tool, or omit the path to use Windows IMAPI.'
    }
}
if ($AllOptionalApps) { $RemoveApp = @(Get-CleanupAllowList) }
$allow = @(Get-CleanupAllowList)
$capabilityMap = Get-CleanupCapabilityMap
if (-not $RemoveApp.Count -or @($RemoveApp | Where-Object { $_ -cnotin $allow }).Count -or
    @($RemoveCapability | Where-Object { $_ -cnotin $capabilityMap.Keys }).Count) {
    throw 'Choose exact approved optional app and feature IDs.'
}
# Keep all proof identities in this run only. Never resume from a prior work directory.
$receipts = @{}
function Protect-CleanupProof {
    param([string[]] $New = @())
    foreach ($path in $receipts.Keys) {
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $receipts[$path]) {
            throw "Build record changed after verification: $path"
        }
    }
    foreach ($name in $New) {
        $path = Join-Path $WorkRoot $name
        $receipts.Add($path, (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash)
    }
}
$work = @{WorkRoot=$WorkRoot}
& (Join-Path $PSScriptRoot 'Export-CleanPro.ps1') @work -SourceIso $SourceIso -Sha256 $Sha256
Protect-CleanupProof -New 'source-files.json','export.json'
$manifest = Read-CleanupManifest @work
Assert-X64BootCatalog -Path $SourceIso -ExpectedManifest $manifest
Test-OfflineCleanupImage @work -Stock
Protect-CleanupProof -New 'stock-inventory.json'
Invoke-CleanupOffline @work -RemoveApp $RemoveApp
Protect-CleanupProof -New 'serviced.json'
if ($RemoveCapability.Count) {
    Export-ServiceCheckpoint @work
    Protect-CleanupProof -New 'apps.json'
    Invoke-CleanupCapabilities @work -RemoveCapability $RemoveCapability
    Protect-CleanupProof -New 'components.json'
}
Export-CleanupPayload @work -Format $Format
Protect-CleanupProof -New 'payload.json'
Test-OfflineCleanupImage @work
Protect-CleanupProof -New 'final-inventory.json'
New-VerifiedCleanupIso @work -SourceIso $SourceIso -Sha256 $Sha256 -OutputPath $OutputPath -VolumeLabel $VolumeLabel -Manifest $manifest -OscdimgPath $OscdimgPath
