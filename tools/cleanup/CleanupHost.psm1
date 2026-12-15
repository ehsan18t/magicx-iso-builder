Set-StrictMode -Version Latest

function Get-CleanupDrive {
    param([string] $Root)
    return [IO.DriveInfo]::new($Root)
}

function Assert-CleanupPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [switch] $NewDirectory,
        [long] $RequiredBytes
    )

    $ErrorActionPreference = 'Stop'
    if ($Path -notmatch '^[A-Za-z]:\\') { throw 'Use an absolute local path.' }
    $current = $Path.Substring(0, 3)
    $drive = Get-CleanupDrive -Root $current
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS' -or
        $drive.AvailableFreeSpace -lt $RequiredBytes) {
        throw 'Use a local NTFS drive with adequate free space.'
    }

    # A normal-looking leaf can still be reached through a junction further up.
    $parts = $Path.Substring(3) -split '[\\/]'
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $part = $parts[$i]
        if (-not $part -or $part -match '[<>:"|?*\x00-\x1f]|[ .]\z') { throw "Invalid path component: $part" }
        $current = [IO.Path]::Combine($current, $part)
        if ($NewDirectory -and $i -eq $parts.Count - 1) {
            if (Test-Path -LiteralPath $current) { throw 'Use a new staging path.' }
            return
        }
        $item = Get-Item -LiteralPath $current -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Use a path without links or junctions: $current"
        }
        if (-not $item.PSIsContainer -and $i -lt $parts.Count - 1) {
            throw "Expected a directory: $current"
        }
    }
}

function Get-MountedIsoRoot {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Disk)

    $v = @(Get-Volume -DiskImage $Disk -ErrorAction Stop)
    if ($v.Count -ne 1 -or $v[0].DriveLetter -notmatch '^[a-z]$') { throw 'No unique media volume.' }
    return '{0}:\' -f $v[0].DriveLetter
}

Export-ModuleMember -Function Assert-CleanupPath, Get-MountedIsoRoot
