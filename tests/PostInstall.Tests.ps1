#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\PostInstall.psm1') -Force

    function New-PostEntry {
        param([string] $Id = 'reg-post', [string] $Phase = 'postinstall')
        return @{
            id      = $Id
            type    = 'registry'
            phase   = $Phase
            tier    = 'safe'
            reason  = "Post-install test entry $Id."
            applies = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            hive    = 'SOFTWARE'
            key     = 'Policies\Magicx'
            value   = 'Sample'
            kind    = 'dword'
            data    = 1
        }
    }
}

Describe 'New-PostInstallCmd' {

    It 'invokes the PowerShell runner by name' {
        $cmd = New-PostInstallCmd -LogPath 'C:\Windows\Temp\magicx.log'

        $cmd | Should -Match 'magicx-postinstall\.ps1'
        $cmd | Should -Match 'powershell'
    }

    It 'bypasses execution policy, since the installed image has the default policy' {
        New-PostInstallCmd -LogPath 'C:\Windows\Temp\magicx.log' | Should -Match 'ExecutionPolicy Bypass'
    }

    It 'writes to the configured log path' {
        New-PostInstallCmd -LogPath 'C:\Windows\Temp\custom.log' | Should -Match 'custom\.log'
    }

    It 'never reboots' {
        # Setup does not allow a restart from within its post-install script, and will not
        # resume the script afterwards if one happens.
        $cmd = New-PostInstallCmd -LogPath 'C:\Windows\Temp\magicx.log'

        $cmd | Should -Not -Match 'shutdown'
        $cmd | Should -Not -Match 'Restart-Computer'
    }

    It 'quotes paths so a directory with a space still works' {
        $cmd = New-PostInstallCmd -LogPath 'C:\Program Files\Magicx\log.txt'

        $cmd | Should -Match '"C:\\Program Files\\Magicx\\log\.txt"'
    }
}

Describe 'New-PostInstallRunner' {

    It 'reads its work from the data file rather than hardcoding entries' {
        # The runner is fixed content; everything variable travels in the JSON beside it.
        # That keeps one code path for every build.
        $ps1 = New-PostInstallRunner

        $ps1 | Should -Match 'magicx-postinstall\.json'
    }

    It 'handles registry and service entry types' {
        $ps1 = New-PostInstallRunner

        $ps1 | Should -Match "'registry'"
        $ps1 | Should -Match "'service'"
    }

    It 'is valid PowerShell' {
        $ps1 = New-PostInstallRunner
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($ps1, [ref]$null, [ref]$errors)

        @($errors).Count | Should -Be 0
    }

    It 'never throws out of the whole run because one entry failed' {
        $ps1 = New-PostInstallRunner

        $ps1 | Should -Match 'try'
        $ps1 | Should -Match 'catch'
    }
}

Describe 'New-PostInstallData' {

    It 'writes only the entries it was given' {
        $path = Join-Path $TestDrive 'data.json'
        New-PostInstallData -Entries @((New-PostEntry -Id 'reg-one'), (New-PostEntry -Id 'reg-two')) -Path $path

        $back = Read-JsonFile -Path $path
        @($back['entries']).Count | Should -Be 2
        ($back['entries'] | ForEach-Object { $_['id'] }) -join ',' | Should -Be 'reg-one,reg-two'
    }

    It 'produces a valid empty document when there is nothing to do' {
        $path = Join-Path $TestDrive 'empty.json'
        New-PostInstallData -Entries @() -Path $path

        $back = Read-JsonFile -Path $path
        @($back['entries']).Count | Should -Be 0
    }

    It 'creates the directory when it does not exist' {
        $path = Join-Path $TestDrive 'nested\deep\data.json'

        { New-PostInstallData -Entries @((New-PostEntry)) -Path $path } | Should -Not -Throw
        Test-Path $path | Should -BeTrue
    }

    It 'carries the fields the runner needs to apply an entry' {
        $path = Join-Path $TestDrive 'fields.json'
        New-PostInstallData -Entries @((New-PostEntry -Id 'reg-fields')) -Path $path

        $entry = (Read-JsonFile -Path $path)['entries'][0]
        $entry['hive'] | Should -Be 'SOFTWARE'
        $entry['key'] | Should -Be 'Policies\Magicx'
        $entry['kind'] | Should -Be 'dword'
        $entry['data'] | Should -Be 1
    }
}

Describe 'Get-PostInstallCommandLine' {

    It 'produces a command line Setup can run from FirstLogonCommands' {
        $line = Get-PostInstallCommandLine

        $line | Should -Match 'magicx-postinstall\.cmd'
        $line | Should -Match '^cmd'
    }

    It 'points at the Setup scripts directory inside the installed image' {
        Get-PostInstallCommandLine | Should -Match 'Setup\\Scripts'
    }

    It 'does not hardcode a drive letter, since Setup installs where the user chose' {
        Get-PostInstallCommandLine | Should -Not -Match '[A-Za-z]:\\'
    }
}
