Set-StrictMode -Version Latest

function Assert-X64BootCatalog {
    # This is a format check for the small, no-emulation dual-boot catalog we
    # request from Oscdimg, not a generic CD reader or a substitute for booting.
    param([string] $Path, $ExpectedManifest)

    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        $stream = $reader.BaseStream
        $stream.Position = 17 * 2048
        $record = $reader.ReadBytes(2048)
        if ($record.Length -ne 2048 -or $record[0] -ne 0 -or $record[6] -ne 1 -or
            [Text.Encoding]::ASCII.GetString($record, 1, 5) -cne 'CD001' -or
            [Text.Encoding]::ASCII.GetString($record, 7, 23) -cne 'EL TORITO SPECIFICATION') {
            throw 'Missing El Torito boot record.'
        }

        $catalogOffset = [long][BitConverter]::ToUInt32($record, 71) * 2048
        if ($catalogOffset -lt (18 * 2048) -or $catalogOffset + 2048 -gt $stream.Length) {
            throw 'Invalid El Torito catalog location.'
        }
        $stream.Position = $catalogOffset
        $catalog = $reader.ReadBytes(2048)
        $sum = 0
        for ($i = 0; $i -lt 32; $i += 2) { $sum += [BitConverter]::ToUInt16($catalog, $i) }
        if ($catalog[0] -ne 1 -or $catalog[30] -ne 0x55 -or $catalog[31] -ne 0xAA -or
            ($sum -band 0xffff) -ne 0) {
            throw 'Invalid El Torito catalog validation entry.'
        }

        # The default entry inherits the validation entry's platform ID. Each
        # additional section supplies its own platform ID and count of records.
        $platforms = @{}
        $platform = $catalog[1]
        $offset = 32
        $count = 1
        $last = $false
        while ($true) {
            if ($count -eq 0 -or $offset + 32 * $count -gt $catalog.Length) {
                throw 'Invalid El Torito section length.'
            }
            for ($i = 0; $i -lt $count; $i++) {
                if ($catalog[$offset] -eq 0x88 -and $catalog[$offset + 1] -eq 0) {
                    $start = [long][BitConverter]::ToUInt32($catalog, $offset + 8) * 2048
                    $size = [BitConverter]::ToUInt16($catalog, $offset + 6) * 512
                    if ($platforms.ContainsKey([int]$platform) -or $start -lt (18 * 2048) -or
                        $start -eq $catalogOffset -or ($size -eq 0 -and $platform -ne 0xEF) -or
                        $start + $size -gt $stream.Length) {
                        throw 'Invalid El Torito boot image extent.'
                    }
                    $platforms[[int]$platform] = $start
                }
                $offset += 32
            }
            if ($last) { break }
            if ($offset -ge $catalog.Length -or $catalog[$offset] -notin 0x90, 0x91) {
                throw 'Missing El Torito boot section.'
            }
            $last = $catalog[$offset] -eq 0x91
            $platform = $catalog[$offset + 1]
            $count = [BitConverter]::ToUInt16($catalog, $offset + 2)
            $offset += 32
        }
        if (-not $platforms.ContainsKey(0) -or -not $platforms.ContainsKey(0xEF) -or
            $platforms[0] -eq $platforms[0xEF]) {
            throw 'Expected separate bootable BIOS and UEFI images.'
        }

        # The catalog's sector count describes firmware loading, not necessarily
        # the complete asset. Compare the full original asset at each catalog LBA.
        $bootEnd = @{}
        foreach ($asset in @(
            @{ Platform = 0; Relative = 'boot/etfsboot.com' },
            @{ Platform = 0xEF; Relative = 'efi/microsoft/boot/efisys.bin' }
        )) {
            $relative = $asset.Relative
            if (-not $ExpectedManifest.ContainsKey($relative)) {
                throw "Missing original boot asset: $relative"
            }
            $expected = $ExpectedManifest[$relative]
            $start = $platforms[$asset.Platform]
            $end = $start + $expected.Length
            if ($expected.Length -le 0 -or $end -gt $stream.Length -or
                ($start -lt $catalogOffset + 2048 -and $end -gt $catalogOffset)) {
                throw "Invalid El Torito boot asset length: $relative"
            }
            $bootEnd[$asset.Platform] = $end
            $stream.Position = $start
            $sha = [Security.Cryptography.SHA256]::Create()
            try {
                $remaining = $expected.Length
                while ($remaining -gt 0) {
                    $count = [int][Math]::Min([long]65536, $remaining)
                    $chunk = $reader.ReadBytes($count)
                    if ($chunk.Length -ne $count) { throw "Truncated El Torito boot asset: $relative" }
                    [void]$sha.TransformBlock($chunk, 0, $count, $chunk, 0)
                    $remaining -= $count
                }
                [void]$sha.TransformFinalBlock([byte[]]::new(0), 0, 0)
                if ([BitConverter]::ToString($sha.Hash).Replace('-', '') -ne $expected.Hash) {
                    throw "El Torito boot asset mismatch: $relative"
                }
            }
            finally { $sha.Dispose() }
        }
        if ($platforms[0] -lt $bootEnd[0xEF] -and $platforms[0xEF] -lt $bootEnd[0]) {
            throw 'El Torito boot assets overlap.'
        }
    }
    finally { $reader.Dispose() }
}

function Get-MediaTreeManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Root)

    $ErrorActionPreference = 'Stop'
    $manifest = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $base = (Get-Item -LiteralPath $Root -Force).FullName.TrimEnd('\', '/')
    foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -File -Force) {
        $relative = $file.FullName.Substring($base.Length + 1).Replace('\', '/')
        $manifest.Add($relative, [pscustomobject]@{
            Length = $file.Length
            Hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        })
    }
    if ($manifest.Count -eq 0) { throw 'The original media tree is empty.' }
    return ,$manifest
}

function Assert-MediaTreeMatchesExpected {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Collections.Generic.Dictionary[string,object]] $ExpectedManifest,
        [Parameter(Mandatory)] [string] $ActualRoot
    )

    $ErrorActionPreference = 'Stop'
    if ($ExpectedManifest.Count -eq 0) { throw 'The original media manifest is empty.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $base = (Get-Item -LiteralPath $ActualRoot -Force).FullName.TrimEnd('\', '/')
    foreach ($file in Get-ChildItem -LiteralPath $ActualRoot -Recurse -File -Force) {
        $relative = $file.FullName.Substring($base.Length + 1).Replace('\', '/')
        if (-not $ExpectedManifest.ContainsKey($relative) -or -not $seen.Add($relative)) {
            throw "Unexpected file in repack: $relative"
        }
        $original = $ExpectedManifest[$relative]
        if ($file.Length -ne $original.Length -or
            (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $original.Hash) {
            throw "Repacked content mismatch: $relative"
        }
    }
    foreach ($relative in $ExpectedManifest.Keys) {
        if (-not $seen.Contains($relative)) { throw "Missing from repack: $relative" }
    }
}

function Assert-MediaTreeMatches {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ExpectedRoot,
        [Parameter(Mandatory)] [string] $ActualRoot
    )
    Assert-MediaTreeMatchesExpected -ExpectedManifest (Get-MediaTreeManifest -Root $ExpectedRoot) -ActualRoot $ActualRoot
}

function Assert-RepackedMedia {
    <#
    .SYNOPSIS
        Check the candidate's boot assets, label, and every file against the original manifest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $CandidateIso,
        [Parameter(Mandatory)] [string] $VolumeLabel,
        [Parameter(Mandatory)] [Collections.Generic.Dictionary[string,object]] $ExpectedManifest
    )

    $ErrorActionPreference = 'Stop'
    Assert-X64BootCatalog -Path $CandidateIso -ExpectedManifest $ExpectedManifest
    if ((Get-DiskImage -ImagePath $CandidateIso -ErrorAction Stop).Attached) {
        throw 'The candidate is already mounted; refusing to take ownership.'
    }
    $disk = Mount-DiskImage -ImagePath $CandidateIso -StorageType ISO -Access ReadOnly -PassThru -ErrorAction Stop
    try {
        $volumes = @(Get-Volume -DiskImage $disk -ErrorAction Stop)
        if ($volumes.Count -ne 1 -or $volumes[0].DriveLetter -notmatch '^[a-z]$') {
            throw 'Expected one mounted ISO volume with a drive letter.'
        }
        if (-not [string]::Equals($VolumeLabel, $volumes[0].FileSystemLabel, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Repacked volume label mismatch: expected '$VolumeLabel', got '$($volumes[0].FileSystemLabel)'."
        }
        Assert-MediaTreeMatchesExpected -ExpectedManifest $ExpectedManifest -ActualRoot ('{0}:\' -f $volumes[0].DriveLetter)
    }
    finally {
        Dismount-DiskImage -InputObject $disk -ErrorAction Stop | Out-Null
    }
}

Export-ModuleMember -Function Assert-X64BootCatalog, Assert-RepackedMedia, Get-MediaTreeManifest, Assert-MediaTreeMatchesExpected, Assert-MediaTreeMatches
