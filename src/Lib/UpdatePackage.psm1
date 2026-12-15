<#
.SYNOPSIS
    Classifies the update packages in the drop folder and plans where each one goes.

.DESCRIPTION
    Microsoft's documented sequence sends different packages to different images: the
    cumulative update and the .NET cumulative update go to install.wim, the Safe OS dynamic
    update goes to winre.wim, and the Setup dynamic update goes to the media sources folder.
    Getting that wrong does not error, it just produces an ISO that is quietly less patched
    than you think.

    The strictest rule here is the staging set. The cumulative update folder handed to
    Add-WindowsPackage must contain the target cumulative update and its checkpoints and
    nothing else, because DISM discovers and processes every cumulative package it finds
    there. A stray .msu in that folder is a silent wrong result rather than a failure, so
    Get-LcuStagingSet is the only thing allowed to decide what gets copied into it.

    What this module deliberately does NOT claim: it cannot tell you that a checkpoint is
    missing. Which checkpoints exist for a given release is knowledge that lives in the
    Microsoft Update Catalog, not in the files on disk. It validates what is checkable
    offline (architecture, parseable versions, one unambiguous target, no duplicate roles)
    and leaves the rest to DISM, which fails loudly when the chain is genuinely broken.
#>

Set-StrictMode -Version Latest

function Get-UpdatePackageRole {
    <#
    .SYNOPSIS
        Which image a package belongs to, from its product name.

    .DESCRIPTION
        Safe OS is checked before Setup because both product names contain
        "Dynamic Update" and the Safe OS one would otherwise match the Setup rule.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Package)

    $product = [string]$Package.ProductName

    if ($product -match 'Safe\s*OS') { return 'safeos' }
    if ($product -match 'Setup\s*Dynamic') { return 'setup' }
    if ($product -match '\.NET') { return 'dotnet' }
    return 'cumulative'
}

function Resolve-UpdatePlan {
    <#
    .SYNOPSIS
        Turns a flat list of package records into a plan naming each package's role.

    .PARAMETER Packages
        Records carrying at least FileName, ProductName, Version and Architecture. The
        caller obtains these from Get-WindowsPackage against each file, so this function
        stays pure and testable without real .msu files.

    .PARAMETER RequireCumulative
        When true, a drop folder with no cumulative update fails here rather than producing
        an unpatched ISO that looks like a successful build.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Packages,
        [Parameter(Mandatory)] [string] $ImageArchitecture,
        [bool] $RequireCumulative = $false
    )

    $all = @($Packages)

    # Architecture first: a package for the wrong architecture would otherwise be sorted
    # into the target slot and silently ignored by DISM later.
    foreach ($p in $all) {
        $arch = [string]$p.Architecture
        if ($arch -and $arch -ine $ImageArchitecture) {
            throw ("Update package '$($p.FileName)' targets architecture '$arch' but the image is " +
                "'$ImageArchitecture'. Remove it from the updates folder.")
        }
    }

    $classified = @()
    foreach ($p in $all) {
        $version = $null
        if (-not [version]::TryParse([string]$p.Version, [ref]$version)) {
            throw ("Update package '$($p.FileName)' has an unparseable version '$($p.Version)'. " +
                'Expected four-part form such as 10.0.26100.5000.')
        }
        $classified += [pscustomobject]@{
            Package = $p
            Role    = Get-UpdatePackageRole -Package $p
            Version = $version
        }
    }

    $cumulatives = @($classified | Where-Object { $_.Role -eq 'cumulative' } | Sort-Object Version)
    $dotnet = @($classified | Where-Object { $_.Role -eq 'dotnet' })
    $safeos = @($classified | Where-Object { $_.Role -eq 'safeos' })
    $setup = @($classified | Where-Object { $_.Role -eq 'setup' })

    foreach ($pair in @(
            @{ Items = $dotnet; Label = '.NET cumulative update' }
            @{ Items = $safeos; Label = 'Safe OS dynamic update' }
            @{ Items = $setup; Label = 'Setup dynamic update' }
        )) {
        if (@($pair.Items).Count -gt 1) {
            $names = (@($pair.Items) | ForEach-Object { $_.Package.FileName }) -join ', '
            throw "More than one $($pair.Label) found in the updates folder: $names. Keep exactly one."
        }
    }

    # Two cumulative packages at the same version means there is no single newest package,
    # so there is no way to tell which is the target and which is a checkpoint.
    for ($i = 1; $i -lt $cumulatives.Count; $i++) {
        if ($cumulatives[$i].Version -eq $cumulatives[$i - 1].Version) {
            throw ("Two cumulative updates share version $($cumulatives[$i].Version): " +
                "'$($cumulatives[$i - 1].Package.FileName)' and '$($cumulatives[$i].Package.FileName)'. " +
                'Keep only one of them.')
        }
    }

    $target = $null
    $checkpoints = @()
    if ($cumulatives.Count -gt 0) {
        $target = $cumulatives[-1].Package
        if ($cumulatives.Count -gt 1) {
            $checkpoints = @($cumulatives[0..($cumulatives.Count - 2)] | ForEach-Object { $_.Package })
        }
    }
    elseif ($RequireCumulative) {
        throw ('No cumulative update was found in the updates folder, and the config requires one. ' +
            'Add the target cumulative update .msu, or set updates.required to false.')
    }

    return [pscustomobject]@{
        TargetCumulative    = $target
        Checkpoints         = $checkpoints
        DotNetCumulative    = if ($dotnet.Count -gt 0) { $dotnet[0].Package } else { $null }
        SafeOsDynamicUpdate = if ($safeos.Count -gt 0) { $safeos[0].Package } else { $null }
        SetupDynamicUpdate  = if ($setup.Count -gt 0) { $setup[0].Package } else { $null }
    }
}

function Get-LcuStagingSet {
    <#
    .SYNOPSIS
        Exactly what may be copied into the isolated cumulative update folder: the
        checkpoints oldest first, then the target. Nothing else, ever.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)] $Plan)

    if ($null -eq $Plan.TargetCumulative) { return @() }
    return @(@($Plan.Checkpoints) + @($Plan.TargetCumulative))
}

Export-ModuleMember -Function @(
    'Resolve-UpdatePlan',
    'Get-LcuStagingSet',
    'Get-UpdatePackageRole'
)
