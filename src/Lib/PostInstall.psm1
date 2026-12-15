<#
.SYNOPSIS
    Builds the post-install payload injected into the image before unmount.

.DESCRIPTION
    Three files land in %SystemRoot%\Setup\Scripts inside the image:

        magicx-postinstall.cmd   the entry point, invoked from FirstLogonCommands
        magicx-postinstall.ps1   a fixed runner, identical in every build
        magicx-postinstall.json  the entries for this build

    The runner is fixed content and everything variable travels in the JSON beside it. One
    code path for every build means a bug found once is fixed everywhere, and the payload
    can be inspected on a built ISO without reading generated code.

    Nothing load-bearing rides on this. SetupComplete.cmd is disabled under an OEM product
    key on non-Enterprise editions, and FirstLogonCommands only runs when the unattend file
    was used, so anything that must happen is applied offline instead. This channel carries
    only what cannot be done offline, and it never restarts: Setup does not resume its
    post-install script after a reboot.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -DisableNameChecking

$script:CmdFileName = 'magicx-postinstall.cmd'
$script:RunnerFileName = 'magicx-postinstall.ps1'
$script:DataFileName = 'magicx-postinstall.json'

function Get-PostInstallFileName {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    return @{
        Cmd    = $script:CmdFileName
        Runner = $script:RunnerFileName
        Data   = $script:DataFileName
    }
}

function Get-PostInstallCommandLine {
    <#
    .SYNOPSIS
        The command line for the unattend FirstLogonCommands entry.

    .DESCRIPTION
        %SystemRoot% rather than a literal C:\Windows: Setup installs to whichever disk the
        person at the machine picked.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    return ('cmd /c "%SystemRoot%\Setup\Scripts\{0}"' -f $script:CmdFileName)
}

function New-PostInstallCmd {
    <#
    .SYNOPSIS
        The .cmd entry point, which just launches the PowerShell runner.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $LogPath)

    $lines = @(
        '@echo off'
        'REM magicx-iso-builder post-install entry point.'
        'REM Invoked from unattend FirstLogonCommands, and from SetupComplete.cmd when the'
        'REM image was installed without the unattend file.'
        'REM Do not restart from here: Windows Setup does not resume this script afterwards.'
        ('powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0{0}" -LogPath "{1}"' -f $script:RunnerFileName, $LogPath)
        'REM Setup ignores the exit code; 0 keeps the log honest.'
        'exit /b 0'
    )

    return ($lines -join "`r`n") + "`r`n"
}

function New-PostInstallRunner {
    <#
    .SYNOPSIS
        The fixed PowerShell runner. Identical in every build.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Single-quoted here-string: nothing in here is interpolated at build time. Everything
    # variable arrives in magicx-postinstall.json beside it.
    return @'
[CmdletBinding()]
param([string] $LogPath = "$env:SystemRoot\Temp\magicx-postinstall.log")

$ErrorActionPreference = 'Stop'

function Write-MagicxLog {
    param([string] $Message)
    $line = '{0}  {1}' -f (Get-Date).ToString('s'), $Message
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
    catch {
        # Logging must never be the reason the run fails.
    }
    Write-Output $line
}

function Get-MagicxHiveRoot {
    param([string] $Hive)
    $root = $null
    switch ($Hive) {
        'SOFTWARE' { $root = 'HKLM:\SOFTWARE' }
        'SYSTEM' { $root = 'HKLM:\SYSTEM' }
        'DEFAULT' { $root = 'HKCU:\' }
        'DEFAULTUSER' { $root = 'HKCU:\' }
    }
    return $root
}

function Get-MagicxPropertyType {
    param([string] $Kind)
    $type = $null
    switch ($Kind) {
        'dword' { $type = 'DWord' }
        'qword' { $type = 'QWord' }
        'string' { $type = 'String' }
        'expandstring' { $type = 'ExpandString' }
        'multistring' { $type = 'MultiString' }
        'binary' { $type = 'Binary' }
    }
    return $type
}

$dataPath = Join-Path $PSScriptRoot 'magicx-postinstall.json'
if (-not (Test-Path -LiteralPath $dataPath)) {
    Write-MagicxLog "No entry file at $dataPath. Nothing to do."
    exit 0
}

$doc = Get-Content -LiteralPath $dataPath -Raw | ConvertFrom-Json
$entries = @($doc.entries)
Write-MagicxLog "Starting post-install with $($entries.Count) entry(ies)."

$applied = 0
$skipped = 0
$failed = 0

foreach ($entry in $entries) {
    try {
        switch ($entry.type) {
            'registry' {
                $root = Get-MagicxHiveRoot -Hive $entry.hive
                if (-not $root) {
                    $skipped++
                    Write-MagicxLog "SKIP $($entry.id): unknown hive $($entry.hive)."
                    continue
                }

                $keyPath = Join-Path $root $entry.key
                $action = 'set'
                if ($entry.PSObject.Properties['action'] -and $entry.action) { $action = $entry.action }

                if ($action -eq 'delete') {
                    if (-not (Test-Path -LiteralPath $keyPath)) {
                        $skipped++
                        Write-MagicxLog "SKIP $($entry.id): $keyPath is not present."
                        continue
                    }
                    if ($entry.PSObject.Properties['value'] -and $entry.value) {
                        Remove-ItemProperty -LiteralPath $keyPath -Name $entry.value -Force -ErrorAction SilentlyContinue
                    }
                    else {
                        Remove-Item -LiteralPath $keyPath -Recurse -Force
                    }
                }
                else {
                    if (-not (Test-Path -LiteralPath $keyPath)) {
                        New-Item -Path $keyPath -Force | Out-Null
                    }
                    $propertyType = Get-MagicxPropertyType -Kind $entry.kind
                    New-ItemProperty -LiteralPath $keyPath -Name $entry.value -PropertyType $propertyType -Value $entry.data -Force | Out-Null
                }

                $applied++
                Write-MagicxLog "OK   $($entry.id): $action $keyPath"
            }

            'service' {
                $servicePath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($entry.name)"
                if (-not (Test-Path -LiteralPath $servicePath)) {
                    $skipped++
                    Write-MagicxLog "SKIP $($entry.id): service $($entry.name) is not present."
                    continue
                }
                Set-ItemProperty -LiteralPath $servicePath -Name 'Start' -Value ([int]$entry.start) -Type DWord -Force
                $applied++
                Write-MagicxLog "OK   $($entry.id): $($entry.name) Start=$($entry.start)"
            }

            default {
                $skipped++
                Write-MagicxLog "SKIP $($entry.id): unsupported entry type $($entry.type)."
            }
        }
    }
    catch {
        # One bad entry never aborts the rest. The log is the record.
        $failed++
        Write-MagicxLog "FAIL $($entry.id): $($_.Exception.Message)"
    }
}

Write-MagicxLog "Finished. applied=$applied skipped=$skipped failed=$failed"
exit 0
'@
}

function New-PostInstallData {
    <#
    .SYNOPSIS
        Writes the entries the runner will apply on the installed system.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [string] $Path
    )

    $document = [ordered]@{
        generatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        entries      = @($Entries)
    }

    Write-JsonFile -Path $Path -InputObject $document -Depth 20
}

function Save-PostInstallPayload {
    <#
    .SYNOPSIS
        Writes all three payload files into a directory inside the mounted image.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [string] $LogPath
    )

    if (-not (Test-Path -LiteralPath $Directory)) {
        New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    }

    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $Directory $script:CmdFileName), (New-PostInstallCmd -LogPath $LogPath), $encoding)
    [System.IO.File]::WriteAllText((Join-Path $Directory $script:RunnerFileName), (New-PostInstallRunner), $encoding)
    New-PostInstallData -Entries $Entries -Path (Join-Path $Directory $script:DataFileName)
}

Export-ModuleMember -Function @(
    'Get-PostInstallCommandLine',
    'Get-PostInstallFileName',
    'New-PostInstallCmd',
    'New-PostInstallRunner',
    'New-PostInstallData',
    'Save-PostInstallPayload'
)
