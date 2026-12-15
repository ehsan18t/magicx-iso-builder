BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $root 'src\Lib\BuildConfig.psm1') -DisableNameChecking
    Import-Module (Join-Path $root 'src\Lib\ConfigPreview.psm1') -DisableNameChecking

    function Read-FixtureConfig {
        param([string] $Path, [Collections.Generic.List[string]] $DefaultedKeys)
        Import-BuildConfig -Path $Path -SchemaPath (Join-Path $root 'schema\config.schema.json') `
            -DefaultedKeys $DefaultedKeys
    }
}

Describe 'Custom preview does not verify or apply a setting' {
    BeforeEach {
        $cfg = Get-BuildConfigDefault
        $cfg.editions = @{ keep = @('Windows 11 Pro') }
        $entries = @(
            @{ id = 'allowed'; type = 'appx'; tier = 'safe'; phase = 'offline' }
            @{ id = 'other'; type = 'appx'; tier = 'moderate'; phase = 'offline' }
        )
        $profile = [pscustomobject]@{ Name = 'test'; Tiers = @('safe'); Include = @(); Exclude = @() }
    }

    It 'distinguishes planned, skipped, unchecked and not applied' {
        $cfg.unattend.localAccount.password = 'fixture-secret-must-not-be-reported'
        $cfg.catalog.include = @('other')
        $cfg.catalog.exclude = @('allowed')
        $r = New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile -DefaultsUsed @('build.resume')
        $r.ImageApplicability | Should -Be 'unchecked'
        $r.Execution | Should -Be 'unavailable'
        $r.Applied | Should -Be 0
        $r.Verified | Should -Be 0
        $r.Catalog.Decisions[0].Status | Should -Be 'skipped'
        $r.Catalog.Decisions[1].Status | Should -Be 'planned'
        $r.Catalog.Decisions[1].Applied | Should -BeFalse
        $r.DefaultsUsed | Should -Contain 'build.resume'
        ($r | ConvertTo-Json -Depth 10) | Should -Not -Match 'fixture-secret'
    }

    It 'preserves disabled and unavailable choices without reporting them as planned' {
        $cfg.postInstall.enabled = $false
        $cfg.cleanup.resetBase = $false
        $cfg.packaging.splitOverGb = $null
        $entries[0].phase = 'postinstall'
        $entries[1].type = 'feature'
        $cfg.catalog.include = @('other')
        $r = New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile
        $r.Catalog.Decisions[0].Status | Should -Be 'skipped'
        $r.Catalog.Decisions[1].Status | Should -Be 'unavailable'
        $r.Catalog.Decisions[1].SelectedByConfig | Should -BeTrue
        $r.Catalog.Planned | Should -Be 0
        ($r.Options | Where-Object Group -eq 'setup').Requested.PostInstall | Should -BeFalse
        ($r.Options | Where-Object Group -eq 'cleanup').Requested.ResetBase | Should -BeFalse
        ($r.Options | Where-Object Group -eq 'packaging').Requested.SplitOverGb | Should -BeNullOrEmpty
    }

    It 'does not silently select a tier when the profile explicitly requests none' {
        $profile.Tiers = @()
        $r = New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile
        $r.Catalog.Selected | Should -Be 0
        $r.Catalog.Skipped | Should -Be 2
    }

    It 'rejects a confusing edition selector before any media work' {
        $cfg.editions.keep = @('*', 'Windows 11 Pro')
        { New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile } |
            Should -Throw '*on its own*'
    }

    It 'rejects <what> instead of ignoring a conflicting request' -ForEach @(
        @{ what = 'cleanup mismatch'; section = 'cleanup'; key = 'startComponentCleanup'; value = $false; match = '*resetBase requires*' }
        @{ what = 'ESD plus SWM'; section = 'packaging'; key = 'mode'; value = 'esd'; match = '*ESD output cannot be split*' }
    ) {
        $cfg[$section][$key] = $value
        { New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile } |
            Should -Throw $match
    }

    It 'rejects an enabled unattend without the required account instead of generating an incomplete file' {
        $cfg.unattend.localAccount = $null
        { New-CustomConfigPreview -Settings $cfg -Entries $entries -CatalogProfile $profile } |
            Should -Throw '*named local account*'
    }
}

Describe 'Config origin and profile validation' {
    It 'records inherited keys without marking explicit false or null as defaults' {
        $file = Join-Path $TestDrive 'origin.json'
        '{"source":{"isoPath":"in.iso","sha256":null},"output":{"directory":"out"},"editions":{"keep":["Pro"]},"catalog":{"profile":"demo"},"build":{"resume":false}}' |
            Set-Content -LiteralPath $file
        $used = [Collections.Generic.List[string]]::new()
        $c = Read-FixtureConfig -Path $file -DefaultedKeys $used
        $c['build']['resume'] | Should -BeFalse
        $used | Should -Contain 'build.workDirectory'
        $used | Should -Contain 'languages'
        $used | Should -Not -Contain 'source.sha256'
        $used | Should -Not -Contain 'build.resume'
    }

    It 'rejects profile path components and string instead of array' {
        $file = Join-Path $TestDrive 'bad.json'
        '{"tiers":"safe"}' | Set-Content -LiteralPath $file
        { Import-CatalogProfile -ProfilesDirectory $TestDrive -Name '../bad' } | Should -Throw '*file stem*'
        { Import-CatalogProfile -ProfilesDirectory $TestDrive -Name 'bad' } | Should -Throw '*tiers must be an array*'
    }
}
