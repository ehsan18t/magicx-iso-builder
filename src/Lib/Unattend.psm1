<#
.SYNOPSIS
    Generates Autounattend.xml for the ISO root.

.DESCRIPTION
    Two things about this file are deliberate and should not be "improved" without reading
    why they are here.

    It never emits DiskConfiguration. An Autounattend.xml at the root of an ISO is
    auto-detected by Setup, so a DiskConfiguration section would repartition whatever disk
    the machine booted with, silently, before anyone saw a prompt. Omitting it leaves the
    disk picker in place and costs one click per install.

    It carries the post-install hook in FirstLogonCommands rather than relying on
    SetupComplete.cmd. SetupComplete.cmd is disabled when an OEM product key is used, except
    on Enterprise editions, so it cannot be the only channel for anything that matters.

    Content Delivery Manager suppression is NOT here, despite being an OOBE-era concern:
    there is no unattend setting for it. It is registry, so it lives in the catalog, where
    it can be applied offline into the SOFTWARE and default-user hives and therefore reaches
    every profile rather than just the first.
#>

Set-StrictMode -Version Latest

$script:UnattendNamespace = 'urn:schemas-microsoft-com:unattend'
$script:WcmNamespace = 'http://schemas.microsoft.com/WMIConfig/2002/State'
$script:PublicKeyToken = '31bf3856ad364e35'

function ConvertTo-XmlText {
    <#
    .SYNOPSIS
        Escapes a value for use as XML element text or an attribute value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [AllowEmptyString()] [string] $Text)

    if ($null -eq $Text) { return '' }
    return $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;').Replace("'", '&apos;')
}

function Get-UnattendOption {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Unattend,
        [Parameter(Mandatory)] [string] $Key,
        [AllowNull()] $Default = $null
    )

    if ($Unattend -is [System.Collections.IDictionary] -and $Unattend.Contains($Key) -and $null -ne $Unattend[$Key]) {
        return $Unattend[$Key]
    }
    return $Default
}

function New-UnattendComponentOpen {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Name)

    return ('    <component name="{0}" processorArchitecture="amd64" publicKeyToken="{1}" language="neutral" versionScope="nonSxS">' -f $Name, $script:PublicKeyToken)
}

function New-UnattendXml {
    <#
    .SYNOPSIS
        Builds the Autounattend.xml document as a string.

    .PARAMETER Unattend
        The config's unattend section.

    .PARAMETER PostInstallCommand
        The command line to run at first logon. Omit it and no FirstLogonCommands block is
        written at all, rather than an empty one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] $Unattend,
        [string] $PostInstallCommand
    )

    $account = Get-UnattendOption -Unattend $Unattend -Key 'localAccount'
    if ($null -eq $account) {
        throw ('unattend.localAccount is not configured. Without it the generated OOBE still ' +
            'demands a Microsoft account, which defeats the purpose of shipping an unattend file. ' +
            'Set unattend.localAccount, or set unattend.enabled to false.')
    }

    $locale = [string](Get-UnattendOption -Unattend $Unattend -Key 'locale' -Default 'en-US')
    $inputLocale = [string](Get-UnattendOption -Unattend $Unattend -Key 'inputLocale' -Default $locale)
    $timeZone = [string](Get-UnattendOption -Unattend $Unattend -Key 'timeZone' -Default 'UTC')
    $skipPrivacy = [bool](Get-UnattendOption -Unattend $Unattend -Key 'skipPrivacyPages' -Default $false)
    $hideOemKey = [bool](Get-UnattendOption -Unattend $Unattend -Key 'hideOemProductKeyPage' -Default $false)
    $bypassChecks = [bool](Get-UnattendOption -Unattend $Unattend -Key 'bypassHardwareChecks' -Default $false)

    $accountName = [string](Get-UnattendOption -Unattend $account -Key 'name' -Default 'Admin')
    $accountDisplay = [string](Get-UnattendOption -Unattend $account -Key 'displayName' -Default $accountName)
    $accountGroup = [string](Get-UnattendOption -Unattend $account -Key 'group' -Default 'Administrators')
    $accountPassword = Get-UnattendOption -Unattend $account -Key 'password'

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine(('<unattend xmlns="{0}" xmlns:wcm="{1}">' -f $script:UnattendNamespace, $script:WcmNamespace))

    # --- windowsPE: hardware check bypass, only when asked for ----------------
    if ($bypassChecks) {
        [void]$sb.AppendLine('  <settings pass="windowsPE">')
        [void]$sb.AppendLine((New-UnattendComponentOpen -Name 'Microsoft-Windows-Setup'))
        [void]$sb.AppendLine('      <RunSynchronous>')

        $bypassValues = @('BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck', 'BypassStorageCheck', 'BypassCPUCheck')
        $order = 1
        foreach ($value in $bypassValues) {
            $command = "cmd /c reg add HKLM\SYSTEM\Setup\LabConfig /v $value /t REG_DWORD /d 1 /f"
            [void]$sb.AppendLine('        <RunSynchronousCommand wcm:action="add">')
            [void]$sb.AppendLine(("          <Order>{0}</Order>" -f $order))
            [void]$sb.AppendLine(("          <Path>{0}</Path>" -f (ConvertTo-XmlText -Text $command)))
            [void]$sb.AppendLine(("          <Description>Set {0}</Description>" -f (ConvertTo-XmlText -Text $value)))
            [void]$sb.AppendLine('        </RunSynchronousCommand>')
            $order++
        }

        [void]$sb.AppendLine('      </RunSynchronous>')
        [void]$sb.AppendLine('    </component>')
        [void]$sb.AppendLine('  </settings>')
    }

    # --- oobeSystem ----------------------------------------------------------
    [void]$sb.AppendLine('  <settings pass="oobeSystem">')

    [void]$sb.AppendLine((New-UnattendComponentOpen -Name 'Microsoft-Windows-International-Core'))
    [void]$sb.AppendLine(("      <InputLocale>{0}</InputLocale>" -f (ConvertTo-XmlText -Text $inputLocale)))
    [void]$sb.AppendLine(("      <SystemLocale>{0}</SystemLocale>" -f (ConvertTo-XmlText -Text $locale)))
    [void]$sb.AppendLine(("      <UILanguage>{0}</UILanguage>" -f (ConvertTo-XmlText -Text $locale)))
    [void]$sb.AppendLine(("      <UserLocale>{0}</UserLocale>" -f (ConvertTo-XmlText -Text $locale)))
    [void]$sb.AppendLine('    </component>')

    [void]$sb.AppendLine((New-UnattendComponentOpen -Name 'Microsoft-Windows-Shell-Setup'))
    [void]$sb.AppendLine(("      <TimeZone>{0}</TimeZone>" -f (ConvertTo-XmlText -Text $timeZone)))

    [void]$sb.AppendLine('      <OOBE>')
    [void]$sb.AppendLine('        <HideEULAPage>true</HideEULAPage>')
    [void]$sb.AppendLine('        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>')
    # Without this the local account defined below is unreachable: OOBE insists on a
    # Microsoft account and there is no longer a BypassNRO escape hatch.
    [void]$sb.AppendLine('        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>')
    if ($skipPrivacy) {
        # 3 means "skip the privacy settings pages and take the defaults".
        [void]$sb.AppendLine('        <ProtectYourPC>3</ProtectYourPC>')
    }
    if ($hideOemKey) {
        [void]$sb.AppendLine('        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>')
    }
    [void]$sb.AppendLine('      </OOBE>')

    [void]$sb.AppendLine('      <UserAccounts>')
    [void]$sb.AppendLine('        <LocalAccounts>')
    [void]$sb.AppendLine('          <LocalAccount wcm:action="add">')
    [void]$sb.AppendLine(("            <Name>{0}</Name>" -f (ConvertTo-XmlText -Text $accountName)))
    [void]$sb.AppendLine(("            <DisplayName>{0}</DisplayName>" -f (ConvertTo-XmlText -Text $accountDisplay)))
    [void]$sb.AppendLine(("            <Group>{0}</Group>" -f (ConvertTo-XmlText -Text $accountGroup)))
    if ($null -ne $accountPassword -and [string]$accountPassword -ne '') {
        # Clear text, on the ISO, readable by anyone holding the media. The config schema
        # says so where the option is declared; this is not the place to pretend otherwise.
        [void]$sb.AppendLine('            <Password>')
        [void]$sb.AppendLine(("              <Value>{0}</Value>" -f (ConvertTo-XmlText -Text ([string]$accountPassword))))
        [void]$sb.AppendLine('              <PlainText>true</PlainText>')
        [void]$sb.AppendLine('            </Password>')
    }
    [void]$sb.AppendLine('          </LocalAccount>')
    [void]$sb.AppendLine('        </LocalAccounts>')
    [void]$sb.AppendLine('      </UserAccounts>')

    if ($PSBoundParameters.ContainsKey('PostInstallCommand') -and -not [string]::IsNullOrWhiteSpace($PostInstallCommand)) {
        [void]$sb.AppendLine('      <FirstLogonCommands>')
        [void]$sb.AppendLine('        <SynchronousCommand wcm:action="add">')
        [void]$sb.AppendLine('          <Order>1</Order>')
        [void]$sb.AppendLine(("          <CommandLine>{0}</CommandLine>" -f (ConvertTo-XmlText -Text $PostInstallCommand)))
        [void]$sb.AppendLine('          <Description>magicx post-install</Description>')
        [void]$sb.AppendLine('          <RequiresUserInput>false</RequiresUserInput>')
        [void]$sb.AppendLine('        </SynchronousCommand>')
        [void]$sb.AppendLine('      </FirstLogonCommands>')
    }

    [void]$sb.AppendLine('    </component>')
    [void]$sb.AppendLine('  </settings>')
    [void]$sb.AppendLine('</unattend>')

    $xml = $sb.ToString()

    # Parse what we just produced rather than trusting the string building. A malformed
    # Autounattend.xml is ignored by Setup without an error, which looks exactly like the
    # tweaks silently not applying.
    $document = New-Object System.Xml.XmlDocument
    try {
        $document.LoadXml($xml)
    }
    catch {
        throw "Generated Autounattend.xml is not well-formed: $($_.Exception.Message)"
    }

    if ($document.GetElementsByTagName('DiskConfiguration').Count -gt 0) {
        throw 'Generated Autounattend.xml contains a DiskConfiguration element, which must never happen.'
    }

    return $xml
}

function Save-UnattendXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Xml
    )

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    # UTF-8 without a BOM: Windows Setup's parser is unhappy with a BOM here.
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Xml, $encoding)
}

Export-ModuleMember -Function @(
    'New-UnattendXml',
    'Save-UnattendXml',
    'ConvertTo-XmlText'
)
