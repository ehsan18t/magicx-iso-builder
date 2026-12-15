#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Dism.psm1') -Force

    function New-FakeTool {
        param([string] $Path)
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -LiteralPath $Path -Value 'fake' -Encoding UTF8
        return $Path
    }
}

Describe 'Find-DeploymentTool' {

    It 'finds a tool nested under a search root' {
        $root = Join-Path $TestDrive 'kit1'
        $expected = New-FakeTool -Path (Join-Path $root 'Deployment Tools\amd64\Oscdimg\oscdimg.exe')

        Find-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) | Should -Be $expected
    }

    It 'prefers the highest version directory when the tool appears more than once' {
        $root = Join-Path $TestDrive 'kit2'
        New-FakeTool -Path (Join-Path $root 'bin\10.0.22621.0\amd64\oscdimg.exe') | Out-Null
        $newer = New-FakeTool -Path (Join-Path $root 'bin\10.0.26100.0\amd64\oscdimg.exe')

        Find-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) | Should -Be $newer
    }

    It 'compares version directories numerically rather than as text' {
        # 10.0.9.0 sorts after 10.0.10.0 as text, which would pick the older kit.
        $root = Join-Path $TestDrive 'kit3'
        New-FakeTool -Path (Join-Path $root 'bin\10.0.9.0\amd64\oscdimg.exe') | Out-Null
        $newer = New-FakeTool -Path (Join-Path $root 'bin\10.0.10.0\amd64\oscdimg.exe')

        Find-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) | Should -Be $newer
    }

    It 'skips a search root that does not exist' {
        $root = Join-Path $TestDrive 'kit4'
        $expected = New-FakeTool -Path (Join-Path $root 'oscdimg.exe')

        Find-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @((Join-Path $TestDrive 'nope'), $root) |
            Should -Be $expected
    }

    It 'returns null when the tool is nowhere under the search roots' {
        $root = Join-Path $TestDrive 'kit5'
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        Find-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) | Should -BeNullOrEmpty
    }
}

Describe 'Assert-DeploymentTool' {

    It 'returns the path when the tool is present' {
        $root = Join-Path $TestDrive 'kit6'
        $expected = New-FakeTool -Path (Join-Path $root 'oscdimg.exe')

        Assert-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) | Should -Be $expected
    }

    It 'throws an actionable message naming the tool and how to get it' {
        $root = Join-Path $TestDrive 'kit7'
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        { Assert-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) } |
            Should -Throw -ExpectedMessage '*oscdimg.exe*'
    }

    It 'names the Windows ADK Deployment Tools feature in the failure' {
        $root = Join-Path $TestDrive 'kit8'
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        { Assert-DeploymentTool -Name 'oscdimg.exe' -SearchRoots @($root) } |
            Should -Throw -ExpectedMessage '*Deployment Tools*'
    }
}

Describe 'DISM exit codes' {

    It 'treats 0 as success' {
        Test-DismExitCodeSuccess -ExitCode 0 | Should -BeTrue
    }

    It 'treats 3010 as success with a reboot pending' {
        # DISM returns 3010 when the operation worked and wants a reboot. Treating it as a
        # failure would abort a build that actually succeeded.
        Test-DismExitCodeSuccess -ExitCode 3010 | Should -BeTrue
        Get-DismExitCodeMeaning -ExitCode 3010 | Should -Match 'reboot'
    }

    It 'treats an arbitrary non-zero code as failure' {
        Test-DismExitCodeSuccess -ExitCode 1 | Should -BeFalse
    }

    It 'explains 0x800F081E, the code you get when a package does not apply to the image' {
        $meaning = Get-DismExitCodeMeaning -ExitCode 0x800F081E
        $meaning | Should -Match 'not applicable'
    }

    It 'maps the code whether it arrives signed or unsigned' {
        # PowerShell parses an eight-digit hex literal as Int32, so 0x800F081E is already
        # negative, and that is the form $LASTEXITCODE hands over. DISM's own log and the
        # Microsoft docs quote the unsigned form. Both have to map, or the single most
        # common integration error gets reported as "unknown DISM error".
        $signed = [int]0x800F081E
        # 0xFFFFFFFFL, not 0xFFFFFFFF: the latter is Int32 -1, which makes the mask a no-op.
        $unsigned = [long]$signed -band 0xFFFFFFFFL

        $signed | Should -BeLessThan 0
        $unsigned | Should -BeGreaterThan 0

        Get-DismExitCodeMeaning -ExitCode $signed | Should -Match 'not applicable'
        Get-DismExitCodeMeaning -ExitCode $unsigned | Should -Match 'not applicable'
        Test-DismExitCodeSuccess -ExitCode $signed | Should -BeFalse
    }

    It 'explains 0x800F0805, an invalid image path' {
        Get-DismExitCodeMeaning -ExitCode 0x800F0805 | Should -Match 'path'
    }

    It 'never throws on an unmapped code and shows it in hex' {
        $meaning = Get-DismExitCodeMeaning -ExitCode 12345
        $meaning | Should -Not -BeNullOrEmpty
        $meaning | Should -Match '0x'
    }
}
