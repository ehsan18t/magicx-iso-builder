Set-StrictMode -Version Latest

function New-ImapiCandidate {
param([string]$MediaPath,[string]$OutputPath,[ValidatePattern('^[A-Za-z0-9_.-]{1,32}$')][string]$VolumeLabel)
$ErrorActionPreference='Stop'
$media=(Get-Item -LiteralPath $MediaPath -Force).FullName.TrimEnd('\')
$target=[IO.Path]::GetFullPath($OutputPath)
if ($target.StartsWith($media+'\',[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $target)) { throw 'Use fresh candidate outside media.' }
if (-not ('MagicXImapi' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class MagicXImapi {
 public static void Save(object source, long blocks, int blockSize, string path) {
  if (blocks <= 0 || blockSize != 2048) throw new InvalidDataException("Invalid sector geometry.");
  long size=checked(blocks*blockSize);
  var stream=(IStream)source;
  var buffer=new byte[1024*1024];
  IntPtr count=Marshal.AllocHGlobal(4);
  try {
   using(var f=File.Open(path,FileMode.CreateNew,FileAccess.Write,FileShare.None)) {
    while(f.Position<size){
     int want=(int)Math.Min(size-f.Position,buffer.Length);
     Marshal.WriteInt32(count,0);
     stream.Read(buffer,want,count);
     if(Marshal.ReadInt32(count)!=want) throw new EndOfStreamException("Short image read.");
     f.Write(buffer,0,want);
    }
    f.Flush(true);
   }
  } finally {Marshal.FreeHGlobal(count);}
 }
}
'@
}
$fs=New-Object -ComObject IMAPI2FS.MsftFileSystemImage
$fs.WorkingDirectory=(New-Item -Path ($target+'.scratch') -ItemType Directory).FullName
$fs.FreeMediaBlocks=0
$fs.FileSystemsToCreate=4
$fs.UDFRevision=0x102
$fs.VolumeName=$VolumeLabel
$streams=[object[]]::new(2)
$boots=[object[]]::new(2)
$paths=@('boot\etfsboot.com','efi\microsoft\boot\efisys.bin')
try {
 foreach ($i in 0,1) {
  $s=New-Object -ComObject ADODB.Stream
  $streams[$i]=$s
  $s.Type=1
  $s.Open()
  $s.LoadFromFile((Join-Path $media $paths[$i]))
  $b=New-Object -ComObject IMAPI2FS.BootOptions
  $b.AssignBootImage($s)
  # AssignBootImage guesses floppy emulation for the 1.44 MiB EFI asset.
  # Override that guess *after* assigning the image and keep both streams alive.
  $b.Emulation=0
  $b.PlatformId=@(0,0xEF)[$i]
  $boots[$i]=$b.psobject.BaseObject
 }
 $fs.BootImageOptionsArray=$boots
 $fs.Root.AddTree($media,$false)
 $image=$fs.CreateResultImage()
 [MagicXImapi]::Save($image.ImageStream,[long]$image.TotalBlocks,[int]$image.BlockSize,$target)
} finally {
 foreach ($s in $streams) { if ($s -and $s.State -eq 1) { $s.Close() } }
}
Get-Item -LiteralPath $target
}

function Read-CleanupManifest {
    param([string] $WorkRoot)
    $items = Get-Content -LiteralPath (Join-Path $WorkRoot 'source-files.json') -Raw | ConvertFrom-Json
    $manifest = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $items) {
        $manifest.Add($item.Path, $item)
    }
    foreach ($name in 'boot/etfsboot.com','efi/microsoft/boot/efisys.bin','sources/boot.wim','sources/install.wim','setup.exe') {
        if (-not $manifest.ContainsKey($name) -or $manifest[$name].Length -le 0) { throw "Missing required source asset: $name" }
    }
    foreach ($unsupported in 'sources/ei.cfg','sources/pid.txt','autounattend.xml','sources/install.esd') {
        if ($manifest.ContainsKey($unsupported)) { throw "Unsupported source override or payload: $unsupported" }
    }
    return ,$manifest
}

function New-VerifiedCleanupIso {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $WorkRoot,
        [Parameter(Mandatory)] [string] $SourceIso,
        [Parameter(Mandatory)] [string] $Sha256,
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [string] $VolumeLabel,
        [Parameter(Mandatory)] [Collections.Generic.Dictionary[string,object]] $Manifest,
        [string] $OscdimgPath
    )

    $ErrorActionPreference = 'Stop'
    $media = Join-Path $WorkRoot 'media'
    $candidate = Join-Path $WorkRoot 'verified-candidate.iso'
    if ((Test-Path -LiteralPath $OutputPath) -or (Test-Path -LiteralPath $candidate)) {
        throw 'Output and private candidate paths must be new.'
    }
    $export = Get-Content -LiteralPath (Join-Path $WorkRoot 'export.json') -Raw | ConvertFrom-Json
    $payload = Get-Content -LiteralPath (Join-Path $WorkRoot 'payload.json') -Raw | ConvertFrom-Json
    $final = Get-Content -LiteralPath (Join-Path $WorkRoot 'final-inventory.json') -Raw | ConvertFrom-Json
    $service = Get-Content -LiteralPath (Join-Path $WorkRoot 'serviced.json') -Raw | ConvertFrom-Json
    if ($export.SourceSha256 -ne $Sha256 -or $final.Apps.Count -ne $service.AfterCount -or
        $payload.Format -cnotin 'Esd','Wim') { throw 'Inconsistent inventory or export record.' }
    $name = if ($payload.Format -ceq 'Esd') { 'install.esd' } else { 'install.wim' }
    $relative = 'sources/' + $name
    $file = Join-Path $WorkRoot $name
    if ((Get-Item -LiteralPath $file -Force).Length -ne $payload.PayloadBytes -or
        (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $payload.PayloadSha256) {
        throw 'Final compressed payload differs from the verified export.'
    }
    Assert-CleanProImage -Path $file -Version $export.Version
    [IO.File]::Copy($file, (Join-Path $media $relative))
    $expected = [Collections.Generic.Dictionary[string,object]]::new($Manifest, [StringComparer]::OrdinalIgnoreCase)
    if (-not $expected.Remove('sources/install.wim')) { throw 'Missing original WIM in manifest.' }
    $expected.Add($relative, [pscustomobject]@{ Length = $payload.PayloadBytes; Hash = $payload.PayloadSha256 })
    if ($OscdimgPath) {
        New-BootableIso -MediaPath $media -OutputPath $candidate -VolumeLabel $VolumeLabel -OscdimgPath $OscdimgPath -ExpectedManifest $expected | Out-Null
    }
    else {
        New-ImapiCandidate -MediaPath $media -OutputPath $candidate -VolumeLabel $VolumeLabel | Out-Null
        Assert-RepackedMedia -CandidateIso $candidate -VolumeLabel $VolumeLabel -ExpectedManifest $expected
    }
    $length = (Get-Item -LiteralPath $candidate).Length
    if ($length -ge $export.SourceLength) { throw 'Candidate is not smaller than the original ISO.' }
    if ((Get-DiskImage -ImagePath $candidate).Attached) { throw 'Candidate already mounted.' }
    $disk = Mount-DiskImage -ImagePath $candidate -StorageType ISO -Access ReadOnly -PassThru
    try {
        $v = @(Get-Volume -DiskImage $disk)
        if ($v.Count -ne 1 -or $v[0].DriveLetter -notmatch '^[a-z]$' -or $v[0].FileSystem -ne 'UDF') {
            throw 'Expected one UDF volume.'
        }
        $root = '{0}:\' -f $v[0].DriveLetter
        Assert-CleanProImage -Path (Join-Path $root $relative) -Version $export.Version
        $boot = @(Get-WindowsImage -ImagePath (Join-Path $root 'sources\boot.wim'))
        if (-not ($boot | Where-Object { $_.ImageName -match 'Windows Setup' })) {
            throw 'No Windows Setup image in boot.wim.'
        }
    }
    finally { Dismount-DiskImage -InputObject $disk | Out-Null }
    if ((Get-FileHash -LiteralPath $SourceIso -Algorithm SHA256).Hash -ne $Sha256) {
        throw 'Original ISO changed during processing.'
    }
    $featurePath = Join-Path $WorkRoot 'components.json'
    $removedCapabilities = @()
    $storeCleaned = $false
    if (Test-Path -LiteralPath $featurePath -PathType Leaf) {
        $features = Get-Content -LiteralPath $featurePath -Raw | ConvertFrom-Json
        $removedCapabilities = @($features.RemovedCapabilities)
        $storeCleaned = $features.ComponentCleanup
    }
    $hash = (Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash
    [IO.File]::Move($candidate, $OutputPath)
    [pscustomobject]@{
        Path=$OutputPath; Sha256=$hash; Bytes=$length; OriginalBytes=$export.SourceLength
        SavedBytes=($export.SourceLength - $length); Edition='Windows 11 Pro'; Version=$export.Version
        Payload=$name; PayloadBytes=$payload.PayloadBytes; FilesChecked=$expected.Count
        RemovedApps=$service.Removed; RemovedCapabilities=$removedCapabilities
        ComponentCleanup=$storeCleaned; BootTested=$false
    }
}

Export-ModuleMember -Function Read-CleanupManifest, New-VerifiedCleanupIso
