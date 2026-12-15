<#
.SYNOPSIS
    Loading, editing and reliably unloading an offline registry hive.

.DESCRIPTION
    This is the module with the nastiest failure mode in the project. If any handle into a
    loaded hive is still open when `reg unload` runs, the unload fails. The build then either
    dies at unmount with an unrelated-looking error, or worse, the change never reaches the
    image and nothing anywhere reports a problem: the ISO builds, installs, and simply does
    not have the tweak.

    So every key opened here is closed in a finally block, and the unload forces a collection
    and retries before giving up. Prefer Invoke-WithOfflineHive over calling Mount and
    Dismount yourself; it releases the hive even when the body throws.

    Microsoft documents no supported CLI for this. The offline registry library exists but is
    a Win32 API, not something callable from PowerShell, so this uses reg.exe for load and
    unload and the .NET registry classes for values, which is the standard approach and the
    reason the boot-critical service deny-list in Catalog.psm1 exists.
#>

Set-StrictMode -Version Latest

$script:ValueKindMap = @{
    'dword'        = [Microsoft.Win32.RegistryValueKind]::DWord
    'qword'        = [Microsoft.Win32.RegistryValueKind]::QWord
    'string'       = [Microsoft.Win32.RegistryValueKind]::String
    'expandstring' = [Microsoft.Win32.RegistryValueKind]::ExpandString
    'multistring'  = [Microsoft.Win32.RegistryValueKind]::MultiString
    'binary'       = [Microsoft.Win32.RegistryValueKind]::Binary
}

function Get-HiveFilePath {
    <#
    .SYNOPSIS
        Where each catalog hive lives inside a mounted image.

    .DESCRIPTION
        Lives here rather than with the stages because both the catalog stage and the
        verification stage need it, and the verification stage does not import the catalog
        stage module.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] [string] $MountPath)

    return @{
        SOFTWARE    = Join-Path $MountPath 'Windows\System32\config\SOFTWARE'
        SYSTEM      = Join-Path $MountPath 'Windows\System32\config\SYSTEM'
        DEFAULT     = Join-Path $MountPath 'Windows\System32\config\DEFAULT'
        # Every profile created after install inherits this one, including the first, which
        # is why an HKCU tweak can be applied entirely offline.
        DEFAULTUSER = Join-Path $MountPath 'Users\Default\NTUSER.DAT'
    }
}

function Test-OfflineHiveLoaded {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [string] $MountName)

    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($MountName, $false)
        return ($null -ne $key)
    }
    catch {
        return $false
    }
    finally {
        if ($key) { $key.Dispose() }
    }
}

function Mount-OfflineHive {
    <#
    .SYNOPSIS
        Loads a hive file under HKLM\<MountName>.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $HivePath,
        [Parameter(Mandatory)] [string] $MountName
    )

    if (-not (Test-Path -LiteralPath $HivePath -PathType Leaf)) {
        throw "Registry hive file not found: $HivePath"
    }

    if (Test-OfflineHiveLoaded -MountName $MountName) {
        throw "A hive is already loaded at HKLM\$MountName. Unload it before mounting another."
    }

    $output = & reg.exe load "HKLM\$MountName" $HivePath 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to load hive '$HivePath' at HKLM\$MountName (reg exit $LASTEXITCODE): $output"
    }

    return [pscustomobject]@{
        MountName    = $MountName
        HivePath     = $HivePath
        RegistryPath = "HKLM\$MountName"
    }
}

function Dismount-OfflineHive {
    <#
    .SYNOPSIS
        Unloads a hive, forcing handle release first and retrying before giving up.

    .DESCRIPTION
        The garbage collection is not superstition. .NET RegistryKey objects hold native
        handles that are only released on finalisation, so a key that went out of scope
        without being disposed keeps the hive locked until a collection runs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [int] $RetryCount = 5
    )

    if (-not (Test-OfflineHiveLoaded -MountName $MountName)) {
        throw "No hive is loaded at HKLM\$MountName, so there is nothing to unload."
    }

    $lastOutput = ''
    for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        [GC]::Collect()

        $lastOutput = & reg.exe unload "HKLM\$MountName" 2>&1
        if ($LASTEXITCODE -eq 0) { return }

        Start-Sleep -Milliseconds (200 * $attempt)
    }

    throw ("Failed to unload hive at HKLM\$MountName after $RetryCount attempts: $lastOutput. " +
        'Something still holds a handle into the hive. The image cannot be unmounted safely ' +
        'until it is released.')
}

function Get-OfflineSubKeyPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Key
    )

    $trimmed = $Key.Trim('\')
    if ([string]::IsNullOrEmpty($trimmed)) { return $MountName }
    return "$MountName\$trimmed"
}

function Test-OfflineRegistryKey {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [string] $Key
    )

    $path = Get-OfflineSubKeyPath -MountName $MountName -Key $Key
    $handle = $null
    try {
        $handle = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path, $false)
        return ($null -ne $handle)
    }
    finally {
        if ($handle) { $handle.Dispose() }
    }
}

function Get-OfflineRegistryValue {
    <#
    .SYNOPSIS
        Reads a value, returning null when the key or the value is absent.

    .DESCRIPTION
        Absent is not an error here: a catalog entry that targets something this Windows
        release does not have is reported as not-applicable, not as a failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Name
    )

    $path = Get-OfflineSubKeyPath -MountName $MountName -Key $Key
    $handle = $null
    try {
        $handle = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path, $false)
        if ($null -eq $handle) { return $null }

        # DoNotExpandEnvironmentNames keeps %SystemRoot% as written. Expanding it at build
        # time would bake the build machine's own paths into the image.
        return $handle.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    }
    finally {
        if ($handle) { $handle.Dispose() }
    }
}

function Set-OfflineRegistryValue {
    <#
    .SYNOPSIS
        Writes a value, creating any missing intermediate keys.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [ValidateSet('dword', 'qword', 'string', 'expandstring', 'multistring', 'binary')]
        [string] $Kind,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] $Data
    )

    $path = Get-OfflineSubKeyPath -MountName $MountName -Key $Key
    $valueKind = $script:ValueKindMap[$Kind]

    # Assign inside each branch rather than using the switch as an expression. A switch
    # expression emits through the pipeline, which unrolls [string[]] and [byte[]] back into
    # object[], and SetValue then rejects the value as not matching MultiString or Binary.
    # Scalar kinds appear to work either way, which is what makes this one easy to miss.
    $typed = $null
    switch ($Kind) {
        'dword' { $typed = [int]$Data }
        'qword' { $typed = [long]$Data }
        'string' { $typed = [string]$Data }
        'expandstring' { $typed = [string]$Data }
        'multistring' { $typed = [string[]]$Data }
        'binary' { $typed = [byte[]]$Data }
    }

    $handle = $null
    try {
        $handle = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($path, $true)
        if ($null -eq $handle) {
            throw "Could not create or open HKLM\$path for writing."
        }
        $handle.SetValue($Name, $typed, $valueKind)
    }
    finally {
        if ($handle) { $handle.Dispose() }
    }
}

function Remove-OfflineRegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Name
    )

    $path = Get-OfflineSubKeyPath -MountName $MountName -Key $Key
    $handle = $null
    try {
        $handle = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path, $true)
        if ($null -eq $handle) { return }
        # false: deleting something already absent is the desired end state, not an error.
        $handle.DeleteValue($Name, $false)
    }
    finally {
        if ($handle) { $handle.Dispose() }
    }
}

function Remove-OfflineRegistryKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [string] $Key
    )

    $path = Get-OfflineSubKeyPath -MountName $MountName -Key $Key
    if (-not (Test-OfflineRegistryKey -MountName $MountName -Key $Key)) { return }

    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($path, $false)
}

function Invoke-WithOfflineHive {
    <#
    .SYNOPSIS
        Mounts a hive, runs the body, and unloads it whatever happens.

    .DESCRIPTION
        The preferred entry point. A leaked mount does not just fail this build, it leaves
        the machine's registry and DISM state wedged for everything afterwards.

    .PARAMETER Body
        Receives the mount name as its first argument.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $HivePath,
        [Parameter(Mandatory)] [string] $MountName,
        [Parameter(Mandatory)] [scriptblock] $Body
    )

    Mount-OfflineHive -HivePath $HivePath -MountName $MountName | Out-Null
    try {
        return & $Body $MountName
    }
    finally {
        Dismount-OfflineHive -MountName $MountName
    }
}

Export-ModuleMember -Function @(
    'Mount-OfflineHive',
    'Dismount-OfflineHive',
    'Invoke-WithOfflineHive',
    'Test-OfflineHiveLoaded',
    'Get-HiveFilePath',
    'Test-OfflineRegistryKey',
    'Get-OfflineRegistryValue',
    'Set-OfflineRegistryValue',
    'Remove-OfflineRegistryValue',
    'Remove-OfflineRegistryKey'
)
