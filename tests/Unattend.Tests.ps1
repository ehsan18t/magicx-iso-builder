#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Unattend.psm1') -Force

    function New-UnattendConfig {
        param(
            [hashtable] $Override = @{}
        )
        $u = @{
            enabled               = $true
            locale                = 'en-GB'
            inputLocale           = 'en-GB'
            timeZone              = 'GMT Standard Time'
            localAccount          = @{
                name        = 'Admin'
                displayName = 'Admin'
                group       = 'Administrators'
                password    = $null
            }
            skipPrivacyPages      = $true
            skipOneDriveSetup     = $true
            bypassHardwareChecks  = $false
            hideOemProductKeyPage = $true
        }
        foreach ($k in $Override.Keys) { $u[$k] = $Override[$k] }
        return $u
    }

    function Get-Doc {
        param([string] $Xml)
        $d = New-Object System.Xml.XmlDocument
        $d.LoadXml($Xml)
        return $d
    }

    function Get-Text {
        param($Node, [string] $Name)
        $found = $Node.GetElementsByTagName($Name)
        if ($found.Count -eq 0) { return $null }
        return $found[0].InnerText
    }
}

Describe 'New-UnattendXml document shape' {

    It 'produces well-formed XML with the unattend root and namespace' {
        $xml = New-UnattendXml -Unattend (New-UnattendConfig)

        { Get-Doc -Xml $xml } | Should -Not -Throw
        $d = Get-Doc -Xml $xml
        $d.DocumentElement.LocalName | Should -Be 'unattend'
        $d.DocumentElement.NamespaceURI | Should -Be 'urn:schemas-microsoft-com:unattend'
    }

    It 'never emits a DiskConfiguration element' {
        # An Autounattend.xml at the ISO root is auto-detected. A DiskConfiguration in it
        # would repartition the target with no prompt and no confirmation.
        $xml = New-UnattendXml -Unattend (New-UnattendConfig)

        (Get-Doc -Xml $xml).GetElementsByTagName('DiskConfiguration').Count | Should -Be 0
        $xml | Should -Not -Match 'DiskConfiguration'
    }

    It 'marks every component as amd64' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        $components = $d.GetElementsByTagName('component')

        $components.Count | Should -BeGreaterThan 0
        foreach ($c in $components) {
            $c.GetAttribute('processorArchitecture') | Should -Be 'amd64'
        }
    }
}

Describe 'Local account' {

    It 'creates the configured local account in the configured group' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        $accounts = $d.GetElementsByTagName('LocalAccount')

        $accounts.Count | Should -Be 1
        Get-Text -Node $accounts[0] -Name 'Name' | Should -Be 'Admin'
        Get-Text -Node $accounts[0] -Name 'Group' | Should -Be 'Administrators'
    }

    It 'omits the Password element when no password is configured' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        $accounts = $d.GetElementsByTagName('LocalAccount')

        $accounts[0].GetElementsByTagName('Password').Count | Should -Be 0
    }

    It 'writes the password when one is configured' {
        # Clear text on the ISO by design; the schema says so where the option is declared.
        $cfg = New-UnattendConfig -Override @{
            localAccount = @{ name = 'Admin'; displayName = 'Admin'; group = 'Administrators'; password = 'hunter2' }
        }
        $d = Get-Doc -Xml (New-UnattendXml -Unattend $cfg)
        $pw = $d.GetElementsByTagName('LocalAccount')[0].GetElementsByTagName('Password')

        $pw.Count | Should -Be 1
        Get-Text -Node $pw[0] -Name 'Value' | Should -Be 'hunter2'
    }

    It 'throws when no local account is configured, rather than shipping an OOBE that demands a Microsoft account' {
        $cfg = New-UnattendConfig -Override @{ localAccount = $null }

        { New-UnattendXml -Unattend $cfg } | Should -Throw -ExpectedMessage '*localAccount*'
    }
}

Describe 'OOBE pages' {

    It 'hides the online account screens so a local account is actually reachable' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        $oobe = $d.GetElementsByTagName('OOBE')

        $oobe.Count | Should -BeGreaterThan 0
        Get-Text -Node $oobe[0] -Name 'HideOnlineAccountScreens' | Should -Be 'true'
    }

    It 'sets ProtectYourPC when privacy pages are skipped' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        Get-Text -Node $d.DocumentElement -Name 'ProtectYourPC' | Should -Be '3'
    }

    It 'leaves the privacy pages alone when skipPrivacyPages is false' {
        $cfg = New-UnattendConfig -Override @{ skipPrivacyPages = $false }
        $d = Get-Doc -Xml (New-UnattendXml -Unattend $cfg)

        $d.GetElementsByTagName('ProtectYourPC').Count | Should -Be 0
    }

    It 'hides the OEM product key page when configured' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))
        Get-Text -Node $d.DocumentElement -Name 'HideOEMRegistrationScreen' | Should -Be 'true'
    }
}

Describe 'Locale and time zone' {

    It 'carries the configured locale, input locale and time zone' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))

        Get-Text -Node $d.DocumentElement -Name 'UILanguage' | Should -Be 'en-GB'
        Get-Text -Node $d.DocumentElement -Name 'InputLocale' | Should -Be 'en-GB'
        Get-Text -Node $d.DocumentElement -Name 'TimeZone' | Should -Be 'GMT Standard Time'
    }
}

Describe 'Post-install hook' {

    It 'adds a FirstLogonCommands entry for the post-install command' {
        # FirstLogonCommands rather than SetupComplete.cmd, because SetupComplete.cmd is
        # disabled under an OEM product key on non-Enterprise editions.
        $xml = New-UnattendXml -Unattend (New-UnattendConfig) -PostInstallCommand 'cmd /c C:\Windows\Setup\Scripts\magicx.cmd'
        $d = Get-Doc -Xml $xml

        $d.GetElementsByTagName('FirstLogonCommands').Count | Should -Be 1
        $xml | Should -Match 'magicx\.cmd'
    }

    It 'omits FirstLogonCommands when no post-install command is supplied' {
        $d = Get-Doc -Xml (New-UnattendXml -Unattend (New-UnattendConfig))

        $d.GetElementsByTagName('FirstLogonCommands').Count | Should -Be 0
    }

    It 'numbers synchronous commands from 1' {
        $xml = New-UnattendXml -Unattend (New-UnattendConfig) -PostInstallCommand 'cmd /c whatever.cmd'
        $d = Get-Doc -Xml $xml
        $sc = $d.GetElementsByTagName('SynchronousCommand')

        $sc.Count | Should -Be 1
        Get-Text -Node $sc[0] -Name 'Order' | Should -Be '1'
    }
}

Describe 'Hardware check bypass' {

    It 'emits no bypass keys by default' {
        $xml = New-UnattendXml -Unattend (New-UnattendConfig)

        $xml | Should -Not -Match 'BypassTPMCheck'
        $xml | Should -Not -Match 'LabConfig'
    }

    It 'emits the bypass keys in the windowsPE pass when enabled' {
        $cfg = New-UnattendConfig -Override @{ bypassHardwareChecks = $true }
        $xml = New-UnattendXml -Unattend $cfg
        $d = Get-Doc -Xml $xml

        $xml | Should -Match 'BypassTPMCheck'
        $xml | Should -Match 'BypassSecureBootCheck'
        $xml | Should -Match 'BypassRAMCheck'

        $pePass = @($d.GetElementsByTagName('settings') | Where-Object { $_.GetAttribute('pass') -eq 'windowsPE' })
        $pePass.Count | Should -Be 1
        $pePass[0].OuterXml | Should -Match 'BypassTPMCheck'
    }
}
