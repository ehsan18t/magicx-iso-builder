<#
.SYNOPSIS
    Decides which image indices survive the edition trim, and detects the image build.

.DESCRIPTION
    Pure planning over records shaped like Get-WindowsImage output, so the decision is
    testable without an install.wim and the DISM call stays in the stage that owns it.

    Edition names are matched exactly, case-insensitively. Not with wildcards: "Windows 11
    Pro" must never quietly also match "Windows 11 Pro N", which is a different edition with
    different licensing, and someone who wanted both would say so.

    The build number is detected from the image rather than declared in config. That is what
    makes the catalog's applicability filters mean anything.
#>

Set-StrictMode -Version Latest

function Get-ImageBuildNumber {
    <#
    .SYNOPSIS
        The build component of an image version, or 0 when it cannot be read.

    .DESCRIPTION
        Returns 0 rather than throwing. The builder logs the detected build and asserts
        nothing about it, so an unfamiliar version string must not stop a build that would
        otherwise work. It only costs the applicability filters their precision.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [AllowNull()] [string] $Version)

    if ([string]::IsNullOrWhiteSpace($Version)) { return 0 }

    $parsed = $null
    if (-not [version]::TryParse($Version, [ref]$parsed)) { return 0 }
    if ($parsed.Build -lt 0) { return 0 }

    return [int]$parsed.Build
}

function Resolve-EditionPlan {
    <#
    .SYNOPSIS
        Splits the image list into the editions to keep and the ones to drop.

    .PARAMETER Keep
        Edition names exactly as Get-WindowsImage reports them, or a single "*" to keep
        everything. Order matters: it becomes the index order of the exported image, which
        is the order someone sees when picking an edition at install time.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Images,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Keep
    )

    $wanted = @($Keep)
    if ($wanted.Count -eq 0) {
        throw 'editions.keep is empty. The build would produce an image containing no editions at all.'
    }

    $available = @($Images)
    $availableNames = @($available | ForEach-Object { [string]$_.ImageName })

    if ($wanted.Count -eq 1 -and $wanted[0] -eq '*') {
        return [pscustomobject]@{
            Keep   = $available
            Drop   = @()
            IsNoOp = $true
        }
    }

    $seen = @{}
    foreach ($name in $wanted) {
        $lower = ([string]$name).ToLowerInvariant()
        if ($seen.ContainsKey($lower)) {
            throw "editions.keep lists '$name' more than once."
        }
        $seen[$lower] = $true
    }

    $keepRecords = @()
    foreach ($name in $wanted) {
        $match = $null
        foreach ($image in $available) {
            if ([string]$image.ImageName -ieq [string]$name) { $match = $image; break }
        }

        if ($null -eq $match) {
            throw ("Edition '$name' is not in this image. Available editions: " +
                ($availableNames -join ', ') + '.')
        }

        $keepRecords += $match
    }

    $keptIndices = @{}
    foreach ($k in $keepRecords) { $keptIndices[[int]$k.ImageIndex] = $true }

    $dropRecords = @()
    foreach ($image in $available) {
        if (-not $keptIndices.ContainsKey([int]$image.ImageIndex)) { $dropRecords += $image }
    }

    return [pscustomobject]@{
        Keep   = $keepRecords
        Drop   = $dropRecords
        IsNoOp = ($dropRecords.Count -eq 0)
    }
}

function Get-PlanBuildNumber {
    <#
    .SYNOPSIS
        The build number of the editions being kept, or 0 if none reports a usable version.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Plan)

    foreach ($image in @($Plan.Keep)) {
        $version = ''
        if ($null -ne $image.PSObject.Properties['Version']) { $version = [string]$image.Version }

        $build = Get-ImageBuildNumber -Version $version
        if ($build -gt 0) { return $build }
    }

    return 0
}

Export-ModuleMember -Function @(
    'Resolve-EditionPlan',
    'Get-ImageBuildNumber',
    'Get-PlanBuildNumber'
)
