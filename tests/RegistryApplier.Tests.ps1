#Requires -Modules Pester

<#
    Exercises the appliers against a real loaded hive. Needs elevation, and skips rather
    than fails without it.
#>

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Report.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\OfflineHive.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Catalog.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\RegistryApplier.psm1') -Force

    function New-TestHive {
        param([string] $Directory)
        if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
        $path = Join-Path $Directory ("hive-{0}.dat" -f [guid]::NewGuid().ToString('n'))
        & reg.exe save 'HKCU\Environment' $path /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not create a test hive (reg save exit $LASTEXITCODE)." }
        return $path
    }

    function New-MountName {
        return 'MAGICX_APP_' + [guid]::NewGuid().ToString('n').Substring(0, 8)
    }

    function New-RegEntry {
        param(
            [string] $Id = 'reg-test',
            [string] $Hive = 'SOFTWARE',
            [string] $Key = 'Policies\Magicx',
            [string] $Name = 'Sample',
            [string] $Kind = 'dword',
            $Data = 1,
            [string] $Action
        )
        $e = @{
            id      = $Id
            type    = 'registry'
            phase   = 'offline'
            tier    = 'safe'
            reason  = "Applier test entry $Id."
            applies = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            hive    = $Hive
            key     = $Key
        }
        if ($Action -eq 'delete') {
            $e['action'] = 'delete'
            if ($Name) { $e['value'] = $Name }
        }
        else {
            $e['value'] = $Name
            $e['kind'] = $Kind
            $e['data'] = $Data
        }
        return $e
    }

    function New-SvcEntry {
        param([string] $Id = 'svc-test', [string] $Name = 'Fax', [int] $Start = 4)
        return @{
            id      = $Id
            type    = 'service'
            phase   = 'offline'
            tier    = 'moderate'
            reason  = "Applier test service entry $Id."
            applies = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            name    = $Name
            start   = $Start
        }
    }
}

Describe 'Invoke-RegistryEntries' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    BeforeEach {
        $script:Hive = New-TestHive -Directory $TestDrive
        $script:Mount = New-MountName
        Mount-OfflineHive -HivePath $script:Hive -MountName $script:Mount | Out-Null
        $script:Mounts = @{ SOFTWARE = $script:Mount }
        $script:Report = New-BuildReport -SourceIso 'test.iso'
    }

    AfterEach {
        Dismount-OfflineHive -MountName $script:Mount -ErrorAction SilentlyContinue
    }

    It 'writes a dword and reports it applied' {
        $entries = @((New-RegEntry -Id 'reg-dword' -Name 'Flag' -Kind 'dword' -Data 3))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Magicx' -Name 'Flag' | Should -Be 3
        $script:Report.Entries[0].Status | Should -Be 'applied'
        $script:Report.Entries[0].Id | Should -Be 'reg-dword'
    }

    It 'writes a string value' {
        $entries = @((New-RegEntry -Id 'reg-string' -Name 'Text' -Kind 'string' -Data 'value'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Magicx' -Name 'Text' | Should -Be 'value'
    }

    It 'records the edition on each outcome' {
        $entries = @((New-RegEntry -Id 'reg-ed'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        $script:Report.Entries[0].Edition | Should -Be 'Windows 11 Pro'
    }

    It 'deletes an existing value and reports it applied' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Magicx' -Name 'Doomed' -Kind 'dword' -Data 1
        $entries = @((New-RegEntry -Id 'reg-del' -Name 'Doomed' -Action 'delete'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'Policies\Magicx' -Name 'Doomed' | Should -BeNullOrEmpty
        $script:Report.Entries[0].Status | Should -Be 'applied'
    }

    It 'reports a delete of something already absent as not applicable, not as a failure' {
        # This is the version-agnostic contract: a key this Windows release never had is
        # not an error, it is simply nothing to do.
        $entries = @((New-RegEntry -Id 'reg-del-absent' -Key 'Policies\NeverExisted' -Name 'Nope' -Action 'delete'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        $script:Report.Entries[0].Status | Should -Be 'skipped-not-applicable'
    }

    It 'deletes a whole key when the entry names no value' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'Doomed\Child' -Name 'V' -Kind 'dword' -Data 1
        $entries = @((New-RegEntry -Id 'reg-del-key' -Key 'Doomed' -Name '' -Action 'delete'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        Test-OfflineRegistryKey -MountName $script:Mount -Key 'Doomed' | Should -BeFalse
        $script:Report.Entries[0].Status | Should -Be 'applied'
    }

    It 'skips an entry whose hive was not mounted for this pass' {
        # DEFAULTUSER is only mounted when the default profile hive is being serviced.
        $entries = @((New-RegEntry -Id 'reg-other-hive' -Hive 'DEFAULTUSER'))

        { Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro' } |
            Should -Not -Throw

        $script:Report.Entries[0].Status | Should -Be 'skipped-not-applicable'
    }

    It 'records one outcome per entry, in order' {
        $entries = @(
            (New-RegEntry -Id 'reg-a' -Name 'A')
            (New-RegEntry -Id 'reg-b' -Name 'B')
            (New-RegEntry -Id 'reg-c' -Name 'C')
        )

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        $script:Report.Entries.Count | Should -Be 3
        ($script:Report.Entries.ToArray().Id) -join ',' | Should -Be 'reg-a,reg-b,reg-c'
    }

    It 'keeps going after an entry fails, and marks only that one failed' {
        # A registry key name component cannot exceed 255 characters, so this is a real
        # boundary failure rather than a mocked one.
        $entries = @(
            (New-RegEntry -Id 'reg-ok-before' -Name 'Before')
            (New-RegEntry -Id 'reg-bad' -Key ('X' * 300) -Name 'Boom')
            (New-RegEntry -Id 'reg-ok-after' -Name 'After')
        )

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        $summary = Get-ReportSummary -Report $script:Report
        $summary.applied | Should -Be 2
        $summary.failed | Should -Be 1
        ($script:Report.Entries.ToArray() | Where-Object Status -eq 'failed').Id | Should -Be 'reg-bad'
    }

    It 'puts the underlying error in the detail of a failed entry' {
        $entries = @((New-RegEntry -Id 'reg-bad' -Key ('X' * 300) -Name 'Boom'))

        Invoke-RegistryEntries -Entries $entries -HiveMounts $script:Mounts -Report $script:Report -Edition 'Windows 11 Pro'

        $script:Report.Entries[0].Detail | Should -Not -BeNullOrEmpty
    }
}

Describe 'Invoke-ServiceEntries' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    BeforeEach {
        $script:Hive = New-TestHive -Directory $TestDrive
        $script:Mount = New-MountName
        Mount-OfflineHive -HivePath $script:Hive -MountName $script:Mount | Out-Null
        $script:Report = New-BuildReport -SourceIso 'test.iso'
    }

    AfterEach {
        Dismount-OfflineHive -MountName $script:Mount -ErrorAction SilentlyContinue
    }

    It 'sets the Start value for a service that exists in the image' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet001\Services\Fax' -Name 'Start' -Kind 'dword' -Data 3
        $entries = @((New-SvcEntry -Id 'svc-fax' -Name 'Fax' -Start 4))

        Invoke-ServiceEntries -Entries $entries -SystemMountName $script:Mount -Report $script:Report -Edition 'Windows 11 Pro'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet001\Services\Fax' -Name 'Start' | Should -Be 4
        $script:Report.Entries[0].Status | Should -Be 'applied'
    }

    It 'reports a service absent from the image as not applicable and writes nothing' {
        $entries = @((New-SvcEntry -Id 'svc-ghost' -Name 'NoSuchServiceHere' -Start 4))

        Invoke-ServiceEntries -Entries $entries -SystemMountName $script:Mount -Report $script:Report -Edition 'Windows 11 Pro'

        $script:Report.Entries[0].Status | Should -Be 'skipped-not-applicable'
        Test-OfflineRegistryKey -MountName $script:Mount -Key 'ControlSet001\Services\NoSuchServiceHere' | Should -BeFalse
    }

    It 'refuses a protected service even if one reaches the applier' {
        # Import-Catalog rejects these, so reaching here means the guard was bypassed.
        # Refusing again costs nothing and the alternative is an unbootable image.
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet001\Services\TrustedInstaller' -Name 'Start' -Kind 'dword' -Data 3
        $entries = @((New-SvcEntry -Id 'svc-protected' -Name 'TrustedInstaller' -Start 4))

        { Invoke-ServiceEntries -Entries $entries -SystemMountName $script:Mount -Report $script:Report -Edition 'Windows 11 Pro' } |
            Should -Throw -ExpectedMessage '*TrustedInstaller*'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet001\Services\TrustedInstaller' -Name 'Start' | Should -Be 3
    }

    It 'leaves other control sets alone' {
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet001\Services\Fax' -Name 'Start' -Kind 'dword' -Data 3
        Set-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet002\Services\Fax' -Name 'Start' -Kind 'dword' -Data 3
        $entries = @((New-SvcEntry -Id 'svc-fax' -Name 'Fax' -Start 4))

        Invoke-ServiceEntries -Entries $entries -SystemMountName $script:Mount -Report $script:Report -Edition 'Windows 11 Pro'

        Get-OfflineRegistryValue -MountName $script:Mount -Key 'ControlSet002\Services\Fax' -Name 'Start' | Should -Be 3
    }
}
