<#
.SYNOPSIS
    Locating the ADK deployment tools, and making DISM's exit codes legible.

.DESCRIPTION
    Two jobs, both about failing in a way someone can act on.

    Tool discovery: Microsoft's guidance is to use the DISM that matches the target OS, and
    oscdimg only ships with the ADK. Neither is on PATH by default. Finding them, preferring
    the newest kit, and otherwise saying exactly what to install beats a build that dies
    forty minutes in with "the term 'oscdimg' is not recognized".

    Exit codes: DISM reports failures as HRESULTs, and $LASTEXITCODE delivers them as signed
    Int32. 0x800F081E, the code you get when a cumulative update does not apply to the image
    you pointed it at, arrives as a large negative number. Mapping only the unsigned form is
    how the single most common integration error ends up logged as "unknown DISM error".
#>

Set-StrictMode -Version Latest

# Keyed by the unsigned 32-bit form, as Int64. Every key carries the L suffix and every
# lookup casts to [long], for two reasons that are easy to get wrong:
#
#   1. PowerShell parses an eight-digit hex literal as Int32, so a bare 0x800F081E is the
#      NEGATIVE number -2146498018, not 2148469278.
#   2. Hashtable key equality is type-sensitive. A key stored as Int32 0 is not found by
#      ContainsKey([long]0), so mixing int and long keys here would silently lose entries.
$script:DismExitCodes = @{
    0L          = 'Succeeded.'
    3010L       = 'Succeeded, but a reboot is required before the change takes effect.'
    1605L       = 'The package is not installed, so it cannot be removed.'
    0x80070002L = 'The system cannot find the file specified (0x80070002). Check the package path.'
    0x8007007BL = 'The file or directory name syntax is incorrect (0x8007007B). Check for a trailing backslash or an unquoted path.'
    0x80070490L = 'Element not found (0x80070490). The package, capability or feature name does not exist in this image.'
    0x800F081EL = 'The package is not applicable to this image (0x800F081E). The update targets a different Windows version, edition or architecture than the mounted image.'
    0x800F0805L = 'The image path is invalid (0x800F0805). Check the mount path and that the image is actually mounted.'
    0x800F0806L = 'A pending online action is blocking this operation (0x800F0806). The image has a pending servicing operation that must complete first.'
    0x800F082FL = 'The package failed to install and was rolled back (0x800F082F). The DISM log names the component.'
    0x800F0922L = 'The operation failed (0x800F0922). Commonly a full or missing system-reserved partition when applied online.'
    0xC1420127L = 'The image is already mounted or the mount point is in use (0xC1420127). Run Clear-WindowsCorruptMountPoint.'
}

function ConvertTo-UnsignedExitCode {
    <#
    .SYNOPSIS
        Normalises a DISM exit code to its unsigned 32-bit form.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)] [long] $ExitCode)

    # 0xFFFFFFFFL, not 0xFFFFFFFF. The latter is Int32 -1, so the mask would be a no-op and
    # a negative exit code would come back out unchanged.
    return ([long]$ExitCode -band 0xFFFFFFFFL)
}

function Get-DismExitCodeMeaning {
    <#
    .SYNOPSIS
        A sentence explaining a DISM exit code. Never throws, whatever it is handed.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [long] $ExitCode)

    $unsigned = ConvertTo-UnsignedExitCode -ExitCode $ExitCode

    if ($script:DismExitCodes.ContainsKey([long]$unsigned)) {
        return [string]$script:DismExitCodes[[long]$unsigned]
    }

    return ('DISM returned an unrecognised exit code 0x{0:X8} ({1}). Check the DISM log at %WINDIR%\Logs\DISM\dism.log.' -f $unsigned, $ExitCode)
}

function Test-DismExitCodeSuccess {
    <#
    .SYNOPSIS
        Whether a DISM exit code means the operation worked.

    .DESCRIPTION
        3010 counts as success: the operation completed and wants a reboot. Treating it as a
        failure aborts builds that actually succeeded.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [long] $ExitCode)

    $unsigned = ConvertTo-UnsignedExitCode -ExitCode $ExitCode
    return ($unsigned -eq 0 -or $unsigned -eq 3010)
}

function Get-DefaultAdkSearchRoot {
    <#
    .SYNOPSIS
        Where the Windows ADK normally lands, newest layout first.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $roots = @()
    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if ($base) { $roots += (Join-Path $base 'Windows Kits\10') }
    }
    return [string[]]$roots
}

function Get-PathVersionRank {
    <#
    .SYNOPSIS
        The highest version-like directory segment in a path, for ranking two copies of the
        same tool from different kits.
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param([Parameter(Mandatory)] [string] $Path)

    $best = [version]'0.0.0.0'
    foreach ($segment in ($Path -split '[\\/]')) {
        $parsed = $null
        if ([version]::TryParse($segment, [ref]$parsed)) {
            if ($parsed -gt $best) { $best = $parsed }
        }
    }
    return $best
}

function Find-DeploymentTool {
    <#
    .SYNOPSIS
        Locates a tool under the given roots, preferring the newest kit. Returns null when
        it is not there.

    .DESCRIPTION
        Version segments are compared as versions, not as text, because 10.0.9.0 sorts after
        10.0.10.0 alphabetically and would otherwise select the older kit.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $SearchRoots
    )

    $found = New-Object System.Collections.Generic.List[object]

    foreach ($root in $SearchRoots) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }

        # Not $matches: that is an automatic variable, and assigning to it clobbers the
        # capture groups of whatever regex ran last.
        $hits = Get-ChildItem -LiteralPath $root -Filter $Name -Recurse -File -ErrorAction SilentlyContinue
        foreach ($m in $hits) {
            $found.Add([pscustomobject]@{
                    FullName = $m.FullName
                    Rank     = Get-PathVersionRank -Path $m.FullName
                })
        }
    }

    if ($found.Count -eq 0) { return $null }

    $best = $found.ToArray() | Sort-Object -Property Rank, FullName -Descending | Select-Object -First 1
    return $best.FullName
}

function Assert-DeploymentTool {
    <#
    .SYNOPSIS
        Locates a tool or fails with instructions for getting it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $SearchRoots
    )

    $path = Find-DeploymentTool -Name $Name -SearchRoots $SearchRoots
    if ($path) { return $path }

    throw ("Could not find '$Name' under: $($SearchRoots -join '; '). " +
        'Install the Windows ADK and select only the Deployment Tools feature: ' +
        'https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install . ' +
        'Set build.adkPath in the config to override discovery.')
}

function Invoke-DismExe {
    <#
    .SYNOPSIS
        Runs dism.exe and throws a legible error on failure.

    .DESCRIPTION
        Used only for operations the DISM PowerShell module does not expose, which in this
        project means /Cleanup-Image /StartComponentCleanup /ResetBase. Everything else goes
        through the cmdlets.

        Not unit tested: there is nothing here to test without a real DISM and a real image,
        and faking either would only assert that the fake was called. It is covered by the
        real build and by tools/Test-BuiltIso.ps1.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $DismPath,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [string] $Activity = 'DISM operation'
    )

    Write-Host ("    dism {0}" -f ($Arguments -join ' '))
    & $DismPath @Arguments | Write-Verbose
    $code = $LASTEXITCODE

    if (-not (Test-DismExitCodeSuccess -ExitCode $code)) {
        throw "$Activity failed. $(Get-DismExitCodeMeaning -ExitCode $code)"
    }

    return $code
}

Export-ModuleMember -Function @(
    'Find-DeploymentTool',
    'Assert-DeploymentTool',
    'Get-DefaultAdkSearchRoot',
    'Get-DismExitCodeMeaning',
    'Test-DismExitCodeSuccess',
    'ConvertTo-UnsignedExitCode',
    'Get-PathVersionRank',
    'Invoke-DismExe'
)
