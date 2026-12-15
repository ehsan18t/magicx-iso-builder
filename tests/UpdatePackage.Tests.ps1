#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\UpdatePackage.psm1') -Force

    # Records shaped like what Get-WindowsPackage reports for a package file, so the
    # planning logic can be exercised without real .msu files or a mounted image.
    function New-Pkg {
        param(
            [string] $FileName,
            [string] $ProductName = 'Microsoft-Windows-Client',
            [string] $Version = '10.0.26100.1',
            [string] $Architecture = 'amd64',
            [string] $ReleaseType = 'SecurityUpdate'
        )
        return [pscustomobject]@{
            Path         = "C:\updates\$FileName"
            FileName     = $FileName
            ProductName  = $ProductName
            Version      = $Version
            Architecture = $Architecture
            ReleaseType  = $ReleaseType
        }
    }
}

Describe 'Resolve-UpdatePlan classification' {

    It 'separates cumulative, .NET, Safe OS and Setup packages' {
        $pkgs = @(
            (New-Pkg -FileName 'lcu.msu' -Version '10.0.26100.5000')
            (New-Pkg -FileName 'dotnet.msu' -ProductName 'Microsoft .NET Framework' -Version '10.0.26100.4000')
            (New-Pkg -FileName 'safeos.cab' -ProductName 'Safe OS Dynamic Update' -Version '10.0.26100.3000')
            (New-Pkg -FileName 'setupdu.cab' -ProductName 'Windows Setup Dynamic Update' -Version '10.0.26100.3000')
        )

        $plan = Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64'

        $plan.TargetCumulative.FileName | Should -Be 'lcu.msu'
        $plan.DotNetCumulative.FileName | Should -Be 'dotnet.msu'
        $plan.SafeOsDynamicUpdate.FileName | Should -Be 'safeos.cab'
        $plan.SetupDynamicUpdate.FileName | Should -Be 'setupdu.cab'
    }

    It 'treats the highest-version cumulative as the target and the rest as checkpoints' {
        $pkgs = @(
            (New-Pkg -FileName 'cp1.msu' -Version '10.0.26100.1000')
            (New-Pkg -FileName 'target.msu' -Version '10.0.26100.5000')
            (New-Pkg -FileName 'cp2.msu' -Version '10.0.26100.2000')
        )

        $plan = Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64'

        $plan.TargetCumulative.FileName | Should -Be 'target.msu'
        (@($plan.Checkpoints).FileName | Sort-Object) -join ',' | Should -Be 'cp1.msu,cp2.msu'
    }

    It 'compares versions numerically, not as text' {
        # 10.0.26100.9 sorts after 10.0.26100.10 as a string, which would pick the wrong target.
        $pkgs = @(
            (New-Pkg -FileName 'nine.msu' -Version '10.0.26100.9')
            (New-Pkg -FileName 'ten.msu' -Version '10.0.26100.10')
        )

        (Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64').TargetCumulative.FileName |
            Should -Be 'ten.msu'
    }

    It 'returns an empty checkpoint list rather than null when there is only a target' {
        $plan = Resolve-UpdatePlan -Packages @((New-Pkg -FileName 'lcu.msu')) -ImageArchitecture 'amd64'

        @($plan.Checkpoints).Count | Should -Be 0
    }

    It 'leaves optional slots null when those packages were not supplied' {
        $plan = Resolve-UpdatePlan -Packages @((New-Pkg -FileName 'lcu.msu')) -ImageArchitecture 'amd64'

        $null -eq $plan.DotNetCumulative | Should -BeTrue
        $null -eq $plan.SafeOsDynamicUpdate | Should -BeTrue
        $null -eq $plan.SetupDynamicUpdate | Should -BeTrue
    }
}

Describe 'Resolve-UpdatePlan validation' {

    It 'throws naming both files when two cumulatives share a version' {
        $pkgs = @(
            (New-Pkg -FileName 'a.msu' -Version '10.0.26100.5000')
            (New-Pkg -FileName 'b.msu' -Version '10.0.26100.5000')
        )

        { Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64' } |
            Should -Throw -ExpectedMessage '*a.msu*'
    }

    It 'throws naming the file when a package targets a different architecture' {
        $pkgs = @(
            (New-Pkg -FileName 'lcu.msu')
            (New-Pkg -FileName 'arm.msu' -Architecture 'arm64' -Version '10.0.26100.6000')
        )

        { Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64' } |
            Should -Throw -ExpectedMessage '*arm.msu*'
    }

    It 'throws when a cumulative update is required but none was supplied' {
        $pkgs = @((New-Pkg -FileName 'safeos.cab' -ProductName 'Safe OS Dynamic Update'))

        { Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64' -RequireCumulative $true } |
            Should -Throw -ExpectedMessage '*cumulative*'
    }

    It 'allows an empty update set when a cumulative update is not required' {
        { Resolve-UpdatePlan -Packages @() -ImageArchitecture 'amd64' -RequireCumulative $false } |
            Should -Not -Throw
    }

    It 'throws naming the file when a package has an unparseable version' {
        $pkgs = @((New-Pkg -FileName 'weird.msu' -Version 'not-a-version'))

        { Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64' } |
            Should -Throw -ExpectedMessage '*weird.msu*'
    }

    It 'throws naming more than one .NET cumulative update' {
        $pkgs = @(
            (New-Pkg -FileName 'lcu.msu')
            (New-Pkg -FileName 'net1.msu' -ProductName 'Microsoft .NET Framework' -Version '10.0.26100.1')
            (New-Pkg -FileName 'net2.msu' -ProductName 'Microsoft .NET Framework' -Version '10.0.26100.2')
        )

        { Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64' } | Should -Throw
    }
}

Describe 'Get-LcuStagingSet' {

    It 'returns the target and its checkpoints only' {
        # The staging folder must contain the target cumulative update and its checkpoints
        # and nothing else. A stray .msu there is a silent wrong result, not an error,
        # because DISM processes every cumulative package it finds in the folder.
        $pkgs = @(
            (New-Pkg -FileName 'cp1.msu' -Version '10.0.26100.1000')
            (New-Pkg -FileName 'target.msu' -Version '10.0.26100.5000')
            (New-Pkg -FileName 'dotnet.msu' -ProductName 'Microsoft .NET Framework' -Version '10.0.26100.4000')
            (New-Pkg -FileName 'safeos.cab' -ProductName 'Safe OS Dynamic Update')
        )
        $plan = Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64'

        $staged = @(Get-LcuStagingSet -Plan $plan)

        ($staged.FileName | Sort-Object) -join ',' | Should -Be 'cp1.msu,target.msu'
    }

    It 'returns an empty set when there is no cumulative update' {
        $plan = Resolve-UpdatePlan -Packages @() -ImageArchitecture 'amd64' -RequireCumulative $false

        @(Get-LcuStagingSet -Plan $plan).Count | Should -Be 0
    }

    It 'orders the staging set oldest first so a human reading the log sees the chain' {
        $pkgs = @(
            (New-Pkg -FileName 'target.msu' -Version '10.0.26100.5000')
            (New-Pkg -FileName 'cp2.msu' -Version '10.0.26100.2000')
            (New-Pkg -FileName 'cp1.msu' -Version '10.0.26100.1000')
        )
        $plan = Resolve-UpdatePlan -Packages $pkgs -ImageArchitecture 'amd64'

        (@(Get-LcuStagingSet -Plan $plan).FileName) -join ',' | Should -Be 'cp1.msu,cp2.msu,target.msu'
    }
}
