#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\StageRunner.psm1') -Force

    function New-TempFile {
        param([string] $Root, [string] $Name, [string] $Content = 'x')
        $p = Join-Path $Root $Name
        $dir = Split-Path -Parent $p
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -LiteralPath $p -Value $Content -Encoding UTF8
        return $p
    }
}

Describe 'Get-StageInputHash' {

    It 'is stable across calls for identical content' {
        $f = New-TempFile -Root $TestDrive -Name 'a.txt' -Content 'hello'
        $inputs = @(@{ Kind = 'File'; Path = $f })

        Get-StageInputHash -Inputs $inputs | Should -Be (Get-StageInputHash -Inputs $inputs)
    }

    It 'changes when a file input changes content' {
        $f = New-TempFile -Root $TestDrive -Name 'b.txt' -Content 'one'
        $inputs = @(@{ Kind = 'File'; Path = $f })
        $before = Get-StageInputHash -Inputs $inputs

        Set-Content -LiteralPath $f -Value 'two' -Encoding UTF8

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }

    It 'is independent of the order the inputs are declared in' {
        $f1 = New-TempFile -Root $TestDrive -Name 'c1.txt' -Content '1'
        $f2 = New-TempFile -Root $TestDrive -Name 'c2.txt' -Content '2'

        $a = Get-StageInputHash -Inputs @(@{ Kind = 'File'; Path = $f1 }, @{ Kind = 'File'; Path = $f2 })
        $b = Get-StageInputHash -Inputs @(@{ Kind = 'File'; Path = $f2 }, @{ Kind = 'File'; Path = $f1 })

        $a | Should -Be $b
    }

    It 'changes when a declared value input changes' {
        $before = Get-StageInputHash -Inputs @(@{ Kind = 'Value'; Name = 'profile'; Value = 'safe' })
        $after = Get-StageInputHash -Inputs @(@{ Kind = 'Value'; Name = 'profile'; Value = 'aggressive' })

        $after | Should -Not -Be $before
    }

    It 'distinguishes a value moving between two names' {
        $a = Get-StageInputHash -Inputs @(@{ Kind = 'Value'; Name = 'x'; Value = 'v' }, @{ Kind = 'Value'; Name = 'y'; Value = '' })
        $b = Get-StageInputHash -Inputs @(@{ Kind = 'Value'; Name = 'x'; Value = '' }, @{ Kind = 'Value'; Name = 'y'; Value = 'v' })

        $a | Should -Not -Be $b
    }

    It 'reflects a file added to a declared directory' {
        $dir = Join-Path $TestDrive 'cat'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        New-TempFile -Root $dir -Name 'one.json' -Content '{}' | Out-Null
        $inputs = @(@{ Kind = 'Directory'; Path = $dir })
        $before = Get-StageInputHash -Inputs $inputs

        New-TempFile -Root $dir -Name 'two.json' -Content '{}' | Out-Null

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }

    It 'treats a missing file as a distinct state rather than throwing' {
        $inputs = @(@{ Kind = 'File'; Path = (Join-Path $TestDrive 'never-created.txt') })
        { Get-StageInputHash -Inputs $inputs } | Should -Not -Throw
    }

    It 'changes once a previously missing file appears' {
        $p = Join-Path $TestDrive 'late.txt'
        $inputs = @(@{ Kind = 'File'; Path = $p })
        $before = Get-StageInputHash -Inputs $inputs

        Set-Content -LiteralPath $p -Value 'now here' -Encoding UTF8

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }
}

Describe 'Get-StageInputHash with FileStamp' {

    # FileStamp exists because the real inputs are multi-gigabyte WIM and ISO files.
    # SHA256 over 8 GB on every run would cost more than the stage it is trying to skip,
    # so size and last-write time stand in for content, the way build systems normally do.

    It 'is stable while the file is untouched' {
        $f = New-TempFile -Root $TestDrive -Name 'stamp-stable.bin' -Content 'payload'
        $inputs = @(@{ Kind = 'FileStamp'; Path = $f })

        Get-StageInputHash -Inputs $inputs | Should -Be (Get-StageInputHash -Inputs $inputs)
    }

    It 'changes when the content length changes' {
        $f = New-TempFile -Root $TestDrive -Name 'stamp-size.bin' -Content 'short'
        $inputs = @(@{ Kind = 'FileStamp'; Path = $f })
        $before = Get-StageInputHash -Inputs $inputs

        Set-Content -LiteralPath $f -Value 'considerably longer content' -Encoding UTF8

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }

    It 'changes when only the last write time changes' {
        # A same-size rebuild of an image is a different image. The stamp has to notice.
        $f = New-TempFile -Root $TestDrive -Name 'stamp-time.bin' -Content 'same size'
        $inputs = @(@{ Kind = 'FileStamp'; Path = $f })
        $before = Get-StageInputHash -Inputs $inputs

        (Get-Item -LiteralPath $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddHours(-3)

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }

    It 'treats a missing file as a distinct state rather than throwing' {
        $inputs = @(@{ Kind = 'FileStamp'; Path = (Join-Path $TestDrive 'stamp-absent.bin') })

        { Get-StageInputHash -Inputs $inputs } | Should -Not -Throw
    }

    It 'changes once a previously missing file appears' {
        $p = Join-Path $TestDrive 'stamp-late.bin'
        $inputs = @(@{ Kind = 'FileStamp'; Path = $p })
        $before = Get-StageInputHash -Inputs $inputs

        Set-Content -LiteralPath $p -Value 'here now' -Encoding UTF8

        Get-StageInputHash -Inputs $inputs | Should -Not -Be $before
    }

    It 'is not interchangeable with a content hash of the same file' {
        # Declaring the wrong kind should not silently reuse the other kind's state.
        $f = New-TempFile -Root $TestDrive -Name 'stamp-vs-file.bin' -Content 'payload'

        $stamp = Get-StageInputHash -Inputs @(@{ Kind = 'FileStamp'; Path = $f })
        $content = Get-StageInputHash -Inputs @(@{ Kind = 'File'; Path = $f })

        $stamp | Should -Not -Be $content
    }

    It 'rejects an unknown kind by name, so a typo is not silently ignored' {
        { Get-StageInputHash -Inputs @(@{ Kind = 'FileStomp'; Path = 'x' }) } |
            Should -Throw -ExpectedMessage '*FileStomp*'
    }
}

Describe 'Invoke-StagePipeline' {

    # Stage actions take everything they need from $Context rather than from a closure.
    # Closures here would be rebound to a fresh module scope and silently lose the
    # captured variables, and passing through $Context is the mechanism real stages use.

    BeforeEach {
        $script:StateDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
        $script:Ran = New-Object System.Collections.Generic.List[string]
    }

    It 'runs every stage on a clean state directory' {
        $out1 = Join-Path $script:StateDir 'o1'
        $ctx = @{ Ran = $script:Ran; Out1 = $out1 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($out1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.Out1 -Value 'done'
            }
        )

        $r = Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir

        $script:Ran -join ',' | Should -Be 's1'
        ($r | Where-Object Id -eq 's1').Status | Should -Be 'ran'
    }

    It 'skips a stage whose inputs are unchanged and whose outputs still exist' {
        $out1 = Join-Path $script:StateDir 'o1'
        $ctx = @{ Ran = $script:Ran; Out1 = $out1 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($out1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.Out1 -Value 'done'
            }
        )

        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null
        $script:Ran.Clear()
        $r = Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir

        $script:Ran.Count | Should -Be 0
        ($r | Where-Object Id -eq 's1').Status | Should -Be 'skipped'
    }

    It 're-runs a stage when a declared input changed' {
        $f = Join-Path $TestDrive 'input.txt'
        Set-Content -LiteralPath $f -Value 'v1' -Encoding UTF8
        $out1 = Join-Path $script:StateDir 'o1'
        $ctx = @{ Ran = $script:Ran; Out1 = $out1 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @(@{ Kind = 'File'; Path = $f }) -Outputs @($out1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.Out1 -Value 'done'
            }
        )

        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null
        Set-Content -LiteralPath $f -Value 'v2' -Encoding UTF8
        $script:Ran.Clear()
        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null

        $script:Ran -join ',' | Should -Be 's1'
    }

    It 're-runs a stage whose output was deleted even though its inputs are unchanged' {
        $out1 = Join-Path $script:StateDir 'o1'
        $ctx = @{ Ran = $script:Ran; Out1 = $out1 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($out1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.Out1 -Value 'done'
            }
        )

        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null
        Remove-Item -LiteralPath $out1 -Force
        $script:Ran.Clear()
        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null

        $script:Ran -join ',' | Should -Be 's1'
    }

    It 'forces every later stage to run once an earlier one has run' {
        # A downstream stage may consume an upstream artifact it did not declare.
        # Skipping it after its predecessor re-ran would silently ship stale output.
        $o1 = Join-Path $script:StateDir 'o1'
        $o2 = Join-Path $script:StateDir 'o2'
        $f = Join-Path $TestDrive 'trigger.txt'
        Set-Content -LiteralPath $f -Value 'v1' -Encoding UTF8
        $ctx = @{ Ran = $script:Ran; O1 = $o1; O2 = $o2 }

        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @(@{ Kind = 'File'; Path = $f }) -Outputs @($o1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.O1 -Value 'a'
            }
            New-BuildStage -Id 's2' -Name 'Two' -Inputs @() -Outputs @($o2) -Action {
                param($Context)
                $Context.Ran.Add('s2'); Set-Content -LiteralPath $Context.O2 -Value 'b'
            }
        )

        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null
        Set-Content -LiteralPath $f -Value 'v2' -Encoding UTF8
        $script:Ran.Clear()
        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null

        $script:Ran -join ',' | Should -Be 's1,s2'
    }

    It 'runs everything when resume is disabled' {
        $out1 = Join-Path $script:StateDir 'o1'
        $ctx = @{ Ran = $script:Ran; Out1 = $out1 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($out1) -Action {
                param($Context)
                $Context.Ran.Add('s1'); Set-Content -LiteralPath $Context.Out1 -Value 'done'
            }
        )

        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir | Out-Null
        $script:Ran.Clear()
        Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir -Resume:$false | Out-Null

        $script:Ran -join ',' | Should -Be 's1'
    }

    It 'stops at a failing stage and does not run later stages' {
        $o2 = Join-Path $script:StateDir 'o2'
        $ctx = @{ Ran = $script:Ran; O2 = $o2 }
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @() -Action {
                param($Context)
                $Context.Ran.Add('s1'); throw 'boom'
            }
            New-BuildStage -Id 's2' -Name 'Two' -Inputs @() -Outputs @($o2) -Action {
                param($Context)
                $Context.Ran.Add('s2'); Set-Content -LiteralPath $Context.O2 -Value 'b'
            }
        )

        { Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir } |
            Should -Throw -ExpectedMessage '*One*'

        $script:Ran -join ',' | Should -Be 's1'
    }

    It 'writes no completion state for a failed stage, so the next run retries it' {
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @() -Action { throw 'boom' }
        )

        { Invoke-StagePipeline -Stages $stages -Context @{} -StateDirectory $script:StateDir } | Should -Throw

        Test-Path (Join-Path $script:StateDir 's1.json') | Should -BeFalse
    }

    It 'fails a stage that returns without producing its declared output' {
        $missing = Join-Path $script:StateDir 'never-written'
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($missing) -Action { }
        )

        { Invoke-StagePipeline -Stages $stages -Context @{} -StateDirectory $script:StateDir } |
            Should -Throw -ExpectedMessage '*never-written*'
    }

    It 'passes the context object through to the stage action' {
        $seen = Join-Path $script:StateDir 'seen.txt'
        $stages = @(
            New-BuildStage -Id 's1' -Name 'One' -Inputs @() -Outputs @($seen) -Action {
                param($Context)
                Set-Content -LiteralPath $Context.Seen -Value $Context.Marker
            }
        )

        Invoke-StagePipeline -Stages $stages -Context @{ Marker = 'hello-context'; Seen = $seen } -StateDirectory $script:StateDir | Out-Null

        (Get-Content -LiteralPath $seen -Raw).Trim() | Should -Be 'hello-context'
    }

    It 'rejects duplicate stage ids before running anything' {
        $ctx = @{ Ran = $script:Ran }
        $stages = @(
            New-BuildStage -Id 'dup' -Name 'One' -Inputs @() -Outputs @() -Action { param($Context) $Context.Ran.Add('one') }
            New-BuildStage -Id 'dup' -Name 'Two' -Inputs @() -Outputs @() -Action { param($Context) $Context.Ran.Add('two') }
        )

        { Invoke-StagePipeline -Stages $stages -Context $ctx -StateDirectory $script:StateDir } |
            Should -Throw -ExpectedMessage '*dup*'

        $script:Ran.Count | Should -Be 0
    }
}
