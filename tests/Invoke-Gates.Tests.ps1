Describe 'Invoke-Gates exit codes' {
    BeforeAll {
        $shellName = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' }
            elseif ($IsWindows) { 'pwsh.exe' }
            else { 'pwsh' }
        $shell = Join-Path $PSHOME $shellName
        $wrapper = Join-Path $PSScriptRoot 'Invoke-Gates.ps1'
    }

    BeforeEach {
        # The checkout's parent may be named work. Only generated directories
        # under the checkout should be excluded from the parse gate.
        $root = Join-Path $TestDrive ('work/project-' + [guid]::NewGuid().ToString('N'))
        $suite = Join-Path $root 'tests'
        New-Item -ItemType Directory -Path $suite -Force | Out-Null
        $gateScript = Join-Path $suite 'Invoke-Gates.ps1'
        Copy-Item -LiteralPath $wrapper -Destination $gateScript
    }

    It 'reports <name> correctly' -ForEach @(
        @{ name = 'a passing suite'; passing = $true; discoveryError = $false; expected = 0 }
        @{ name = 'zero executed tests'; passing = $false; discoveryError = $false; expected = 1 }
        @{ name = 'a discovery error alongside a passing test'; passing = $true; discoveryError = $true; expected = 1 }
    ) {
        if ($passing) {
            Set-Content -LiteralPath (Join-Path $suite 'Pass.Tests.ps1') -Value "Describe 'Control' { It 'runs' { 1 | Should -Be 1 } }"
        }
        if ($discoveryError) {
            Set-Content -LiteralPath (Join-Path $suite 'Broken.Tests.ps1') -Value "BeforeDiscovery { throw 'intentional discovery error' }"
        }
        if (-not $passing) {
            Set-Content -LiteralPath (Join-Path $suite 'Empty.Tests.ps1') -Value "Describe 'No tests' {}"
        }
        $output = & $shell -NoProfile -NonInteractive -File $gateScript -Gate Test | Out-String
        $LASTEXITCODE | Should -Be $expected -Because $output
        if ($passing) { $output | Should -Match 'Control' }
        if ($discoveryError) { $output | Should -Match 'intentional discovery error' }
    }

    It 'parses nested project source but not generated work files' -Skip:($PSVersionTable.PSEdition -ne 'Desktop') {
        $work = Join-Path $root 'work'
        New-Item -ItemType Directory -Path $work | Out-Null
        Set-Content -LiteralPath (Join-Path $work 'Ignore.ps1') -Value 'if ('
        & $shell -NoProfile -NonInteractive -File $gateScript -Gate Parse | Out-Null
        $LASTEXITCODE | Should -Be 0
        Set-Content -LiteralPath (Join-Path $root 'Source.ps1') -Value 'if ('
        & $shell -NoProfile -NonInteractive -File $gateScript -Gate Parse | Out-Null
        $LASTEXITCODE | Should -Be 1
    }
}
