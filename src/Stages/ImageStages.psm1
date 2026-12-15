<#
.SYNOPSIS
    Stage factories for getting from a source ISO to a trimmed install.wim.

.DESCRIPTION
    Each factory returns a stage descriptor for the pipeline in StageRunner. Stages are the
    only place DISM is called; every decision they act on comes from a pure planner that is
    unit tested on its own.

    The build Context passed to every action is a hashtable:

        Config      resolved config, paths already absolute
        Report      build report object
        Paths       Work, Media, Staging, Out, State, MountRoot
        Tools       Dism, Oscdimg
        Catalog     Entries, Profile
        ImageBuild  detected build number, filled in by the select-editions stage
        Editions    kept edition names, filled in by the select-editions stage

    Large inputs are declared as FileStamp rather than File. Hashing an 8 GB ISO on every
    run would cost more than the stage it lets us skip, and these files are produced whole
    by DISM or copied from media, never edited in place.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib\StageRunner.psm1') -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib\EditionPlan.psm1') -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib\Report.psm1') -DisableNameChecking

function Get-SourceImagePath {
    <#
    .SYNOPSIS
        The install image inside extracted media, whichever format it is.

    .DESCRIPTION
        Retail media commonly carries install.esd, which cannot be mounted at all. Either way
        the select-editions stage exports to a .wim, which is what makes the rest of the
        build possible.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $MediaPath)

    $sources = Join-Path $MediaPath 'sources'
    if (-not (Test-Path -LiteralPath $sources -PathType Container)) {
        throw "No sources folder found in '$MediaPath'."
    }
    $payloads = @(Get-ChildItem -LiteralPath $sources -Force -File |
            Where-Object { $_.Name -in 'install.wim', 'install.esd' -or $_.Name -like 'install*.swm' })
    if ($payloads.Count -ne 1 -or $payloads[0].Extension -notin '.wim', '.esd') {
        throw "Expected one install.wim or install.esd in '$sources'. Split or ambiguous media is unsupported."
    }
    return $payloads[0].FullName
}

function Invoke-RobocopyMirror {
    <#
    .SYNOPSIS
        Mirrors a directory tree, treating robocopy's success codes as success.

    .DESCRIPTION
        Robocopy returns a bit field, not a conventional exit code: anything below 8 means
        it copied what it was asked to. Treating non-zero as failure here would fail every
        single build, because a normal copy returns 1.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination
    )

    $arguments = @(
        $Source, $Destination, '/MIR',
        '/R:2', '/W:2',
        '/NFL', '/NDL', '/NJH', '/NJS', '/NP'
    )

    & robocopy.exe @arguments | Out-Null
    $code = $LASTEXITCODE

    if ($code -ge 8) {
        throw "Copying the source media failed (robocopy exit $code). Codes of 8 and above mean files were not copied."
    }
}

function Clear-ReadOnlyAttribute {
    <#
    .SYNOPSIS
        Clears the read-only flag across a tree.

    .DESCRIPTION
        Everything copied off an ISO arrives read-only, which makes the later stages fail
        when they replace install.wim or write Autounattend.xml into the media folder.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    Get-ChildItem -LiteralPath $Path -Recurse -Force -File | ForEach-Object {
        if ($_.IsReadOnly) { $_.IsReadOnly = $false }
    }
}

function New-ExtractIsoStage {
    <#
    .SYNOPSIS
        Copies the source ISO's contents into the work directory.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $isoPath = [string]$Context.Config['source']['isoPath']
    $mediaPath = [string]$Context.Paths.Media

    return New-BuildStage -Id '10-extract-iso' -Name 'Extract source ISO' `
        -Inputs @(@{ Kind = 'FileStamp'; Path = $isoPath }) `
        -Outputs @((Join-Path $mediaPath 'setup.exe')) `
        -Action {
        param($Context)

        $iso = [string]$Context.Config['source']['isoPath']
        $media = [string]$Context.Paths.Media

        if (-not (Test-Path -LiteralPath $iso -PathType Leaf)) {
            throw "Source ISO not found: $iso"
        }

        if (-not (Test-Path -LiteralPath $media)) {
            New-Item -ItemType Directory -Path $media -Force | Out-Null
        }

        if ((Get-DiskImage -ImagePath $iso -ErrorAction Stop).Attached) {
            throw "Source ISO is already attached: $iso. Dismount it before building."
        }

        Write-Host "    mounting $iso read-only"
        $image = Mount-DiskImage -ImagePath $iso -StorageType ISO -Access ReadOnly -PassThru -ErrorAction Stop
        try {
            $volumes = @(Get-Volume -DiskImage $image -ErrorAction Stop)
            if ($volumes.Count -ne 1 -or $volumes[0].DriveLetter -notmatch '^[A-Z]$') {
                throw 'The mounted source ISO does not expose one drive letter.'
            }
            $driveRoot = '{0}:\' -f $volumes[0].DriveLetter
            Write-Host "    copying $driveRoot to $media"
            Invoke-RobocopyMirror -Source $driveRoot -Destination $media
            if ($Context.ContainsKey('VerifyCopy') -and $Context.VerifyCopy) {
                & $Context.VerifyCopy $driveRoot $media $Context
            }
        }
        finally {
            # Always dismount: a leaked ISO mount survives the process and confuses the
            # next run, which sees a drive letter that is no longer the image it expects.
            Dismount-DiskImage -InputObject $image -ErrorAction Stop | Out-Null
        }

        Clear-ReadOnlyAttribute -Path $media

        $sizeBytes = (Get-Item -LiteralPath $iso).Length
        Add-SizeSample -Report $Context.Report -Label 'source-iso' -Bytes $sizeBytes
    }
}

function New-SelectEditionsStage {
    <#
    .SYNOPSIS
        Exports only the configured editions into a fresh install.wim.

    .DESCRIPTION
        This is the first and largest size lever on multi-edition media, and a no-op on a
        single-edition image such as LTSC or IoT, which is exactly what version-agnostic
        has to mean.

        The intermediate export uses fast compression deliberately. Maximum compression is
        paid once, at the final export, rather than on every intermediate artifact.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $mediaPath = [string]$Context.Paths.Media
    $stagingPath = [string]$Context.Paths.Staging
    $keep = @($Context.Config['editions']['keep'])

    return New-BuildStage -Id '20-select-editions' -Name 'Trim editions' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $mediaPath 'sources\install.wim') }
        @{ Kind = 'FileStamp'; Path = (Join-Path $mediaPath 'sources\install.esd') }
        @{ Kind = 'Value'; Name = 'editions.keep'; Value = $keep }
    ) `
        -Outputs @((Join-Path $stagingPath 'install.wim')) `
        -Action {
        param($Context)

        $media = [string]$Context.Paths.Media
        $staging = [string]$Context.Paths.Staging
        $keep = @($Context.Config['editions']['keep'])

        $source = Get-SourceImagePath -MediaPath $media
        Write-Host "    reading editions from $source"

        # Two passes: the summary call does not carry the version, and the version is what
        # the catalog's applicability filters are matched against.
        $summaries = @(Get-WindowsImage -ImagePath $source -ErrorAction Stop)
        $images = @()
        foreach ($summary in $summaries) {
            $detail = Get-WindowsImage -ImagePath $source -Index $summary.ImageIndex -ErrorAction Stop
            $images += [pscustomobject]@{
                ImageIndex       = $summary.ImageIndex
                ImageName        = $summary.ImageName
                ImageDescription = $summary.ImageDescription
                ImageSize        = $summary.ImageSize
                Version          = [string]$detail.Version
            }
        }

        $plan = Resolve-EditionPlan -Images $images -Keep $keep

        $build = Get-PlanBuildNumber -Plan $plan
        $Context.ImageBuild = $build
        $Context.Editions = @($plan.Keep | ForEach-Object { [string]$_.ImageName })
        Set-ReportImageInfo -Report $Context.Report -Build $build -Editions $Context.Editions

        Write-Host ("    detected build {0}; keeping {1}; dropping {2}" -f `
                $build, ($Context.Editions -join ', '), (@($plan.Drop).Count))

        if (-not (Test-Path -LiteralPath $staging)) {
            New-Item -ItemType Directory -Path $staging -Force | Out-Null
        }

        $destination = Join-Path $staging 'install.wim'
        if (Test-Path -LiteralPath $destination) {
            Remove-Item -LiteralPath $destination -Force
        }

        foreach ($image in $plan.Keep) {
            Write-Host ("    exporting index {0}: {1}" -f $image.ImageIndex, $image.ImageName)
            Export-WindowsImage -SourceImagePath $source -SourceIndex $image.ImageIndex `
                -DestinationImagePath $destination -CompressionType Fast -ErrorAction Stop | Out-Null
        }

        Add-SizeSample -Report $Context.Report -Label 'after-edition-trim' `
            -Bytes (Get-Item -LiteralPath $destination).Length
    }
}

Export-ModuleMember -Function @(
    'New-ExtractIsoStage',
    'New-SelectEditionsStage',
    'Get-SourceImagePath',
    'Invoke-RobocopyMirror',
    'Clear-ReadOnlyAttribute'
)
