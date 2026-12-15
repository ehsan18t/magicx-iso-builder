<#
.SYNOPSIS
    Loads and validates the build config, applies defaults, resolves paths, loads profiles,
    and performs the preflight checks that must happen before anything is mounted.

.DESCRIPTION
    Everything here runs before the first DISM call, by design. A typo in the config, a
    missing profile or a full disk should cost a second, not forty minutes and a wedged
    mount point.

    Defaults fill only ABSENT keys, never falsy ones. A config that deliberately sets
    resetBase to false must keep it: silently replacing an explicit false with a true
    default would quietly add two gigabytes of savings the author had opted out of.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -DisableNameChecking

function Get-BuildConfigDefault {
    <#
    .SYNOPSIS
        The default config. Every value here is a decision, not a placeholder.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    return @{
        source      = @{ sha256 = $null }
        output      = @{ isoName = 'magicx.iso'; volumeLabel = 'MAGICX_X64FRE' }
        updates     = @{
            directory                = '.\updates'
            required                 = $true
            applyDotNet              = $true
            applySafeOsDynamicUpdate = $true
            applySetupDynamicUpdate  = $true
        }
        catalog     = @{ directory = '.\catalog'; include = @(); exclude = @() }
        languages   = @{ keep = @('en-US'); removeOthers = $true }
        # wim-max rather than esd: the result stays mountable, so it can be inspected,
        # verified and re-serviced later.
        packaging   = @{ mode = 'wim-max'; splitOverGb = 4 }
        # Serviced and cleaned, never deleted: removing it costs Reset This PC and startup repair.
        winre       = @{ service = $true }
        # ResetBase is where most of the size reduction comes from.
        cleanup     = @{ startComponentCleanup = $true; resetBase = $true }
        unattend    = @{
            enabled               = $true
            locale                = 'en-US'
            inputLocale           = 'en-US'
            timeZone              = 'UTC'
            localAccount          = @{
                name        = 'Admin'
                displayName = 'Admin'
                group       = 'Administrators'
                password    = $null
            }
            skipPrivacyPages      = $true
            skipOneDriveSetup     = $true
            # Off by default: a support-posture choice, not a debloat one.
            bypassHardwareChecks  = $false
            hideOemProductKeyPage = $true
        }
        postInstall = @{
            enabled            = $true
            writeSetupComplete = $true
            logPath            = 'C:\Windows\Temp\magicx-postinstall.log'
        }
        build       = @{
            workDirectory = '.\work'
            resume        = $true
            minimumFreeGb = 60
            adkPath       = $null
        }
        verify      = @{ offlineAssertions = $true; failOnAssertionMismatch = $true }
    }
}

function Merge-ConfigDefault {
    <#
    .SYNOPSIS
        Fills absent keys in Target from Defaults, recursively. Present keys are never
        touched, whatever their value.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Target,
        [Parameter(Mandatory)] [hashtable] $Defaults
    )

    foreach ($key in $Defaults.Keys) {
        $default = $Defaults[$key]

        # Contains, not truthiness: an explicit $false or 0 in the config is a decision.
        if (-not $Target.Contains($key)) {
            $Target[$key] = $default
            continue
        }

        if ($default -is [hashtable] -and $Target[$key] -is [System.Collections.IDictionary]) {
            Merge-ConfigDefault -Target $Target[$key] -Defaults $default
        }
    }
}

function Import-BuildConfig {
    <#
    .SYNOPSIS
        Reads the config, validates it against the schema, and applies defaults.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $SchemaPath
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Build config not found: $Path"
    }

    $config = Read-JsonFile -Path $Path
    $schema = Read-JsonFile -Path $SchemaPath

    $violations = @(Test-JsonSchema -Data $config -Schema $schema)
    if ($violations.Count -gt 0) {
        $shown = $violations | Select-Object -First 10
        $more = if ($violations.Count -gt 10) { "`n  ... and $($violations.Count - 10) more" } else { '' }
        throw ("Build config '$(Split-Path -Leaf $Path)' failed validation with $($violations.Count) problem(s):`n  " +
            ($shown -join "`n  ") + $more)
    }

    Merge-ConfigDefault -Target $config -Defaults (Get-BuildConfigDefault)
    return $config
}

function Resolve-BuildPath {
    <#
    .SYNOPSIS
        Makes a possibly relative config path absolute against the base directory.

    .DESCRIPTION
        Pure string work: the path is not required to exist, because most of these are
        directories the build is about to create.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $BaseDirectory
    )

    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }

    # GetFullPath normalises the ".\" away, so the result compares equal to a plain join.
    return [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($BaseDirectory, $Path))
}

function Resolve-BuildConfigPath {
    <#
    .SYNOPSIS
        Resolves every path in the config against the base directory, in place.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string] $BaseDirectory
    )

    $targets = @(
        @{ Section = 'source'; Key = 'isoPath' }
        @{ Section = 'output'; Key = 'directory' }
        @{ Section = 'updates'; Key = 'directory' }
        @{ Section = 'catalog'; Key = 'directory' }
        @{ Section = 'build'; Key = 'workDirectory' }
        @{ Section = 'build'; Key = 'adkPath' }
    )

    foreach ($t in $targets) {
        $section = $t.Section
        $key = $t.Key
        if (-not $Config.Contains($section)) { continue }
        if ($Config[$section] -isnot [System.Collections.IDictionary]) { continue }
        if (-not $Config[$section].Contains($key)) { continue }
        if ($null -eq $Config[$section][$key]) { continue }

        $Config[$section][$key] = Resolve-BuildPath -Path ([string]$Config[$section][$key]) -BaseDirectory $BaseDirectory
    }

    return $Config
}

function Import-CatalogProfile {
    <#
    .SYNOPSIS
        Loads a named profile, which decides which risk tiers are applied.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $ProfilesDirectory,
        [Parameter(Mandatory)] [string] $Name
    )

    $available = @()
    if (Test-Path -LiteralPath $ProfilesDirectory -PathType Container) {
        $available = @(Get-ChildItem -LiteralPath $ProfilesDirectory -Filter '*.json' -File |
                ForEach-Object { $_.BaseName } | Sort-Object)
    }

    $path = Join-Path $ProfilesDirectory "$Name.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $list = if ($available.Count -gt 0) { $available -join ', ' } else { '(none found)' }
        throw "Catalog profile '$Name' not found in '$ProfilesDirectory'. Available profiles: $list."
    }

    $doc = Read-JsonFile -Path $path

    $tiers = @()
    if ($doc.Contains('tiers') -and $null -ne $doc['tiers']) { $tiers = @($doc['tiers']) }
    if ($tiers.Count -eq 0) {
        throw ("Catalog profile '$Name' selects no tiers, so it would apply nothing at all. " +
            "Give it at least one of: safe, moderate, aggressive.")
    }

    $include = @()
    if ($doc.Contains('include') -and $null -ne $doc['include']) { $include = @($doc['include']) }

    $exclude = @()
    if ($doc.Contains('exclude') -and $null -ne $doc['exclude']) { $exclude = @($doc['exclude']) }

    return [pscustomobject]@{
        Name        = $Name
        Description = if ($doc.Contains('description')) { [string]$doc['description'] } else { '' }
        Tiers       = [string[]]$tiers
        Include     = [string[]]$include
        Exclude     = [string[]]$exclude
        Path        = $path
    }
}

function Assert-FreeSpace {
    <#
    .SYNOPSIS
        Fails before the build starts if the drive cannot hold it.

    .DESCRIPTION
        A full build stages the extracted media, the exported editions, the mount directory
        and the final image at once. Running out halfway through leaves a mounted image and
        a part-written WIM, which is a far worse place to be than a refusal up front.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [double] $RequiredGb
    )

    $qualifier = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
    $drive = [IO.DriveInfo]::new($qualifier)
    $availableGb = $drive.AvailableFreeSpace / 1GB

    if ($availableGb -lt $RequiredGb) {
        throw ("Not enough free space on $qualifier for the build: needs $RequiredGb GB, " +
            "$([Math]::Round($availableGb, 1)) GB available. Free up space or point build.workDirectory at another drive.")
    }
}

Export-ModuleMember -Function @(
    'Import-BuildConfig',
    'Get-BuildConfigDefault',
    'Merge-ConfigDefault',
    'Resolve-BuildPath',
    'Resolve-BuildConfigPath',
    'Import-CatalogProfile',
    'Assert-FreeSpace'
)
