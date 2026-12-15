<#
.SYNOPSIS
    The build report: what every catalog entry did, what the image weighed at each step,
    and whether the post-build assertions held.

.DESCRIPTION
    A version-agnostic builder cannot fail just because a catalog entry has nothing to act
    on, so "did nothing" has to be a recorded outcome rather than silence. The report is how
    a run that exits 0 still tells you that forty entries were skipped because they do not
    apply to this Windows release, and which three genuinely failed.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -DisableNameChecking

$script:EntryStatuses = @('applied', 'skipped-not-applicable', 'failed')

function New-BuildReport {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [string] $SourceIso)

    return [pscustomobject]@{
        SourceIso   = $SourceIso
        StartedUtc  = (Get-Date).ToUniversalTime().ToString('o')
        FinishedUtc = $null
        ImageBuild  = 0
        Editions    = @()
        Entries     = New-Object System.Collections.Generic.List[object]
        SizeSamples = New-Object System.Collections.Generic.List[object]
        Assertions  = New-Object System.Collections.Generic.List[object]
    }
}

function Set-ReportImageInfo {
    <#
    .SYNOPSIS
        Records what the builder detected in the source image, rather than what config claimed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [int] $Build,
        [AllowEmptyCollection()] [string[]] $Editions = @()
    )

    $Report.ImageBuild = $Build
    $Report.Editions = @($Editions)
}

function Add-EntryOutcome {
    <#
    .SYNOPSIS
        Records what one catalog entry did.

    .PARAMETER Status
        applied                 the change was made
        skipped-not-applicable  the target does not exist in this image, which is normal
        failed                  the target exists and the change did not take
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Type,
        [Parameter(Mandatory)] [ValidateSet('applied', 'skipped-not-applicable', 'failed')] [string] $Status,
        [string] $Detail = '',
        [string] $Edition = ''
    )

    # The same id legitimately appears more than once when several editions are serviced.
    $Report.Entries.Add([pscustomobject]@{
            Id      = $Id
            Type    = $Type
            Status  = $Status
            Detail  = $Detail
            Edition = $Edition
        })
}

function Get-ReportSummary {
    <#
    .SYNOPSIS
        Entry counts by status, with every known status present even at zero.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] $Report)

    $summary = @{}
    foreach ($s in $script:EntryStatuses) { $summary[$s] = 0 }

    foreach ($e in $Report.Entries) {
        $summary[$e.Status] = [int]$summary[$e.Status] + 1
    }

    return $summary
}

function Add-SizeSample {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [long] $Bytes
    )

    $Report.SizeSamples.Add([pscustomobject]@{ Label = $Label; Bytes = $Bytes })
}

function Get-SizeAccounting {
    <#
    .SYNOPSIS
        Size samples with the change each step made and the running reduction.

    .DESCRIPTION
        This is what attributes the saving to edition trim, removals and ResetBase
        separately, rather than reporting one number nobody can act on.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)] $Report)

    # ToArray(), not @(): the array subexpression operator throws ArgumentException on a
    # generic List on some hosts. See "Codebase conventions" in PLAN.md.
    $samples = $Report.SizeSamples.ToArray()
    if ($samples.Count -eq 0) { return @() }

    $first = [long]$samples[0].Bytes
    $out = New-Object System.Collections.Generic.List[object]

    for ($i = 0; $i -lt $samples.Count; $i++) {
        $bytes = [long]$samples[$i].Bytes
        $delta = if ($i -eq 0) { [long]0 } else { $bytes - [long]$samples[$i - 1].Bytes }

        $percent = if ($first -eq 0) { 0 } else {
            [Math]::Round((($first - $bytes) / [double]$first) * 100, 2)
        }

        $out.Add([pscustomobject]@{
                Label                  = $samples[$i].Label
                Bytes                  = $bytes
                DeltaBytes             = $delta
                TotalReductionPercent  = $percent
            })
    }

    return $out.ToArray()
}

function Add-ReportAssertion {
    <#
    .SYNOPSIS
        Records one post-build check: what was expected in the exported image, and what was there.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Description,
        [AllowNull()] [AllowEmptyString()] [string] $Expected,
        [AllowNull()] [AllowEmptyString()] [string] $Actual,
        [Parameter(Mandatory)] [bool] $Passed
    )

    $Report.Assertions.Add([pscustomobject]@{
            Id          = $Id
            Description = $Description
            Expected    = $Expected
            Actual      = $Actual
            Passed      = $Passed
        })
}

function Get-FailedAssertion {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)] $Report)

    return @($Report.Assertions | Where-Object { -not $_.Passed })
}

function Test-ReportHasFailure {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Report)

    foreach ($e in $Report.Entries) {
        if ($e.Status -eq 'failed') { return $true }
    }
    foreach ($a in $Report.Assertions) {
        if (-not $a.Passed) { return $true }
    }
    return $false
}

function Save-BuildReport {
    <#
    .SYNOPSIS
        Writes the report as JSON, stamping the finish time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string] $Path
    )

    $Report.FinishedUtc = (Get-Date).ToUniversalTime().ToString('o')

    $document = [ordered]@{
        sourceIso   = $Report.SourceIso
        startedUtc  = $Report.StartedUtc
        finishedUtc = $Report.FinishedUtc
        imageBuild  = $Report.ImageBuild
        editions    = @($Report.Editions)
        summary     = Get-ReportSummary -Report $Report
        entries     = @($Report.Entries | ForEach-Object {
                [ordered]@{
                    id      = $_.Id
                    type    = $_.Type
                    status  = $_.Status
                    detail  = $_.Detail
                    edition = $_.Edition
                }
            })
        sizeSamples = @(Get-SizeAccounting -Report $Report | ForEach-Object {
                [ordered]@{
                    label                 = $_.Label
                    bytes                 = $_.Bytes
                    deltaBytes            = $_.DeltaBytes
                    totalReductionPercent = $_.TotalReductionPercent
                }
            })
        assertions  = @($Report.Assertions | ForEach-Object {
                [ordered]@{
                    id          = $_.Id
                    description = $_.Description
                    expected    = $_.Expected
                    actual      = $_.Actual
                    passed      = $_.Passed
                }
            })
    }

    Write-JsonFile -Path $Path -InputObject $document -Depth 20
}

Export-ModuleMember -Function @(
    'New-BuildReport',
    'Set-ReportImageInfo',
    'Add-EntryOutcome',
    'Get-ReportSummary',
    'Add-SizeSample',
    'Get-SizeAccounting',
    'Add-ReportAssertion',
    'Get-FailedAssertion',
    'Test-ReportHasFailure',
    'Save-BuildReport'
)
