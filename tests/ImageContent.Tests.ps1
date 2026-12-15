#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\ImageContent.psm1') -Force

    # Shaped like Get-AppxProvisionedPackage output.
    function New-Appx {
        param([string] $DisplayName, [string] $PackageName = '')
        if (-not $PackageName) { $PackageName = "$DisplayName`_1.0.0.0_neutral_~_8wekyb3d8bbwe" }
        return [pscustomobject]@{ DisplayName = $DisplayName; PackageName = $PackageName; Version = '1.0.0.0' }
    }

    # Shaped like Get-WindowsCapability output.
    function New-Capability {
        param([string] $Name, [string] $State = 'Installed')
        return [pscustomobject]@{ Name = $Name; State = $State }
    }

    function New-AppxEntry {
        param([string] $Id, [string] $Family)
        return @{
            id            = $Id
            type          = 'appx'
            phase         = 'offline'
            tier          = 'moderate'
            reason        = "Test appx entry $Id."
            applies       = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            packageFamily = $Family
        }
    }

    function New-CapabilityEntry {
        param([string] $Id, [string] $Name)
        return @{
            id      = $Id
            type    = 'capability'
            phase   = 'offline'
            tier    = 'moderate'
            reason  = "Test capability entry $Id."
            applies = @{ minBuild = $null; maxBuild = $null; editions = @('*') }
            name    = $Name
        }
    }

    function New-StandardAppxSet {
        return @(
            (New-Appx -DisplayName 'Microsoft.BingNews')
            (New-Appx -DisplayName 'Microsoft.BingWeather')
            (New-Appx -DisplayName 'Microsoft.WindowsStore')
            (New-Appx -DisplayName 'Microsoft.ZuneMusic')
            (New-Appx -DisplayName 'Clipchamp.Clipchamp')
        )
    }
}

Describe 'Resolve-AppxRemovalPlan' {

    It 'matches a package by exact display name' {
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @((New-AppxEntry -Id 'a' -Family 'Microsoft.BingNews'))

        @($plan.Remove).Count | Should -Be 1
        $plan.Remove[0].Package.DisplayName | Should -Be 'Microsoft.BingNews'
    }

    It 'matches several packages with one wildcard' {
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @((New-AppxEntry -Id 'a' -Family 'Microsoft.Bing*'))

        @($plan.Remove).Count | Should -Be 2
        ($plan.Remove.Package.DisplayName | Sort-Object) -join ',' | Should -Be 'Microsoft.BingNews,Microsoft.BingWeather'
    }

    It 'matches case-insensitively' {
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @((New-AppxEntry -Id 'a' -Family 'microsoft.bingnews'))

        @($plan.Remove).Count | Should -Be 1
    }

    It 'reports an entry that matches nothing as not applicable, not as a failure' {
        # A package this Windows release never shipped is normal, not an error.
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @((New-AppxEntry -Id 'ghost' -Family 'Microsoft.NeverShipped'))

        @($plan.Remove).Count | Should -Be 0
        @($plan.NotApplicable).Count | Should -Be 1
        $plan.NotApplicable[0].id | Should -Be 'ghost'
    }

    It 'never lists the same package twice when two entries both match it' {
        # Removing the same package twice would report a spurious failure on the second try.
        $entries = @(
            (New-AppxEntry -Id 'a' -Family 'Microsoft.Bing*')
            (New-AppxEntry -Id 'b' -Family 'Microsoft.BingNews')
        )
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries $entries

        @($plan.Remove).Count | Should -Be 2
        ($plan.Remove.Package.PackageName | Sort-Object -Unique).Count | Should -Be 2
    }

    It 'carries the entry id alongside each package, so the report can attribute it' {
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @((New-AppxEntry -Id 'news' -Family 'Microsoft.BingNews'))

        $plan.Remove[0].EntryId | Should -Be 'news'
    }

    It 'leaves everything alone when there are no entries' {
        $plan = Resolve-AppxRemovalPlan -Provisioned (New-StandardAppxSet) -Entries @()

        @($plan.Remove).Count | Should -Be 0
    }

    It 'plans nothing when the image has no provisioned packages' {
        $plan = Resolve-AppxRemovalPlan -Provisioned @() -Entries @((New-AppxEntry -Id 'a' -Family 'Microsoft.Bing*'))

        @($plan.Remove).Count | Should -Be 0
        @($plan.NotApplicable).Count | Should -Be 1
    }
}

Describe 'Resolve-CapabilityRemovalPlan' {

    BeforeAll {
        $script:Caps = @(
            (New-Capability -Name 'Browser.InternetExplorer~~~~0.0.11.0' -State 'Installed')
            (New-Capability -Name 'MathRecognizer~~~~0.0.1.0' -State 'Installed')
            (New-Capability -Name 'App.StepsRecorder~~~~0.0.1.0' -State 'NotPresent')
        )
    }

    It 'plans removal for an installed capability' {
        $plan = Resolve-CapabilityRemovalPlan -Capabilities $script:Caps -Entries @((New-CapabilityEntry -Id 'math' -Name 'MathRecognizer*'))

        @($plan.Remove).Count | Should -Be 1
        $plan.Remove[0].Capability.Name | Should -Be 'MathRecognizer~~~~0.0.1.0'
    }

    It 'refuses feature <state> even when the name matches an installed capability' -TestCases @(
        @{ state = 'enable' }
        @{ state = 'disable' }
    ) {
        param($state)
        $entry = New-CapabilityEntry -Id 'custom.math' -Name 'MathRecognizer*'
        $entry.type = 'feature'
        $entry.state = $state

        { Resolve-CapabilityRemovalPlan -Capabilities $script:Caps -Entries @($entry) } |
            Should -Throw "*custom.math*$state*not supported*"
    }

    It 'treats a capability that is already absent as not applicable' {
        # NotPresent means there is nothing to remove. Calling DISM anyway just produces
        # a failure that means nothing.
        $plan = Resolve-CapabilityRemovalPlan -Capabilities $script:Caps -Entries @((New-CapabilityEntry -Id 'steps' -Name 'App.StepsRecorder*'))

        @($plan.Remove).Count | Should -Be 0
        @($plan.NotApplicable).Count | Should -Be 1
    }

    It 'treats a capability the image never had as not applicable' {
        $plan = Resolve-CapabilityRemovalPlan -Capabilities $script:Caps -Entries @((New-CapabilityEntry -Id 'ghost' -Name 'Never.Shipped*'))

        @($plan.NotApplicable).Count | Should -Be 1
    }

    It 'matches with a wildcard, since capability names carry a version suffix' {
        $plan = Resolve-CapabilityRemovalPlan -Capabilities $script:Caps -Entries @((New-CapabilityEntry -Id 'ie' -Name 'Browser.InternetExplorer*'))

        @($plan.Remove).Count | Should -Be 1
    }
}

Describe 'Get-PackageLanguage' {

    It 'reads the locale out of a language pack package name' {
        Get-PackageLanguage -PackageName 'Microsoft-Windows-Client-LanguagePack-Package~31bf3856ad364e35~amd64~fr-FR~10.0.26100.1' |
            Should -Be 'fr-FR'
    }

    It 'reads the locale out of a language features package name' {
        Get-PackageLanguage -PackageName 'Microsoft-Windows-LanguageFeatures-Basic-de-de-Package~31bf3856ad364e35~amd64~~10.0.26100.1' |
            Should -Be 'de-de'
    }

    It 'returns empty for a package that carries no locale' {
        Get-PackageLanguage -PackageName 'Package_for_KB5000000~31bf3856ad364e35~amd64~~10.0.1.0' | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-LanguageRemovalPlan' {

    BeforeAll {
        $script:Packages = @(
            [pscustomobject]@{ PackageName = 'Microsoft-Windows-Client-LanguagePack-Package~31bf3856ad364e35~amd64~en-US~10.0.26100.1'; PackageState = 'Installed' }
            [pscustomobject]@{ PackageName = 'Microsoft-Windows-Client-LanguagePack-Package~31bf3856ad364e35~amd64~fr-FR~10.0.26100.1'; PackageState = 'Installed' }
            [pscustomobject]@{ PackageName = 'Microsoft-Windows-Client-LanguagePack-Package~31bf3856ad364e35~amd64~de-DE~10.0.26100.1'; PackageState = 'Installed' }
            [pscustomobject]@{ PackageName = 'Package_for_KB5000000~31bf3856ad364e35~amd64~~10.0.1.0'; PackageState = 'Installed' }
        )
    }

    It 'removes the languages that are not in the keep list' {
        $plan = Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @('en-US')

        @($plan.Remove).Count | Should -Be 2
        ($plan.Remove.Language | Sort-Object) -join ',' | Should -Be 'de-DE,fr-FR'
    }

    It 'never removes a kept language' {
        $plan = Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @('en-US')

        $plan.Remove.Language | Should -Not -Contain 'en-US'
    }

    It 'compares locales case-insensitively' {
        $plan = Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @('EN-us')

        $plan.Remove.Language | Should -Not -Contain 'en-US'
    }

    It 'never touches a package with no identifiable locale' {
        # A cumulative update package is not a language pack. Removing one would be a
        # catastrophe that no amount of config could justify.
        $plan = Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @('en-US')

        $plan.Remove.PackageName | Should -Not -Contain 'Package_for_KB5000000~31bf3856ad364e35~amd64~~10.0.1.0'
    }

    It 'plans nothing when every language is kept' {
        $plan = Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @('en-US', 'fr-FR', 'de-DE')

        @($plan.Remove).Count | Should -Be 0
    }

    It 'refuses to remove the only language pack when no requested locale is present' {
        { Resolve-LanguageRemovalPlan -Packages @($script:Packages[1]) -Keep @('en-US') } |
            Should -Throw '*languages.keep*en-US*'
    }

    It 'does not count a feature or a staged pack as a retained display language' {
        $packages = @(
            $script:Packages[1]
            [pscustomobject]@{ PackageName = 'Microsoft-Windows-LanguageFeatures-Basic-en-US-Package~token~amd64~~1'; PackageState = 'Installed' }
            @{ PackageName = $script:Packages[0].PackageName; PackageState = 'Staged' }
        )
        { Resolve-LanguageRemovalPlan -Packages $packages -Keep @('en-US') } |
            Should -Throw '*languages.keep*en-US*'
    }

    It 'does not use a pack with unknown state to justify removing the sole installed pack' {
        $packages = @(
            $script:Packages[1]
            [pscustomobject]@{ PackageName = $script:Packages[0].PackageName }
        )

        { Resolve-LanguageRemovalPlan -Packages $packages -Keep @('en-US') } |
            Should -Throw '*languages.keep*en-US*'
    }

    It 'does not remove an unkept pack whose state is unknown' {
        $packages = @(
            $script:Packages[0]
            @{ PackageName = $script:Packages[1].PackageName }
            [pscustomobject]@{ PackageName = $script:Packages[2].PackageName; PackageState = $null }
        )
        $plan = Resolve-LanguageRemovalPlan -Packages $packages -Keep @('en-US')

        @($plan.Remove).Count | Should -Be 0
    }

    It 'leaves a neutral-only inventory alone without requiring a keep match' {
        $neutral = [pscustomobject]@{ PackageName = 'Microsoft-Windows-Client-LanguagePack-Package~token~amd64~neutral~1'; PackageState = 'Installed' }
        $plan = Resolve-LanguageRemovalPlan -Packages @($neutral) -Keep @('en-US')

        @($plan.Remove).Count | Should -Be 0
    }

    It 'refuses an empty keep list rather than stripping every language' {
        { Resolve-LanguageRemovalPlan -Packages $script:Packages -Keep @() } | Should -Throw
    }
}
