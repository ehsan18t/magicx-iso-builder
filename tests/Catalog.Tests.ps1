#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Catalog.psm1') -Force
    $script:SchemaPath = Join-Path $script:ModuleRoot 'schema\catalog.schema.json'

    function New-CatalogFile {
        param([string] $Directory, [string] $Name, [object[]] $Entries)
        if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
        $doc = @{ entries = $Entries }
        $path = Join-Path $Directory $Name
        Set-Content -LiteralPath $path -Value (ConvertTo-Json -InputObject $doc -Depth 20) -Encoding UTF8
        return $path
    }

    function New-RegEntry {
        param(
            [string] $Id,
            [string] $Tier = 'safe',
            [string] $Phase = 'offline',
            $MinBuild = $null,
            $MaxBuild = $null,
            [string[]] $Editions = @('*')
        )
        return @{
            id      = $Id
            type    = 'registry'
            phase   = $Phase
            tier    = $Tier
            reason  = "Test entry $Id, present only to exercise the loader."
            applies = @{ minBuild = $MinBuild; maxBuild = $MaxBuild; editions = $Editions }
            hive    = 'SOFTWARE'
            key     = 'Policies\Microsoft\Test'
            value   = 'Sample'
            kind    = 'dword'
            data    = 1
        }
    }

    function New-ServiceEntry {
        param([string] $Id, [string] $Name, [int] $Start = 4, [string] $Tier = 'moderate')
        return @{
            id      = $Id
            type    = 'service'
            phase   = 'offline'
            tier    = $Tier
            reason  = "Test service entry $Id, present only to exercise the loader."
            applies = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            name    = $Name
            start   = $Start
        }
    }
}

Describe 'Import-Catalog' {

    It 'loads entries from every json file in the directory' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'registry.json' -Entries @((New-RegEntry -Id 'reg-one')) | Out-Null
        New-CatalogFile -Directory $dir -Name 'services.json' -Entries @((New-ServiceEntry -Id 'svc-one' -Name 'Fax')) | Out-Null

        $entries = @(Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath)

        $entries.Count | Should -Be 2
        ($entries.id | Sort-Object) -join ',' | Should -Be 'reg-one,svc-one'
    }

    It 'records which file each entry came from' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'registry.json' -Entries @((New-RegEntry -Id 'reg-one')) | Out-Null

        $entries = @(Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath)

        $entries[0].SourceFile | Should -BeLike '*registry.json'
    }

    It 'throws naming the file and the entry when an entry fails schema validation' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-RegEntry -Id 'reg-bad'
        $bad.Remove('kind')
        New-CatalogFile -Directory $dir -Name 'registry.json' -Entries @($bad) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*registry.json*'
    }

    It 'rejects an entry carrying a misspelled property' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $typo = New-RegEntry -Id 'reg-typo'
        $typo['hvie'] = 'SOFTWARE'
        New-CatalogFile -Directory $dir -Name 'registry.json' -Entries @($typo) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } | Should -Throw
    }

    It 'throws naming the duplicated id when two entries share one' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'a.json' -Entries @((New-RegEntry -Id 'reg-dupe')) | Out-Null
        New-CatalogFile -Directory $dir -Name 'b.json' -Entries @((New-RegEntry -Id 'reg-dupe')) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*reg-dupe*'
    }

    It 'throws naming the service when an entry targets a protected one' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'services.json' -Entries @(
            (New-ServiceEntry -Id 'svc-kill-trustedinstaller' -Name 'TrustedInstaller' -Start 4)
        ) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*TrustedInstaller*'
    }

    It 'protects services case-insensitively' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'services.json' -Entries @(
            (New-ServiceEntry -Id 'svc-lower' -Name 'trustedinstaller' -Start 4)
        ) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } | Should -Throw
    }

    It 'allows a service entry that targets an unprotected service' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-CatalogFile -Directory $dir -Name 'services.json' -Entries @(
            (New-ServiceEntry -Id 'svc-fax' -Name 'Fax' -Start 4)
        ) | Out-Null

        { Import-Catalog -Directory $dir -SchemaPath $script:SchemaPath } | Should -Not -Throw
    }
}

Describe 'Get-ProtectedServiceName' {

    It 'includes the servicing stack and RPC, which break the image outright' {
        $protected = Get-ProtectedServiceName
        $protected | Should -Contain 'TrustedInstaller'
        $protected | Should -Contain 'RpcSs'
    }

    It 'includes Windows Update and Defender, which the chosen serviceability floor requires' {
        $protected = Get-ProtectedServiceName
        $protected | Should -Contain 'wuauserv'
        $protected | Should -Contain 'WinDefend'
    }

    It 'includes the Store app stack, which is kept by decision' {
        $protected = Get-ProtectedServiceName
        $protected | Should -Contain 'AppXSvc'
        $protected | Should -Contain 'ClipSVC'
    }
}

Describe 'Select-CatalogEntries' {

    BeforeAll {
        $script:Entries = @(
            (New-RegEntry -Id 'reg-safe' -Tier 'safe'),
            (New-RegEntry -Id 'reg-moderate' -Tier 'moderate'),
            (New-RegEntry -Id 'reg-aggressive' -Tier 'aggressive'),
            (New-RegEntry -Id 'reg-post' -Tier 'safe' -Phase 'postinstall'),
            (New-RegEntry -Id 'reg-min' -Tier 'safe' -MinBuild 26100),
            (New-RegEntry -Id 'reg-max' -Tier 'safe' -MaxBuild 22631),
            (New-RegEntry -Id 'reg-pro' -Tier 'safe' -Editions @('Windows 11 Pro'))
        )
    }

    It 'keeps only entries whose tier is selected' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.id | Should -Not -Contain 'reg-moderate'
        $r.id | Should -Not -Contain 'reg-aggressive'
        $r.id | Should -Contain 'reg-safe'
    }

    It 'filters by phase' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'postinstall')
        $r.id | Should -Contain 'reg-post'
        $r.id | Should -Not -Contain 'reg-safe'
    }

    It 'honours minBuild' {
        $older = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 22631 -Edition 'Windows 11 Pro' -Phase 'offline')
        $newer = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')

        $older.id | Should -Not -Contain 'reg-min'
        $newer.id | Should -Contain 'reg-min'
    }

    It 'honours maxBuild' {
        $newer = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $newer.id | Should -Not -Contain 'reg-max'
    }

    It 'treats a null minBuild and maxBuild as unbounded' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 99999 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.id | Should -Contain 'reg-safe'
    }

    It 'matches the edition wildcard' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Home' -Phase 'offline')
        $r.id | Should -Contain 'reg-safe'
    }

    It 'excludes an entry scoped to a different edition' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -ImageBuild 26100 -Edition 'Windows 11 Home' -Phase 'offline')
        $r.id | Should -Not -Contain 'reg-pro'
    }

    It 'force-includes an entry outside the selected tiers' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -Include @('reg-aggressive') `
                -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.id | Should -Contain 'reg-aggressive'
    }

    It 'never force-includes an entry that does not apply to this image' {
        # Include overrides the tier choice, not the applicability filters: an entry for a
        # newer build genuinely has nothing to act on here.
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @() -Include @('reg-min') `
                -ImageBuild 22631 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.Count | Should -Be 0
    }

    It 'lets exclude win over include' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -Include @('reg-aggressive') `
                -Exclude @('reg-aggressive') -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.id | Should -Not -Contain 'reg-aggressive'
    }

    It 'lets exclude remove an entry that the tier selection included' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @('safe') -Exclude @('reg-safe') `
                -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.id | Should -Not -Contain 'reg-safe'
    }

    It 'returns an empty result rather than null when nothing matches' {
        $r = @(Select-CatalogEntries -Entries $script:Entries -Tiers @() -ImageBuild 26100 -Edition 'Windows 11 Pro' -Phase 'offline')
        $r.Count | Should -Be 0
    }
}

Describe 'Resolve-CatalogSelection' {
    BeforeEach {
        $entries = @(
            (New-RegEntry -Id 'reg-first' -MinBuild 26100),
            (New-RegEntry -Id 'reg-second' -Tier 'moderate'),
            (New-RegEntry -Id 'reg-third' -Tier 'aggressive' -Phase 'postinstall'),
            (New-RegEntry -Id 'reg-fourth' -Tier 'safe')
        )
        $preset = @{ Tiers = @('safe'); Include = @('reg-second'); Exclude = @('reg-first') }
    }

    It 'resolves config over profile over tier and keeps image checks separate' {
        $plan = Resolve-CatalogSelection -Entries $entries -Profile $preset -Include @('reg-third','REG-FIRST') -Exclude 'reg-second'
        $plan.Decisions.Id -join ',' | Should -Be 'reg-first,reg-second,reg-third,reg-fourth'
        $plan.Selected.id -join ',' | Should -Be 'reg-first,reg-third,reg-fourth'
        $plan.Include -join ',' | Should -Be 'reg-first,reg-third'
        $plan.Exclude -join ',' | Should -Be 'reg-second'
        $plan.Decisions[0].Reason | Should -Be 'catalog.include overrides profile.exclude'
        $plan.Decisions[1].Reason | Should -Be 'catalog.exclude overrides profile.include'
        $plan.Decisions[2].Phase | Should -Be 'postinstall'
        $plan.Decisions[3].Reason | Should -BeLike '*includes tier*safe*'
        @($plan.Decisions | Where-Object { $_.Applicability -ne 'unverified' }).Count | Should -Be 0

        $actual = @(Select-CatalogEntries -Entries $entries -Tiers $preset.Tiers -Include $plan.Include -Exclude $plan.Exclude -ImageBuild 22631 -Edition 'Home' -Phase offline)
        $actual.id -join ',' | Should -Be 'reg-fourth'
    }

    It 'preserves profile exceptions not overridden by config' {
        $plan = Resolve-CatalogSelection -Entries $entries -Profile $preset
        $plan.Selected.id -join ',' | Should -Be 'reg-second,reg-fourth'
        $plan.Decisions[0].Reason | Should -Be 'profile.exclude'
        $plan.Decisions[1].Reason | Should -Be 'profile.include'
        $plan.Decisions[2].Selected | Should -BeFalse
    }

    It 'rejects a bad config reference even when the tier omits that id' {
        { Resolve-CatalogSelection -Entries $entries -Profile $preset -Exclude 'reg-thrid' } |
            Should -Throw '*Unknown*reg-thrid*catalog.exclude*'
        { Resolve-CatalogSelection -Entries $entries -Profile $preset -Include 'reg-first','REG-FIRST' } |
            Should -Throw '*Duplicate*REG-FIRST*catalog.include*'
        { Resolve-CatalogSelection -Entries $entries -Profile $preset -Include 'reg-second' -Exclude 'REG-SECOND' } |
            Should -Throw '*Conflicting*REG-SECOND*catalog.include*catalog.exclude*'
    }

    It 'rejects errors in the profile rather than hiding them under config overrides' {
        $preset.Include = @('reg-stale')
        { Resolve-CatalogSelection -Entries $entries -Profile $preset } |
            Should -Throw '*Unknown*reg-stale*profile.include*'
        $preset.Include = @('REG-FIRST')
        { Resolve-CatalogSelection -Entries $entries -Profile $preset -Exclude 'reg-first' } |
            Should -Throw '*Conflicting*reg-first*profile.include*profile.exclude*'
        $preset.Include = @()
        $preset.Exclude = @('reg-first', 'REG-FIRST')
        { Resolve-CatalogSelection -Entries $entries -Profile $preset -Include 'reg-first' } |
            Should -Throw '*Duplicate*REG-FIRST*profile.exclude*'
    }

    It 'rejects unrecognized or repeated risk tiers' {
        $preset.Tiers = @('safe', 'modrate')
        { Resolve-CatalogSelection -Entries $entries -Profile $preset } | Should -Throw '*Unknown*modrate*'
        $preset.Tiers = @('safe', 'SAFE')
        { Resolve-CatalogSelection -Entries $entries -Profile $preset } | Should -Throw '*Duplicate*SAFE*'
    }

    It 'preserves list shapes when no entries are selected' {
        $preset.Include = @()
        $preset.Exclude = @('reg-first', 'reg-fourth')
        $plan = Resolve-CatalogSelection -Entries $entries -Profile $preset
        $plan.Selected.Length | Should -Be 0
        $plan.Include.Length | Should -Be 0
        $plan.Decisions.Length | Should -Be 4
    }
}
