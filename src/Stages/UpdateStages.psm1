<#
.SYNOPSIS
    Stage factory for integrating the cumulative update chain.

.DESCRIPTION
    The rule that matters here is the isolated folder. The cumulative update folder handed to
    Add-WindowsPackage must hold the target update and its checkpoints and nothing else,
    because DISM discovers and processes every cumulative package it finds there. A stray
    .msu in that folder is a silent wrong result, not an error, so the staging folder is
    built from scratch on every run from Get-LcuStagingSet and nothing else may write to it.

.NOTES
    UNVERIFIED: the mapping from a package file to its role and version has not been checked
    against real .msu and .cab files, because this machine has neither. Get-WindowsPackage
    is asked first and the filename is the fallback. If a build misclassifies a package,
    this function is the first place to look, and the build report names what it decided.
#>

Set-StrictMode -Version Latest

$libRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'Lib'
Import-Module (Join-Path $libRoot 'StageRunner.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'UpdatePackage.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Report.psm1') -DisableNameChecking
Import-Module (Join-Path $libRoot 'Dism.psm1') -DisableNameChecking

function Get-PackageIdentityPart {
    <#
    .SYNOPSIS
        Pulls architecture and version out of a package identity string.

    .DESCRIPTION
        Identities look like Name~PublicKeyToken~Architecture~Language~Version.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Identity)

    $result = @{ Architecture = ''; Version = '' }
    if ([string]::IsNullOrWhiteSpace($Identity)) { return $result }

    $segments = $Identity -split '~'
    if ($segments.Count -ge 3) { $result['Architecture'] = [string]$segments[2] }
    if ($segments.Count -ge 5) { $result['Version'] = [string]$segments[4] }
    return $result
}

function Get-PackageRoleFromFileName {
    <#
    .SYNOPSIS
        Best-effort role for a package file, from its name and extension.

    .DESCRIPTION
        Safe OS is tested before Setup because both dynamic updates ship as .cab and the
        Safe OS one often has "setup" nowhere in its name.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $FileName)

    $lower = $FileName.ToLowerInvariant()

    if ($lower -match 'safe[_-]?os') { return 'safeos' }
    if ($lower -match '\.cab$') { return 'setup' }
    if ($lower -match 'ndp|dotnet|netfx') { return 'dotnet' }
    return 'cumulative'
}

function Get-UpdatePackageRecord {
    <#
    .SYNOPSIS
        Builds the record Resolve-UpdatePlan consumes, for one package file.

    .PARAMETER MountPath
        A mounted image. Get-WindowsPackage needs one to read package metadata, and it is
        the only reliable source of the version a cumulative update reports.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $MountPath,
        [Parameter(Mandatory)] [System.IO.FileInfo] $File,
        [Parameter(Mandatory)] [string] $ImageArchitecture
    )

    $role = Get-PackageRoleFromFileName -FileName $File.Name
    $identity = ''

    try {
        $info = Get-WindowsPackage -Path $MountPath -PackagePath $File.FullName -ErrorAction Stop
        if ($info) {
            $first = @($info)[0]
            if ($first.PSObject.Properties['PackageName']) { $identity = [string]$first.PackageName }
        }
    }
    catch {
        # Dynamic update .cab files are not image packages and cannot be queried this way.
        # That is expected, and the filename already told us the role.
        Write-Verbose "Could not read package metadata for $($File.Name): $($_.Exception.Message)"
    }

    $parts = Get-PackageIdentityPart -Identity $identity
    $architecture = if ($parts['Architecture']) { $parts['Architecture'] } else { $ImageArchitecture }
    $version = $parts['Version']

    if (-not $version) {
        if ($role -eq 'cumulative') {
            throw ("Could not determine the version of cumulative update '$($File.Name)'. " +
                'Without it there is no way to tell the target update from its checkpoints. ' +
                'Check that the file is a genuine .msu for this image architecture.')
        }
        # Role is single-slot (one Safe OS, one Setup DU, one .NET CU), so ordering is
        # irrelevant and a placeholder is honest here.
        $version = '0.0.0.0'
    }

    $productName = switch ($role) {
        'safeos' { 'Safe OS Dynamic Update' }
        'setup' { 'Windows Setup Dynamic Update' }
        'dotnet' { 'Microsoft .NET Framework' }
        default { 'Microsoft-Windows-Client' }
    }

    return [pscustomobject]@{
        Path         = $File.FullName
        FileName     = $File.Name
        ProductName  = $productName
        Version      = $version
        Architecture = $architecture
        Identity     = $identity
    }
}

function New-LcuStagingFolder {
    <#
    .SYNOPSIS
        Builds the isolated folder DISM is pointed at, from scratch, every run.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Packages
    )

    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null

    foreach ($package in $Packages) {
        Copy-Item -LiteralPath $package.Path -Destination $Path -Force
    }

    return $Path
}

function New-ApplyUpdatesStage {
    <#
    .SYNOPSIS
        Mounts the trimmed image, integrates the update chain, and exports the result.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Context)

    $staging = [string]$Context.Paths.Staging
    $updatesDirectory = [string]$Context.Config['updates']['directory']

    return New-BuildStage -Id '30-apply-updates' -Name 'Integrate updates' `
        -Inputs @(
        @{ Kind = 'FileStamp'; Path = (Join-Path $staging 'install.wim') }
        @{ Kind = 'Directory'; Path = $updatesDirectory }
        @{ Kind = 'Value'; Name = 'updates'; Value = $Context.Config['updates'] }
    ) `
        -Outputs @((Join-Path $staging 'updated.wim')) `
        -Action {
        param($Context)

        $staging = [string]$Context.Paths.Staging
        $source = Join-Path $staging 'install.wim'
        $destination = Join-Path $staging 'updated.wim'
        $updatesDirectory = [string]$Context.Config['updates']['directory']
        $required = [bool]$Context.Config['updates']['required']

        $files = @()
        if (Test-Path -LiteralPath $updatesDirectory -PathType Container) {
            $files = @(Get-ChildItem -LiteralPath $updatesDirectory -File |
                    Where-Object { $_.Extension -in @('.msu', '.cab') } | Sort-Object Name)
        }

        if ($files.Count -eq 0) {
            if ($required) {
                throw ("No update packages found in '$updatesDirectory', and updates.required is true. " +
                    'Add the target cumulative update .msu, or set updates.required to false.')
            }
            Write-Host '    no update packages supplied; passing the image through unchanged'
            Copy-Item -LiteralPath $source -Destination $destination -Force
            Add-EntryOutcome -Report $Context.Report -Id 'updates' -Type 'update' `
                -Status 'skipped-not-applicable' -Detail 'No packages in the updates folder.'
            return
        }

        if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force }

        $mount = [string]$Context.Paths.MountRoot
        if (-not (Test-Path -LiteralPath $mount)) { New-Item -ItemType Directory -Path $mount -Force | Out-Null }

        # Index 1 is enough to read package metadata and to apply the chain; the remaining
        # indices are serviced in the same way by the catalog stage's per-edition loop.
        Write-Host "    mounting $source"
        Mount-WindowsImage -ImagePath $source -Index 1 -Path $mount -ErrorAction Stop | Out-Null

        try {
            $records = @()
            foreach ($file in $files) {
                $records += Get-UpdatePackageRecord -MountPath $mount -File $file -ImageArchitecture 'amd64'
            }

            $plan = Resolve-UpdatePlan -Packages $records -ImageArchitecture 'amd64' -RequireCumulative $required
            $stagingSet = @(Get-LcuStagingSet -Plan $plan)

            if ($stagingSet.Count -gt 0) {
                $lcuFolder = New-LcuStagingFolder -Path (Join-Path $staging 'lcu') -Packages $stagingSet
                $target = $plan.TargetCumulative

                Write-Host ("    staging {0} cumulative package(s); target {1}" -f $stagingSet.Count, $target.FileName)
                Write-Host '    applying cumulative update (DISM resolves checkpoints from the folder)'

                Add-WindowsPackage -Path $mount -PackagePath (Join-Path $lcuFolder $target.FileName) -ErrorAction Stop | Out-Null

                Add-EntryOutcome -Report $Context.Report -Id 'update-cumulative' -Type 'update' `
                    -Status 'applied' -Detail "$($target.FileName) with $(@($plan.Checkpoints).Count) checkpoint(s)"
            }

            if ($plan.DotNetCumulative -and [bool]$Context.Config['updates']['applyDotNet']) {
                Write-Host "    applying .NET cumulative update $($plan.DotNetCumulative.FileName)"
                Add-WindowsPackage -Path $mount -PackagePath $plan.DotNetCumulative.Path -ErrorAction Stop | Out-Null
                Add-EntryOutcome -Report $Context.Report -Id 'update-dotnet' -Type 'update' `
                    -Status 'applied' -Detail $plan.DotNetCumulative.FileName
            }

            # Carried forward for the stages that own them: Safe OS goes to winre.wim and the
            # Setup dynamic update goes to the media sources folder, never to install.wim.
            $Context.SafeOsPackage = $plan.SafeOsDynamicUpdate
            $Context.SetupPackage = $plan.SetupDynamicUpdate
        }
        finally {
            Write-Host '    unmounting and saving'
            Dismount-WindowsImage -Path $mount -Save -ErrorAction Stop | Out-Null
        }

        Write-Host '    exporting updated image'
        Export-WindowsImage -SourceImagePath $source -SourceIndex 1 `
            -DestinationImagePath $destination -CompressionType Fast -ErrorAction Stop | Out-Null

        Add-SizeSample -Report $Context.Report -Label 'after-updates' `
            -Bytes (Get-Item -LiteralPath $destination).Length
    }
}

Export-ModuleMember -Function @(
    'New-ApplyUpdatesStage',
    'Get-UpdatePackageRecord',
    'Get-PackageRoleFromFileName',
    'Get-PackageIdentityPart',
    'New-LcuStagingFolder'
)
