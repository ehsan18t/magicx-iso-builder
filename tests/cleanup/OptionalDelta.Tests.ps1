BeforeAll {
    $tools = Join-Path $PSScriptRoot '..\..\tools\cleanup'
    $module = Import-Module (Join-Path $tools 'CleanupImage.psm1') -Force -PassThru
    $steps = 'App.StepsRecorder~~~~0.0.1.0'
    $basic = 'Language.Basic~~~en-US~0.0.1.0'
    $stepsNeutral = 'Microsoft-Windows-StepsRecorder-Package~31bf3856ad364e35~amd64~~10.0.26100.1'
    $stepsResource = 'Microsoft-Windows-StepsRecorder-Package~31bf3856ad364e35~amd64~en-US~10.0.26100.1'
    $unrelated = 'Microsoft-Windows-WindowsUpdate-Client-Package~31bf3856ad364e35~amd64~~10.0.26100.1'
    $weather = 'Microsoft.BingWeather_1.0.0.0_neutral_~_8wekyb3d8bbwe'
    $retained = 'Microsoft.WindowsStore_1.0.0.0_neutral_~_8wekyb3d8bbwe'
    $defender = 'Program Files\Windows Defender\MsMpEng.exe'
    function Confirm-OptionalDelta([string]$Capability = $steps) {
        $fixture = @{ stock = $before; changed = $after; app = $weather; cap = $Capability }
        InModuleScope CleanupImage -Parameters $fixture {
            param($stock, $changed, $app, $cap)
            Assert-OptionalDelta -Before $stock -After $changed -Removed $app -Capabilities $cap
        }
    }
}
AfterAll { Remove-Module -ModuleInfo $module }

Describe 'Optional capability subtraction' {
    BeforeEach {
        $before = @{
            Apps = @([pscustomobject]@{ PackageName = $weather }, [pscustomobject]@{ PackageName = $retained })
            Capabilities = @("$steps=Installed", "$basic=Installed")
            Features = @('BitLocker=Enabled')
            Packages = @("$stepsNeutral=Installed", "$stepsResource=Installed", "$unrelated=Installed")
            Protected = @{
                $defender = 'Defender-original'
                'Windows\System32\Recovery\Winre.wim' = 'WinRE-original'
                'Windows\System32\wuaueng.dll' = 'Update-original'
            }
        }
        $after = @{
            Apps = @([pscustomobject]@{ PackageName = $retained })
            Capabilities = @("$steps=NotPresent", "$basic=Installed")
            Features = @('BitLocker=Enabled')
            Packages = @("$stepsNeutral=Staged", "$unrelated=Installed")
            Protected = $before.Protected.Clone()
        }
    }

    It 'accepts only removal or staging of the selected existing capability packages' {
        { Confirm-OptionalDelta } | Should -Not -Throw
        $after.Packages = @("$unrelated=Installed")
        { Confirm-OptionalDelta } | Should -Not -Throw
    }

    It 'does not permit removal of an unapproved capability even if it disappears cleanly' {
        $after.Capabilities = @("$steps=Installed", "$basic=NotPresent")
        $after.Packages = $before.Packages
        { Confirm-OptionalDelta $basic } | Should -Throw '*Unexpected optional feature state*'
    }

    It 'does not permit new package identities under an approved package family' {
        $before.Packages = @("$stepsNeutral=Installed", "$unrelated=Installed")
        $after.Packages += "$stepsResource=Staged"
        { Confirm-OptionalDelta } | Should -Throw '*Windows package inventory*'
    }

    It 'rejects a valid-looking removal with an unauthorized collateral change: <fault>' -ForEach @(
        @{ fault = 'unrelated capability'; errorText = '*Windows inventory: Capabilities*' }
        @{ fault = 'unrelated package'; errorText = '*Windows package inventory*' }
        @{ fault = 'package state'; errorText = '*Windows package inventory*' }
        @{ fault = 'incomplete removal'; errorText = '*Unexpected optional feature state*' }
        @{ fault = 'protected file'; errorText = '*Protected file changed*' }
        @{ fault = 'retained Store'; errorText = '*Unexpected change in provisioned apps*' }
    ) {
        switch ($fault) {
            'unrelated capability' { $after.Capabilities = @("$steps=NotPresent", "$basic=NotPresent") }
            'unrelated package' { $after.Packages = @("$stepsNeutral=Staged") }
            'package state' { $after.Packages += "$stepsResource=Superseded" }
            'incomplete removal' { $after.Capabilities = $before.Capabilities }
            'protected file' { $after.Protected[$defender] = 'Defender-changed' }
            'retained Store' { $after.Apps = @() }
        }
        { Confirm-OptionalDelta } | Should -Throw $errorText
    }
}
