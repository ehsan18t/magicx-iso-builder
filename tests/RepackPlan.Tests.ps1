BeforeAll {
    $module = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\Lib\RepackPlan.psm1'
    Import-Module $module -Force
}

Describe 'Get-RepackPlan (read only)' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -Path $root -ItemType Directory | Out-Null
        $source = Join-Path $root 'Original media.iso'
        [IO.File]::WriteAllText($source, 'input')
        $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
        $settings = @{
            source = @{ isoPath = $source; sha256 = $hash.ToLowerInvariant() }
            build  = @{ workDirectory = Join-Path $root 'scratch' }
            output = @{ directory = Join-Path $root 'new folder'; isoName = 'copy.iso'; volumeLabel = 'CONTROL' }
        }
    }

    It 'checks the supplied hash and computes complete names without creating any directories' {
        $plan = Get-RepackPlan -Settings $settings
        $plan.ExpectedHash | Should -BeExactly $hash
        $plan.SourceLength | Should -Be 5
        $plan.OutputIso | Should -Be (Join-Path $settings.output.directory 'copy.iso')
        $plan.ReportPath | Should -Be "$($plan.OutputIso).report.json"
        $plan.VolumeLabel | Should -BeExactly 'CONTROL'
        @(Get-ChildItem -LiteralPath $root -Force).Count | Should -Be 1
        [IO.File]::ReadAllText($source) | Should -BeExactly 'input'
    }

    It 'refuses absent, malformed or mismatching expected hashes' {
        foreach ($invalid in @($null, 'abc', ('0' * 64))) {
            $settings.source.sha256 = $invalid
            { Get-RepackPlan -Settings $settings } | Should -Throw
        }
    }

    It 'rejects source aliases and keeps source bytes intact' {
        $settings.output.directory = Join-Path $root 'dir\..'
        $settings.output.isoName = 'Original media.iso'
        { Get-RepackPlan -Settings $settings } | Should -Throw '*source ISO*'
        (Get-FileHash -LiteralPath $source).Hash | Should -Be $hash
    }

    It 'does not replace an existing output or report' {
        $settings.output.directory = $root
        foreach ($leaf in 'copy.iso', 'other.iso.report.json') {
            $settings.output.isoName = $leaf -replace '\.report\.json$', ''
            $path = Join-Path $root $leaf
            [IO.File]::WriteAllText($path, 'previous result')
            { Get-RepackPlan -Settings $settings } | Should -Throw '*already exists*'
            [IO.File]::ReadAllText($path) | Should -BeExactly 'previous result'
        }
    }

    It 'rejects a work path conflicting with the future output' {
        $settings.build.workDirectory = Join-Path $settings.output.directory 'copy.iso\cache'
        { Get-RepackPlan -Settings $settings } | Should -Throw '*conflicts with output*'
    }

    It 'rejects path traversal, reserved output names and malformed labels' {
        foreach ($name in '..\escape.iso', 'sub/output.iso', 'NUL.iso', 'a:other.iso', 'archive.bin') {
            $settings.output.isoName = $name
            { Get-RepackPlan -Settings $settings } | Should -Throw '*isoName*'
        }
        $settings.output.isoName = 'image.iso'
        $settings.output.volumeLabel = 'invalid#label'
        { Get-RepackPlan -Settings $settings } | Should -Throw '*volumeLabel*'
    }

    It 'rejects relative, UNC, device paths, and files used as directories' {
        foreach ($value in 'relative', 'C:relative', '\\example\share', '\\?\C:\device', $source) {
            $settings.build.workDirectory = $value
            { Get-RepackPlan -Settings $settings } | Should -Throw
        }
    }

    It 'rejects empty files and folders masquerading as images' {
        [IO.File]::WriteAllBytes($source, [byte[]]@())
        { Get-RepackPlan -Settings $settings } | Should -Throw '*nonempty*'
        $settings.source.isoPath = $root
        { Get-RepackPlan -Settings $settings } | Should -Throw '*nonempty*'
    }

    It 'rejects a redirected output ancestor without traversing it' {
        $real = Join-Path $root 'real'
        $link = Join-Path $root 'link'
        New-Item -ItemType Directory -Path $real | Out-Null
        $kind = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'Junction' } else { 'SymbolicLink' }
        New-Item -ItemType $kind -Path $link -Target $real -ErrorAction Stop | Out-Null
        $settings.output.directory = Join-Path $link 'new'
        { Get-RepackPlan -Settings $settings } | Should -Throw '*links or junctions*'
        @(Get-ChildItem -LiteralPath $real).Count | Should -Be 0
    }
}
