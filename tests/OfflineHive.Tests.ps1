#Requires -Modules Pester

<#
    These tests use a real registry hive, produced by saving HKCU\Environment, and really
    load it under HKLM. They need an elevated session; reg load requires SeRestorePrivilege.
    When not elevated the whole file is skipped rather than reported as failing, because a
    non-elevated run says nothing about whether the code is correct.
#>

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\OfflineHive.psm1') -Force

    $script:IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)

    function New-TestHive {
        param([string] $Directory)
        if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
        $path = Join-Path $Directory ("hive-{0}.dat" -f [guid]::NewGuid().ToString('n'))
        & reg.exe save 'HKCU\Environment' $path /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not create a test hive (reg save exit $LASTEXITCODE)." }
        return $path
    }

    function New-MountName {
        return 'MAGICX_TEST_' + [guid]::NewGuid().ToString('n').Substring(0, 8)
    }

    function Test-HiveLoaded {
        param([string] $MountName)
        & reg.exe query "HKLM\$MountName" *> $null
        return ($LASTEXITCODE -eq 0)
    }
}

Describe 'Mount and dismount' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    It 'makes the hive visible under HKLM while mounted' {
        $hive = New-TestHive -Directory $TestDrive
        $name = New-MountName
        try {
            Mount-OfflineHive -HivePath $hive -MountName $name | Out-Null
            Test-HiveLoaded -MountName $name | Should -BeTrue
        }
        finally {
            Dismount-OfflineHive -MountName $name -ErrorAction SilentlyContinue
        }
    }

    It 'leaves nothing loaded after dismount' {
        $hive = New-TestHive -Directory $TestDrive
        $name = New-MountName

        Mount-OfflineHive -HivePath $hive -MountName $name | Out-Null
        Dismount-OfflineHive -MountName $name

        Test-HiveLoaded -MountName $name | Should -BeFalse
    }

    It 'throws naming the file when the hive does not exist' {
        $missing = Join-Path $TestDrive 'no-such-hive.dat'

        { Mount-OfflineHive -HivePath $missing -MountName (New-MountName) } |
            Should -Throw -ExpectedMessage '*no-such-hive.dat*'
    }

    It 'throws naming the mount when dismounting something that is not mounted' {
        { Dismount-OfflineHive -MountName 'MAGICX_NOT_MOUNTED_XYZ' } |
            Should -Throw -ExpectedMessage '*MAGICX_NOT_MOUNTED_XYZ*'
    }
}

Describe 'Reading and writing values' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    BeforeEach {
        $script:Hive = New-TestHive -Directory $TestDrive
        $script:Mount = New-MountName
        Mount-OfflineHive -HivePath $script:Hive -MountName $script:Mount | Out-Null
    }

    AfterEach {
        Dismount-OfflineHive -MountName $script:Mount -ErrorAction SilentlyContinue
    }

    It 'round-trips a dword' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Flag' -Kind 'dword' -Data 1
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Flag' | Should -Be 1
    }

    It 'round-trips a qword' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Big' -Kind 'qword' -Data 4294967296
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Big' | Should -Be 4294967296
    }

    It 'round-trips a string' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Text' -Kind 'string' -Data 'hello'
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Text' | Should -Be 'hello'
    }

    It 'round-trips an expandstring without expanding it on write' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Exp' -Kind 'expandstring' -Data '%SystemRoot%\test'
        # DoNotExpandEnvironmentNames matters here: expanding at build time would bake this
        # machine's paths into the image.
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Exp' | Should -Be '%SystemRoot%\test'
    }

    It 'round-trips a multistring' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Many' -Kind 'multistring' -Data @('a', 'b')
        (Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Many') -join ',' | Should -Be 'a,b'
    }

    It 'round-trips binary data' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Bin' -Kind 'binary' -Data ([byte[]]@(1, 2, 255))
        (Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Bin') -join ',' | Should -Be '1,2,255'
    }

    It 'creates intermediate keys that do not exist yet' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'A\B\C\D' -Name 'Deep' -Kind 'dword' -Data 7

        Test-OfflineRegistryKey -MountName $script:Mount -Key 'A\B\C\D' | Should -BeTrue
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'A\B\C\D' -Name 'Deep' | Should -Be 7
    }

    It 'returns null for a value that is not there' {
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Absent' | Should -BeNullOrEmpty
    }

    It 'returns null rather than throwing for a key that is not there' {
        Get-OfflineRegistryValue -MountName $script:Mount -Key 'No\Such\Key' -Name 'Absent' | Should -BeNullOrEmpty
    }

    It 'reports a missing key as absent' {
        Test-OfflineRegistryKey -MountName $script:Mount -Key 'No\Such\Key' | Should -BeFalse
    }

    It 'removes a value' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Gone' -Kind 'dword' -Data 1
        Remove-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Gone'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'Gone' | Should -BeNullOrEmpty
    }

    It 'removes a key and its children' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Doomed\Child' -Name 'V' -Kind 'dword' -Data 1
        Remove-OfflineRegistryKey -MountName $script:Mount -Key 'Doomed'

        Test-OfflineRegistryKey -MountName $script:Mount -Key 'Doomed' | Should -BeFalse
    }

    It 'does not throw when removing something that is already absent' {
        { Remove-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Test' -Name 'NeverExisted' } | Should -Not -Throw
        { Remove-OfflineRegistryKey -MountName $script:Mount -Key 'Never\Existed' } | Should -Not -Throw
    }
}

Describe 'Persistence across a mount cycle' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    It 'writes survive unload and reload, which is the whole point of the module' {
        # If handles are left open, the unload silently fails to commit and the tweak is
        # simply absent from the built image with no error anywhere.
        $hive = New-TestHive -Directory $TestDrive
        $first = New-MountName
        $second = New-MountName

        Mount-OfflineHive -HivePath $hive -MountName $first | Out-Null
        Set-OfflineRegistryValue -MountName $first -Key 'Policies\Persist' -Name 'Kept' -Kind 'dword' -Data 42
        Dismount-OfflineHive -MountName $first

        Mount-OfflineHive -HivePath $hive -MountName $second | Out-Null
        try {
            Get-OfflineRegistryValue -MountName $second -Key 'Policies\Persist' -Name 'Kept' | Should -Be 42
        }
        finally {
            Dismount-OfflineHive -MountName $second -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Invoke-WithOfflineHive' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    It 'unloads the hive even when the body throws' {
        # A leaked mount wedges the whole machine's DISM state, not just this build.
        $hive = New-TestHive -Directory $TestDrive
        $name = New-MountName

        { Invoke-WithOfflineHive -HivePath $hive -MountName $name -Body { throw 'deliberate' } } |
            Should -Throw -ExpectedMessage '*deliberate*'

        Test-HiveLoaded -MountName $name | Should -BeFalse
    }

    It 'unloads the hive on the happy path too' {
        $hive = New-TestHive -Directory $TestDrive
        $name = New-MountName

        Invoke-WithOfflineHive -HivePath $hive -MountName $name -Body { } | Out-Null

        Test-HiveLoaded -MountName $name | Should -BeFalse
    }

    It 'passes the mount name to the body and returns its result' {
        $hive = New-TestHive -Directory $TestDrive
        $name = New-MountName

        $result = Invoke-WithOfflineHive -HivePath $hive -MountName $name -Body {
            param($Mount)
            Set-OfflineRegistryValue -MountName $Mount -Key 'Policies\Body' -Name 'V' -Kind 'dword' -Data 5
            return 'body-ran'
        }

        $result | Should -Be 'body-ran'
        Test-HiveLoaded -MountName $name | Should -BeFalse
    }
}
