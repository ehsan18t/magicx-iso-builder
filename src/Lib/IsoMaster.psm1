Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'IsoVerification.psm1') -DisableNameChecking

function Invoke-OscdimgTool {
    [CmdletBinding()]
    param([string] $Tool, [string[]] $Arguments)
    & $Tool @Arguments | Write-Verbose
    return $LASTEXITCODE
}

function New-BootableIso {
    <#
    .SYNOPSIS
        Master and verify stock x64 installation media, then atomically publish a new ISO.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileInfo])]
    param(
        [Parameter(Mandatory)] [string] $MediaPath,
        [Parameter(Mandatory)] [string] $OscdimgPath,
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9_.-]{1,32}$')] [string] $VolumeLabel,
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [Collections.Generic.Dictionary[string,object]] $ExpectedManifest
    )

    $ErrorActionPreference = 'Stop'
    $media = (Get-Item -LiteralPath $MediaPath -Force).FullName
    $target = [IO.Path]::GetFullPath($OutputPath)
    $parent = [IO.Path]::GetDirectoryName($target)
    $separator = [IO.Path]::DirectorySeparatorChar
    if ($target.StartsWith($media.TrimEnd($separator) + $separator, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Output must be outside the media tree: $target"
    }
    if (Test-Path -LiteralPath $target) {
        throw "Refusing to replace existing output: $target"
    }

    # Oscdimg requires order for media over 4.5 GB. Use it at any size.
    # These stock x64 paths are ASCII (also ANSI); WriteAllLines adds the trailing newline.
    $bootFiles = @(
        'boot\etfsboot.com', 'efi\microsoft\boot\efisys.bin',
        'bootmgr', 'bootmgr.efi', 'boot\bcd', 'boot\boot.sdi',
        'efi\boot\bootx64.efi', 'efi\microsoft\boot\bcd', 'sources\boot.wim'
    )
    foreach ($relative in $bootFiles) {
        $file = Join-Path $media $relative
        if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or
            (Get-Item -LiteralPath $file -Force).Length -le 0) {
            throw "Required x64 boot file missing or empty: $file"
        }
    }
    $bios = Join-Path $media 'boot\etfsboot.com'
    $uefi = Join-Path $media 'efi\microsoft\boot\efisys.bin'

    # Scratch stays outside the media and on the destination volume. File.Move refuses
    # to replace a destination claimed by another process even after our initial check.
    $stage = Join-Path $parent ('.magicx-' + [guid]::NewGuid().ToString('N'))
    $order = Join-Path $stage 'boot-order.txt'
    $candidate = Join-Path $stage 'image.iso'
    $biosCopy = Join-Path $stage 'bios.img'
    $uefiCopy = Join-Path $stage 'uefi.img'
    New-Item -Path $stage -ItemType Directory | Out-Null
    try {
        [IO.File]::WriteAllLines($order, $bootFiles, [Text.Encoding]::ASCII)
        # File-valued option grammar does not allow spaces; use simple relative
        # names from the private staging directory even when user paths have spaces.
        [IO.File]::Copy($bios, $biosCopy)
        [IO.File]::Copy($uefi, $uefiCopy)
        $arguments = @(
            '-m', '-h', '-o', '-u2', '-udfver102',
            "-l$VolumeLabel", '-yoboot-order.txt',
            '-bootdata:2#p0,e,bbios.img#pEF,e,buefi.img',
            $media, $candidate
        )
        Push-Location -LiteralPath $stage
        try { $code = Invoke-OscdimgTool -Tool $OscdimgPath -Arguments $arguments }
        finally { Pop-Location }
        if ($code -ne 0) { throw "Oscdimg failed with exit code $code." }
        if (-not [IO.File]::Exists($candidate) -or ([IO.FileInfo]::new($candidate)).Length -le 0) {
            throw 'Oscdimg did not produce a nonempty ISO.'
        }
        Assert-RepackedMedia -CandidateIso $candidate -VolumeLabel $VolumeLabel -ExpectedManifest $ExpectedManifest
        [IO.File]::Move($candidate, $target)
    }
    finally {
        try {
            [IO.File]::Delete($candidate)
            [IO.File]::Delete($order)
            [IO.File]::Delete($biosCopy)
            [IO.File]::Delete($uefiCopy)
            [IO.Directory]::Delete($stage)
        }
        catch {
            Write-Warning "Could not clean private mastering directory '$stage': $($_.Exception.Message)"
        }
    }

    return [IO.FileInfo]::new($target)
}

Export-ModuleMember -Function New-BootableIso
