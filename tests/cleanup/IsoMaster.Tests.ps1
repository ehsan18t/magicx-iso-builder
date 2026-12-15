BeforeAll {
    $module = Import-Module (Join-Path $PSScriptRoot '..\..\tools\cleanup\IsoMaster.psm1') -Force -PassThru
}

AfterAll { Remove-Module -ModuleInfo $module }

Describe 'Publishing a verified repack' {
    BeforeEach {
        $media = Join-Path $TestDrive 'stock media'
        $out = Join-Path $TestDrive ('output folder ' + [guid]::NewGuid().ToString('N'))
        $target = Join-Path $out 'result.iso'
        [void][IO.Directory]::CreateDirectory($out)
        $assets = @(
            'boot\etfsboot.com', 'efi\microsoft\boot\efisys.bin',
            'bootmgr', 'bootmgr.efi', 'boot\bcd', 'boot\boot.sdi',
            'efi\boot\bootx64.efi', 'efi\microsoft\boot\bcd', 'sources\boot.wim'
        )
        foreach ($asset in $assets) {
            $file = Join-Path $media $asset
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
            [IO.File]::WriteAllText($file, 'fixture')
        }

        $manifest = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
        $manifest.Add('fixture', 'expected')
        $options = @{
            MediaPath = $media; OscdimgPath = 'fixture-tool'
            VolumeLabel = 'TEST_X64'; OutputPath = $target
            ExpectedManifest = $manifest
        }
        Mock -ModuleName IsoMaster Invoke-OscdimgTool {
            [IO.File]::WriteAllText($Arguments[-1], 'candidate')
            return 0
        }
        Mock -ModuleName IsoMaster Assert-RepackedMedia {}
    }

    AfterEach {
        @(Get-ChildItem -LiteralPath $out -Force -Filter '.magicx-*').Count | Should -Be 0
    }

    It 'preserves boot arguments with spaces and verifies staged bytes before publishing' {
        Mock -ModuleName IsoMaster Invoke-OscdimgTool {
            $Arguments[-2] | Should -Be $media
            $Arguments | Should -Contain '-h'
            $Arguments | Should -Contain '-lTEST_X64'
            $Arguments | Should -Contain '-bootdata:2#p0,e,bbios.img#pEF,e,buefi.img'
            $Arguments | Should -Contain '-yoboot-order.txt'
            $cwd = (Get-Location).Path
            $cwd | Should -Be ([IO.Path]::GetDirectoryName($Arguments[-1]))
            [IO.File]::ReadAllText((Join-Path $cwd 'bios.img')) | Should -Be 'fixture'
            [IO.File]::ReadAllText((Join-Path $cwd 'uefi.img')) | Should -Be 'fixture'
            $bytes = [IO.File]::ReadAllBytes((Join-Path $cwd 'boot-order.txt'))
            $bytes[-1] | Should -Be 10
            [Text.Encoding]::ASCII.GetString($bytes).TrimEnd() | Should -Be ($assets -join [Environment]::NewLine)
            [IO.File]::WriteAllText($Arguments[-1], 'candidate')
            return 0
        }
        Mock -ModuleName IsoMaster Assert-RepackedMedia {
            $ExpectedManifest.fixture | Should -Be 'expected'
            $VolumeLabel | Should -Be 'TEST_X64'
            $CandidateIso | Should -Not -Be $target
            [IO.File]::ReadAllText($CandidateIso) | Should -Be 'candidate'
            [IO.File]::Exists($target) | Should -BeFalse
        }
        $result = New-BootableIso @options
        Should -Invoke Assert-RepackedMedia -ModuleName IsoMaster -Times 1 -Exactly
        $result.FullName | Should -Be $target
        [IO.File]::ReadAllText($target) | Should -Be 'candidate'
    }

    It 'leaves no ISO on verification failure' {
        Mock -ModuleName IsoMaster Assert-RepackedMedia { throw 'payload mismatch' }
        { New-BootableIso @options } | Should -Throw '*payload mismatch*'
        [IO.File]::Exists($target) | Should -BeFalse
    }

    It 'rejects a partial image from a failed tool before verification' {
        Mock -ModuleName IsoMaster Invoke-OscdimgTool {
            [IO.File]::WriteAllText($Arguments[-1], 'partial')
            return 3
        }
        { New-BootableIso @options } | Should -Throw '*exit code 3*'
        Should -Invoke Assert-RepackedMedia -ModuleName IsoMaster -Times 0 -Exactly
        [IO.File]::Exists($target) | Should -BeFalse
    }

    It 'rejects an empty candidate even with exit code zero' {
        Mock -ModuleName IsoMaster Invoke-OscdimgTool {
            [IO.File]::WriteAllText($Arguments[-1], '')
            return 0
        }
        { New-BootableIso @options } | Should -Throw '*nonempty ISO*'
        Should -Invoke Assert-RepackedMedia -ModuleName IsoMaster -Times 0 -Exactly
        [IO.File]::Exists($target) | Should -BeFalse
    }

    It 'never replaces a preexisting output' {
        [IO.File]::WriteAllText($target, 'original')
        { New-BootableIso @options } | Should -Throw '*existing output*'
        Should -Invoke Invoke-OscdimgTool -ModuleName IsoMaster -Times 0 -Exactly
        [IO.File]::ReadAllText($target) | Should -Be 'original'
    }

    It 'respects a competing writer that claims the output during verification' {
        Mock -ModuleName IsoMaster Assert-RepackedMedia {
            [IO.File]::WriteAllText($target, 'other build')
        }
        { New-BootableIso @options } | Should -Throw
        [IO.File]::ReadAllText($target) | Should -Be 'other build'
    }

    It 'stops before mastering if the UEFI boot image is missing' {
        [IO.File]::Delete((Join-Path $media 'efi\microsoft\boot\efisys.bin'))
        { New-BootableIso @options } | Should -Throw '*boot file missing*'
        Should -Invoke Invoke-OscdimgTool -ModuleName IsoMaster -Times 0 -Exactly
        [IO.File]::Exists($target) | Should -BeFalse
    }
}
