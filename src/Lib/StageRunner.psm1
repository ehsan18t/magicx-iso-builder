<#
.SYNOPSIS
    Resumable stage pipeline.

.DESCRIPTION
    A build is 40 to 60 minutes and its catalog is edited far more often than its source
    ISO, so the pipeline records what each stage consumed and skips stages whose inputs
    have not moved and whose outputs still exist.

    Two rules keep resume honest:

    1. A stage boundary only exists where a durable artifact does. A DISM mount does not
       survive a crash, so mount-spanning work belongs inside one stage that exports its
       result before returning.
    2. Once any stage runs, every later stage runs. A downstream stage may consume an
       upstream artifact it never declared, and skipping it after its predecessor re-ran
       would ship stale output with no error.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -DisableNameChecking

function New-BuildStage {
    <#
    .SYNOPSIS
        Describes one stage: what it consumes, what it must produce, and what it does.

    .PARAMETER Inputs
        Descriptors, each a hashtable:
            @{ Kind = 'File';      Path  = '<path>' }
            @{ Kind = 'Directory'; Path  = '<path>' }
            @{ Kind = 'Value';     Name  = '<name>'; Value = <any> }
        Anything that should force a re-run when it changes must be declared here.

    .PARAMETER Outputs
        Paths the stage must have produced when it returns. Checked after the action runs,
        and checked again on later runs to decide whether the stage can be skipped.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Name,
        [object[]] $Inputs = @(),
        [string[]] $Outputs = @(),
        [Parameter(Mandatory)] [scriptblock] $Action
    )

    return [pscustomobject]@{
        Id      = $Id
        Name    = $Name
        Inputs  = @($Inputs)
        Outputs = @($Outputs)
        Action  = $Action
    }
}

function Get-StringSha256 {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-FileFingerprint {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Path)

    # A missing file is a state, not an error: a stage may legitimately declare an input
    # that an earlier stage has not produced yet, and the hash must change when it appears.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'MISSING' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-FileStampFingerprint {
    <#
    .SYNOPSIS
        Size and last-write time in place of a content hash.

    .DESCRIPTION
        For the multi-gigabyte inputs in this build, an ISO and the intermediate WIMs,
        SHA256 over the whole file on every run would cost more than the stage it exists to
        skip. Size plus last-write time is what build systems normally use, and it catches
        every way these files actually change: they are produced wholesale by DISM or copied
        from source media, never edited in place.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'MISSING' }

    $item = Get-Item -LiteralPath $Path
    return ('{0}|{1}' -f $item.Length, $item.LastWriteTimeUtc.Ticks)
}

function Get-DirectoryFingerprint {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return 'MISSING' }

    $root = (Resolve-Path -LiteralPath $Path).ProviderPath.TrimEnd('\')
    $parts = New-Object System.Collections.Generic.List[string]

    foreach ($file in (Get-ChildItem -LiteralPath $root -Recurse -File -Force | Sort-Object FullName)) {
        $relative = $file.FullName.Substring($root.Length).TrimStart('\')
        $parts.Add("$relative|$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant())")
    }

    return Get-StringSha256 -Text ($parts -join "`n")
}

function Get-StageInputHash {
    <#
    .SYNOPSIS
        A stable hash over a stage's declared inputs.

    .DESCRIPTION
        Order-independent, because the order inputs happen to be declared in is not part of
        what the stage consumes. Descriptor names are part of the hash, so moving a value
        between two declared names changes it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object[]] $Inputs = @())

    $parts = New-Object System.Collections.Generic.List[string]

    foreach ($descriptor in @($Inputs)) {
        if ($null -eq $descriptor) { continue }
        if ($descriptor -isnot [System.Collections.IDictionary]) {
            throw "Stage input descriptors must be hashtables; got [$($descriptor.GetType().Name)]."
        }
        if (-not $descriptor.Contains('Kind')) {
            throw "Stage input descriptor is missing its Kind key."
        }

        switch ($descriptor['Kind']) {
            'File' {
                $p = [string]$descriptor['Path']
                $parts.Add("File|$($p.ToLowerInvariant())|$(Get-FileFingerprint -Path $p)")
            }
            'FileStamp' {
                $p = [string]$descriptor['Path']
                $parts.Add("FileStamp|$($p.ToLowerInvariant())|$(Get-FileStampFingerprint -Path $p)")
            }
            'Directory' {
                $p = [string]$descriptor['Path']
                $parts.Add("Directory|$($p.ToLowerInvariant())|$(Get-DirectoryFingerprint -Path $p)")
            }
            'Value' {
                $name = [string]$descriptor['Name']
                $rendered = if ($null -eq $descriptor['Value']) { 'null' } else {
                    ConvertTo-Json -InputObject $descriptor['Value'] -Depth 20 -Compress
                }
                $parts.Add("Value|$name|$rendered")
            }
            default {
                throw "Unknown stage input Kind '$($descriptor['Kind'])'. Expected File, FileStamp, Directory or Value."
            }
        }
    }

    return Get-StringSha256 -Text (($parts | Sort-Object) -join "`n")
}

function Test-StageOutputPresent {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string[]] $Outputs = @())

    foreach ($o in @($Outputs)) {
        if (-not (Test-Path -LiteralPath $o)) { return $false }
    }
    return $true
}

function Invoke-StagePipeline {
    <#
    .SYNOPSIS
        Runs stages in order, skipping those whose inputs and outputs are both unchanged.

    .PARAMETER Resume
        Defaults to true. Pass -Resume:$false to force every stage to run.

    .OUTPUTS
        One record per stage: Id, Name, Status (ran | skipped), DurationSeconds.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [object[]] $Stages,
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [string] $StateDirectory,
        [bool] $Resume = $true
    )

    # Checked before anything runs: a duplicate id means two stages share one state file,
    # so the second would silently inherit the first's completion record.
    $duplicates = @($Stages | Group-Object -Property Id | Where-Object { $_.Count -gt 1 })
    if ($duplicates.Count -gt 0) {
        throw "Duplicate stage id(s): $(($duplicates | ForEach-Object { $_.Name }) -join ', ')"
    }

    if (-not (Test-Path -LiteralPath $StateDirectory)) {
        New-Item -ItemType Directory -Path $StateDirectory -Force | Out-Null
    }

    $results = New-Object System.Collections.Generic.List[object]
    $downstreamMustRun = -not $Resume

    foreach ($stage in $Stages) {
        $inputHash = Get-StageInputHash -Inputs $stage.Inputs
        $statePath = Join-Path $StateDirectory "$($stage.Id).json"

        if (-not $downstreamMustRun -and (Test-Path -LiteralPath $statePath)) {
            $state = Read-JsonFile -Path $statePath
            if ($state['inputHash'] -eq $inputHash -and (Test-StageOutputPresent -Outputs $stage.Outputs)) {
                Write-Host ("  [skip] {0}  {1}" -f $stage.Id, $stage.Name)
                $results.Add([pscustomobject]@{
                        Id              = $stage.Id
                        Name            = $stage.Name
                        Status          = 'skipped'
                        DurationSeconds = 0
                    })
                continue
            }
        }

        # From here on every later stage must run too, whatever its own hash says.
        $downstreamMustRun = $true

        Write-Host ("  [run ] {0}  {1}" -f $stage.Id, $stage.Name)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            & $stage.Action $Context
        }
        catch {
            throw "Stage '$($stage.Name)' ($($stage.Id)) failed: $($_.Exception.Message)"
        }
        $sw.Stop()

        foreach ($o in @($stage.Outputs)) {
            if (-not (Test-Path -LiteralPath $o)) {
                throw "Stage '$($stage.Name)' ($($stage.Id)) completed without producing its declared output: $o"
            }
        }

        # Written only after the action succeeded and its outputs exist, so a failed stage
        # leaves no completion record and the next run retries it.
        Write-JsonFile -Path $statePath -InputObject ([ordered]@{
                id           = $stage.Id
                name         = $stage.Name
                inputHash    = $inputHash
                completedUtc = (Get-Date).ToUniversalTime().ToString('o')
                outputs      = @($stage.Outputs)
            })

        $results.Add([pscustomobject]@{
                Id              = $stage.Id
                Name            = $stage.Name
                Status          = 'ran'
                DurationSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
            })
    }

    return $results.ToArray()
}

Export-ModuleMember -Function @(
    'New-BuildStage',
    'Get-StageInputHash',
    'Invoke-StagePipeline',
    'Test-StageOutputPresent',
    'Get-StringSha256',
    'Get-FileFingerprint',
    'Get-FileStampFingerprint',
    'Get-DirectoryFingerprint'
)
