#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\EditionPlan.psm1') -Force

    # Shaped like Get-WindowsImage output, so the planning logic can be exercised without
    # a real install.wim.
    function New-Image {
        param(
            [int] $Index,
            [string] $Name,
            [string] $Version = '10.0.26100.1742',
            [long] $Size = 4GB
        )
        return [pscustomobject]@{
            ImageIndex       = $Index
            ImageName        = $Name
            ImageDescription = $Name
            ImageSize        = $Size
            Version          = $Version
        }
    }

    function New-StandardImageSet {
        return @(
            (New-Image -Index 1 -Name 'Windows 11 Home')
            (New-Image -Index 2 -Name 'Windows 11 Home N')
            (New-Image -Index 3 -Name 'Windows 11 Pro')
            (New-Image -Index 4 -Name 'Windows 11 Pro N')
            (New-Image -Index 5 -Name 'Windows 11 Education')
        )
    }
}

Describe 'Resolve-EditionPlan' {

    It 'maps a configured edition name to its image index' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro')

        @($plan.Keep).Count | Should -Be 1
        $plan.Keep[0].ImageIndex | Should -Be 3
    }

    It 'lists everything else as dropped' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro')

        @($plan.Drop).Count | Should -Be 4
        $plan.Drop.ImageName | Should -Not -Contain 'Windows 11 Pro'
    }

    It 'keeps several editions in the order the config asked for' {
        # Export order becomes the index order in the output image, so the config's order is
        # what someone picking an edition at install time will see.
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Education', 'Windows 11 Home')

        ($plan.Keep.ImageName) -join ',' | Should -Be 'Windows 11 Education,Windows 11 Home'
    }

    It 'matches edition names case-insensitively' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('windows 11 pro')

        $plan.Keep[0].ImageIndex | Should -Be 3
    }

    It 'does not confuse an edition with its N variant' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro')

        $plan.Keep[0].ImageName | Should -Be 'Windows 11 Pro'
        @($plan.Keep).Count | Should -Be 1
    }

    It 'keeps every edition when the keep list is a wildcard' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('*')

        @($plan.Keep).Count | Should -Be 5
        @($plan.Drop).Count | Should -Be 0
    }

    It 'throws naming the edition that is not in the image' {
        { Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Enterprise') } |
            Should -Throw -ExpectedMessage '*Windows 11 Enterprise*'
    }

    It 'lists the editions the image does have, so the fix is obvious' {
        { Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Enterprise') } |
            Should -Throw -ExpectedMessage '*Windows 11 Home N*'
    }

    It 'rejects the same edition listed twice' {
        { Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro', 'Windows 11 Pro') } |
            Should -Throw -ExpectedMessage '*Windows 11 Pro*'
    }

    It 'rejects an empty keep list rather than producing an image with no editions' {
        { Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @() } | Should -Throw
    }

    It 'handles a single-edition image, where trimming is a no-op' {
        # An LTSC or IoT image has one index. The trim step must be valid and do nothing.
        $single = @((New-Image -Index 1 -Name 'Windows 11 IoT Enterprise LTSC'))

        $plan = Resolve-EditionPlan -Images $single -Keep @('Windows 11 IoT Enterprise LTSC')

        @($plan.Keep).Count | Should -Be 1
        @($plan.Drop).Count | Should -Be 0
        $plan.IsNoOp | Should -BeTrue
    }

    It 'reports that trimming is not a no-op when something is actually dropped' {
        (Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro')).IsNoOp | Should -BeFalse
    }
}

Describe 'Get-ImageBuildNumber' {

    It 'takes the build from a four-part version' {
        Get-ImageBuildNumber -Version '10.0.26100.1742' | Should -Be 26100
    }

    It 'takes the build from a three-part version' {
        Get-ImageBuildNumber -Version '10.0.26100' | Should -Be 26100
    }

    It 'returns zero for an unparseable version rather than throwing' {
        # The builder logs the detected build and asserts nothing about it, so an odd
        # version string must not stop a build that would otherwise work.
        Get-ImageBuildNumber -Version 'not-a-version' | Should -Be 0
    }

    It 'returns zero for an empty version' {
        Get-ImageBuildNumber -Version '' | Should -Be 0
    }
}

Describe 'Get-PlanBuildNumber' {

    It 'reads the build number from the images being kept' {
        $plan = Resolve-EditionPlan -Images (New-StandardImageSet) -Keep @('Windows 11 Pro')

        Get-PlanBuildNumber -Plan $plan | Should -Be 26100
    }

    It 'returns zero when no kept image carries a usable version' {
        $images = @((New-Image -Index 1 -Name 'Odd' -Version 'unknown'))
        $plan = Resolve-EditionPlan -Images $images -Keep @('Odd')

        Get-PlanBuildNumber -Plan $plan | Should -Be 0
    }
}
