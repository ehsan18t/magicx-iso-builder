BeforeAll {
    $module = Import-Module (Join-Path $PSScriptRoot '..\..\tools\cleanup\IsoVerification.psm1') -Force -PassThru
    # Scope the Storage stand-ins to this module. No real ISO is ever mounted.
    & $module {
        function script:Get-DiskImage { [CmdletBinding()] param($ImagePath) throw 'Unexpected query' }
        function script:Mount-DiskImage {
            [CmdletBinding()] param($ImagePath, $StorageType, $Access, [switch]$PassThru)
            throw 'Unexpected attachment'
        }
        function script:Get-Volume { [CmdletBinding()] param($DiskImage) throw 'Unexpected volume query' }
        function script:Dismount-DiskImage { [CmdletBinding()] param($InputObject) throw 'Unexpected detach' }
    }
}

AfterAll { Remove-Module -ModuleInfo $module }

Describe 'Media round trip' {
    BeforeEach {
        $media = Join-Path $TestDrive 'source'
        $copy = Join-Path $TestDrive 'copy'
        foreach ($tree in @($media, $copy)) {
            $folder = New-Item -ItemType Directory -Path (Join-Path $tree 'sources') -Force
            [IO.File]::WriteAllText((Join-Path $folder.FullName 'install.wim'), 'stub')
        }
    }

    It 'requires exactly the same file names and contents' {
        Assert-MediaTreeMatches -ExpectedRoot $media -ActualRoot $copy
        $file = Join-Path $copy 'sources\install.wim'
        [IO.File]::WriteAllText($file, 'same')
        { Assert-MediaTreeMatches -ExpectedRoot $media -ActualRoot $copy } | Should -Throw '*mismatch*'
        [IO.File]::Delete($file)
        { Assert-MediaTreeMatches -ExpectedRoot $media -ActualRoot $copy } | Should -Throw '*Missing*'
    }

    It 'detects changes against a frozen manifest even when both live trees match' {
        $manifest = Get-MediaTreeManifest -Root $media
        foreach ($tree in @($media, $copy)) {
            [IO.File]::WriteAllText((Join-Path $tree 'sources\install.wim'), 'same')
        }
        Assert-MediaTreeMatches -ExpectedRoot $media -ActualRoot $copy
        { Assert-MediaTreeMatchesExpected -ExpectedManifest $manifest -ActualRoot $copy } |
            Should -Throw '*mismatch*'
        $manifest.Count | Should -Be 1
    }

    It 'detects unexpected hidden files' {
        $hidden = Join-Path $copy '.extra'
        [IO.File]::WriteAllText($hidden, 'unexpected')
        if ([IO.Path]::DirectorySeparatorChar -eq '\') {
            [IO.File]::SetAttributes($hidden, [IO.FileAttributes]::Hidden)
        }
        { Assert-MediaTreeMatches -ExpectedRoot $media -ActualRoot $copy } | Should -Throw '*Unexpected*'
    }
}

Describe 'Candidate boot and attachment checks' {
    BeforeEach {
        $iso = Join-Path $TestDrive 'synthetic.iso'
        $bytes = [byte[]]::new(53 * 2048)
        $record = 17 * 2048
        [Text.Encoding]::ASCII.GetBytes('CD001').CopyTo($bytes, $record + 1)
        $bytes[$record + 6] = 1
        [Text.Encoding]::ASCII.GetBytes('EL TORITO SPECIFICATION').CopyTo($bytes, $record + 7)
        $bytes[$record + 71] = 18
        $catalog = 18 * 2048
        # Header ID + checksum 0x55aa + key bytes 0xaa55 sum to 0 mod 65536.
        $bytes[$catalog] = 1
        ([byte[]]@(0xAA,0x55,0x55,0xAA)).CopyTo($bytes, $catalog + 28)
        ([byte[]]@(0x88,0,0,0,0,0,4,0,19)).CopyTo($bytes, $catalog + 32)
        ([byte[]]@(0x91,0xEF,1,0)).CopyTo($bytes, $catalog + 64)
        ([byte[]]@(0x88,0,0,0,0,0,4,0,20)).CopyTo($bytes, $catalog + 96)
        $stage = Join-Path $TestDrive 'candidate-source'
        $biosDir = New-Item -ItemType Directory -Path (Join-Path $stage 'boot') -Force
        $efiDir = New-Item -ItemType Directory -Path (Join-Path $stage 'efi\microsoft\boot') -Force
        $biosBytes = [Text.Encoding]::ASCII.GetBytes('synthetic BIOS contents')
        $efiBytes = [byte[]]::new(65537)
        $efiBytes[0] = 0xA5
        $efiBytes[$efiBytes.Length - 1] = 0x5A
        [IO.File]::WriteAllBytes((Join-Path $biosDir.FullName 'etfsboot.com'), $biosBytes)
        [IO.File]::WriteAllBytes((Join-Path $efiDir.FullName 'efisys.bin'), $efiBytes)
        $biosBytes.CopyTo($bytes, 19 * 2048)
        $efiBytes.CopyTo($bytes, 20 * 2048)
        [IO.File]::WriteAllBytes($iso, $bytes)
        $manifest = Get-MediaTreeManifest -Root $stage

        Mock -ModuleName IsoVerification Get-DiskImage { [pscustomobject]@{ Attached = $false } }
        Mock -ModuleName IsoVerification Mount-DiskImage { [pscustomobject]@{ Id = 'ours' } }
        Mock -ModuleName IsoVerification Get-Volume { [pscustomobject]@{ DriveLetter = 'Q'; FileSystemLabel = 'MAGICX_TEST' } }
        Mock -ModuleName IsoVerification Dismount-DiskImage {}
        Mock -ModuleName IsoVerification Assert-MediaTreeMatchesExpected {}
    }

    It 'checks the mounted tree and releases only its own read-only attachment' {
        Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest
        Should -Invoke Mount-DiskImage -ModuleName IsoVerification -Times 1 -Exactly -ParameterFilter {
            $Access -eq 'ReadOnly' -and $StorageType -eq 'ISO' -and $PassThru
        }
        Should -Invoke Assert-MediaTreeMatchesExpected -ModuleName IsoVerification -Times 1 -Exactly -ParameterFilter {
            $ActualRoot -eq 'Q:\'
        }
        Should -Invoke Dismount-DiskImage -ModuleName IsoVerification -Times 1 -Exactly -ParameterFilter {
            $InputObject.Id -eq 'ours'
        }
    }

    It 'rejects invalid boot metadata before mounting: <label>' -ForEach @(
        @{ label = 'checksum'; position = 28; value = 0 }
        @{ label = 'not EFI'; position = 65; value = 0 }
        @{ label = 'nonbootable'; position = 96; value = 0 }
        @{ label = 'outside image'; position = 104; value = 255 }
    ) {
        $bytes[$catalog + $position] = $value
        [IO.File]::WriteAllBytes($iso, $bytes)
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } | Should -Throw
        Should -Invoke Mount-DiskImage -ModuleName IsoVerification -Times 0 -Exactly
    }

    It 'rejects altered boot assets even with well-formed catalog entries: <label>' -ForEach @(
        @{ label = 'wrong BIOS bytes'; position = 19 * 2048 }
        @{ label = 'corrupt EFI beyond its advertised load count'; position = 20 * 2048 + 65536 }
    ) {
        $bytes[$position] = 0
        [IO.File]::WriteAllBytes($iso, $bytes)
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } |
            Should -Throw '*boot asset mismatch*'
        Should -Invoke Mount-DiskImage -ModuleName IsoVerification -Times 0 -Exactly
    }

    It 'rejects boot assets spanning beyond the image even when the advertised load fits' {
        [IO.File]::WriteAllBytes($iso, $bytes[0..(22 * 2048 - 1)])
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } |
            Should -Throw '*boot asset length*'
        Should -Invoke Mount-DiskImage -ModuleName IsoVerification -Times 0 -Exactly
    }

    It 'rejects a different volume label and detaches before checking files' {
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'wrong_label' -ExpectedManifest $manifest } |
            Should -Throw '*label mismatch*'
        Should -Invoke Assert-MediaTreeMatchesExpected -ModuleName IsoVerification -Times 0 -Exactly
        Should -Invoke Dismount-DiskImage -ModuleName IsoVerification -Times 1 -Exactly
    }

    It 'does not detach an existing attachment' {
        Mock -ModuleName IsoVerification Get-DiskImage { [pscustomobject]@{ Attached = $true } }
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } | Should -Throw '*already mounted*'
        Should -Invoke Dismount-DiskImage -ModuleName IsoVerification -Times 0 -Exactly
    }

    It 'detaches even when the payload differs' {
        Mock -ModuleName IsoVerification Assert-MediaTreeMatchesExpected { throw 'unexpected inventory' }
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } | Should -Throw '*unexpected inventory*'
        Should -Invoke Dismount-DiskImage -ModuleName IsoVerification -Times 1 -Exactly
    }

    It 'reports detach failure instead of declaring the candidate valid' {
        Mock -ModuleName IsoVerification Dismount-DiskImage { throw 'detach failed' }
        { Assert-RepackedMedia -CandidateIso $iso -VolumeLabel 'magicx_test' -ExpectedManifest $manifest } | Should -Throw '*detach failed*'
    }
}
