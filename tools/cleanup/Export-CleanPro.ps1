param(
    [Parameter(Mandatory)] [string] $SourceIso,
    [Parameter(Mandatory)] [ValidatePattern('^[a-fA-F0-9]{64}$')] [string] $Sha256,
    [Parameter(Mandatory)] [string] $WorkRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Get-Item -LiteralPath $SourceIso -Force
if ($source.PSIsContainer -or $source.Extension -ne '.iso') { throw 'Supply a stock ISO.' }
if ($WorkRoot -notmatch '^[A-Za-z]:\\' -or (Test-Path -LiteralPath $WorkRoot)) {
    throw 'Use a new absolute local staging path.'
}
$parent = Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($WorkRoot)) -Force
if (-not $parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'The build parent must be a local directory, not a junction.'
}
$drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($parent.FullName))
if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS' -or
    $drive.AvailableFreeSpace -lt ([Math]::Max([long](55GB),[long](6 * $source.Length)))) {
    throw 'Use a local NTFS drive with adequate free space.'
}
if ((Get-DiskImage -ImagePath $source.FullName).Attached) { throw 'Source already mounted.' }
if ((Get-FileHash -LiteralPath $source.FullName -Algorithm SHA256).Hash -ne $Sha256) {
    throw 'Source SHA-256 mismatch.'
}
$disk = Mount-DiskImage -ImagePath $source.FullName -StorageType ISO -Access ReadOnly -PassThru
try {
    $v = @(Get-Volume -DiskImage $disk)
    if ($v.Count -ne 1 -or $v[0].DriveLetter -notmatch '^[a-z]$') { throw 'No unique media volume.' }
    $root = '{0}:\' -f $v[0].DriveLetter
    $images = @(Get-ChildItem -LiteralPath ($root+'sources') -File -Force |
        Where-Object { $_.Name -match '^install\d*\.(wim|esd|swm)$' })
    if ($images.Count -ne 1 -or $images[0].Name -ne 'install.wim') { throw 'Expected one install.wim.' }
    $wim = $images[0].FullName
    $editions = @(Get-WindowsImage -ImagePath $wim)
    $pro = @($editions | Where-Object { $_.ImageName -ceq 'Windows 11 Pro' })
    if ($pro.Count -ne 1) { throw 'Expected exactly one Windows 11 Pro edition.' }
    $info = Get-WindowsImage -ImagePath $wim -Index $pro[0].ImageIndex
    if ($info.EditionId -ne 'Professional' -or $info.Architecture -ne 9 -or
        $info.InstallationType -ne 'Client' -or (@($info.Languages) -join ',') -ne 'en-US') {
        throw 'Expected x64 Professional client with en-US only.'
    }
    $WorkRoot = (New-Item -ItemType Directory -Path $WorkRoot).FullName
    $media = (New-Item -ItemType Directory -Path (Join-Path $WorkRoot 'media')).FullName
    $scratch = (New-Item -ItemType Directory -Path (Join-Path $WorkRoot 'scratch')).FullName
    $base = Join-Path $WorkRoot 'pro.wim'
    $log = Join-Path $WorkRoot 'export.log'
    Write-Host "Verifying stock source and staging $($info.ImageName), index $($info.ImageIndex) of $($editions.Count)."
    $files = @(
        foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -Force) {
            $relative = $file.FullName.Substring($root.Length)
            $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
            if ($file.FullName -ne $wim) {
                $target = Join-Path $media $relative
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                [IO.File]::Copy($file.FullName, $target)
                if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $hash) {
                    throw "Stock media copy mismatch: $relative."
                }
            }
            [pscustomobject]@{ Path = $relative.Replace('\','/'); Hash = $hash; Length = $file.Length }
        }
    )
    $files | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $WorkRoot 'source-files.json') -Encoding UTF8
    Write-Host "Hashed $($files.Count) original files. Exporting just the Pro image."
    Export-WindowsImage -SourceImagePath $wim -SourceIndex $info.ImageIndex -DestinationImagePath $base -CompressionType Max -CheckIntegrity -LogPath $log -ScratchDirectory $scratch | Out-Null
    $actual = @(Get-WindowsImage -ImagePath $base)
    if ($actual.Count -ne 1 -or $actual[0].ImageIndex -ne 1) { throw 'Unexpected export layout.' }
    $check = Get-WindowsImage -ImagePath $base -Index 1
    foreach ($property in 'ImageName','EditionId','Architecture','InstallationType','Version','Languages') {
        if (($info.$property -join ',') -cne ($check.$property -join ',')) { throw "Exported image mismatch: $property." }
    }
    $receipt = [ordered]@{
        SourceSha256 = $Sha256; SourceLength = $source.Length; SourceEditionCount = $editions.Count
        SourceIndex = $info.ImageIndex; SourceInstallBytes = $images[0].Length
        Version = [string]$info.Version; ExportBytes = (Get-Item -LiteralPath $base).Length
        ExportSHA256 = (Get-FileHash -LiteralPath $base -Algorithm SHA256).Hash
    }
    $json = $receipt | ConvertTo-Json
    $json | Set-Content -LiteralPath (Join-Path $WorkRoot 'export.json') -Encoding UTF8
    Write-Host $json
}
finally {
    Dismount-DiskImage -InputObject $disk | Out-Null
}
