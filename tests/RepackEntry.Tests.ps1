BeforeAll {
    $script:Entry = Join-Path (Split-Path -Parent $PSScriptRoot) 'Build-Iso.ps1'
    $script:Shell = (Get-Process -Id $PID).Path

    function Invoke-RepackEntry {
        param([string] $Directory, [string] $Flags)
        $cwd = $Directory.Replace("'", "''")
        $entry = $script:Entry.Replace("'", "''")
        # Change the PowerShell location in the child, not its process working directory.
        $command = '$ErrorActionPreference = "Stop"; ' +
            "Set-Location -LiteralPath '$cwd'; & '$entry' -Config 'config.json' $Flags 6>&1; exit " + '$LASTEXITCODE'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        # Windows PowerShell turns child stderr into an ErrorRecord. Capture it
        # here and assert the exit code and message, even when the caller uses Stop.
        $ErrorActionPreference = 'Continue'
        $output = & $script:Shell -NoProfile -NoLogo -NonInteractive -EncodedCommand $encoded 2>&1
        $code = $LASTEXITCODE
        return [pscustomobject]@{ Code = $code; Text = ($output | Out-String) }
    }

    function Save-RepackFixture {
        $script:C | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $script:Dir 'config.json') -Encoding UTF8
    }
}

Describe 'Build-Iso entry-point guards' {
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -Path $script:Dir -ItemType Directory | Out-Null
        $script:Source = Join-Path $script:Dir 'source.iso'
        Set-Content -LiteralPath $script:Source -Value 'Synthetic ISO bytes. Must not be mounted.'
        $script:Hash = (Get-FileHash -LiteralPath $script:Source -Algorithm SHA256).Hash
        $adk = Join-Path $script:Dir 'fixture adk'
        New-Item -Path $adk -ItemType Directory | Out-Null
        # Resolve a tool's path, but it must never be executed during a preview.
        Set-Content -LiteralPath (Join-Path $adk 'oscdimg.exe') -Value 'Not an executable.'
        $script:C = @{
            source = @{ isoPath = 'source.iso'; sha256 = $script:Hash }
            output = @{ directory = 'out'; isoName = 'verified.iso'; volumeLabel = 'FIXTURE' }
            editions = @{ keep = @('unused') }
            catalog = @{ profile = 'safe' }
            build = @{ workDirectory = 'work'; minimumFreeGb = 1; adkPath = 'fixture adk' }
        }
        Save-RepackFixture
    }

    It 'previews the actual config-relative paths from a different starting directory' {
        $r = Invoke-RepackEntry -Directory $script:Dir -Flags '-RepackOnly -PreflightOnly'
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'Repack preflight complete'
        $r.Text | Should -Match 'Not applied in RepackOnly'
        Test-Path -LiteralPath (Join-Path $script:Dir 'work') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Dir 'out') | Should -BeFalse
    }

    It 'refuses the legacy custom build before creating paths' {
        $r = Invoke-RepackEntry -Directory $script:Dir -Flags ''
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Custom builds are paused'
        Test-Path -LiteralPath (Join-Path $script:Dir 'work') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Dir 'out') | Should -BeFalse
    }

    It 'refuses source-output collision during preview' {
        $script:C.output.directory = '.'
        $script:C.output.isoName = 'source.iso'
        Save-RepackFixture
        $r = Invoke-RepackEntry -Directory $script:Dir -Flags '-RepackOnly -PreflightOnly'
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'output ISO cannot be the source'
        (Get-FileHash -LiteralPath $script:Source -Algorithm SHA256).Hash | Should -Be $script:Hash
    }

    It 'refuses changed source bytes without creating directories' {
        Add-Content -LiteralPath $script:Source -Value 'changed'
        $r = Invoke-RepackEntry -Directory $script:Dir -Flags '-RepackOnly -PreflightOnly'
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'SHA256 does not match'
        Test-Path -LiteralPath (Join-Path $script:Dir 'work') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Dir 'out') | Should -BeFalse
    }
}
