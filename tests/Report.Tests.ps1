#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Report.psm1') -Force
}

Describe 'New-BuildReport' {

    It 'starts with no entry outcomes, no size samples and no assertions' {
        $r = New-BuildReport -SourceIso 'D:\isos\Win11.iso'

        $r.Entries.Count | Should -Be 0
        $r.SizeSamples.Count | Should -Be 0
        $r.Assertions.Count | Should -Be 0
    }

    It 'records the source ISO and a UTC start time' {
        $r = New-BuildReport -SourceIso 'D:\isos\Win11.iso'

        $r.SourceIso | Should -Be 'D:\isos\Win11.iso'
        $r.StartedUtc | Should -Not -BeNullOrEmpty
        [datetime]::Parse($r.StartedUtc) | Should -BeOfType ([datetime])
    }

    It 'carries the detected image build and edition once they are known' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Set-ReportImageInfo -Report $r -Build 26100 -Editions @('Windows 11 Pro')

        $r.ImageBuild | Should -Be 26100
        $r.Editions -join ',' | Should -Be 'Windows 11 Pro'
    }
}

Describe 'Add-EntryOutcome' {

    It 'records outcomes in the order they were added' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'reg-a' -Type 'registry' -Status 'applied'
        Add-EntryOutcome -Report $r -Id 'svc-b' -Type 'service' -Status 'failed' -Detail 'access denied'

        $r.Entries.Count | Should -Be 2
        $r.Entries[0].Id | Should -Be 'reg-a'
        $r.Entries[1].Status | Should -Be 'failed'
        $r.Entries[1].Detail | Should -Be 'access denied'
    }

    It 'rejects a status outside the known set' {
        $r = New-BuildReport -SourceIso 'x.iso'

        { Add-EntryOutcome -Report $r -Id 'reg-a' -Type 'registry' -Status 'sort-of-worked' } | Should -Throw
    }

    It 'accepts the same id twice, because one entry can apply to several editions' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'reg-a' -Type 'registry' -Status 'applied' -Edition 'Windows 11 Pro'
        Add-EntryOutcome -Report $r -Id 'reg-a' -Type 'registry' -Status 'applied' -Edition 'Windows 11 Home'

        $r.Entries.Count | Should -Be 2
        ($r.Entries.ToArray().Edition | Sort-Object) -join ',' | Should -Be 'Windows 11 Home,Windows 11 Pro'
    }
}

Describe 'Get-ReportSummary' {

    It 'counts outcomes by status' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'a' -Type 'registry' -Status 'applied'
        Add-EntryOutcome -Report $r -Id 'b' -Type 'registry' -Status 'applied'
        Add-EntryOutcome -Report $r -Id 'c' -Type 'appx' -Status 'skipped-not-applicable'
        Add-EntryOutcome -Report $r -Id 'd' -Type 'service' -Status 'failed'

        $s = Get-ReportSummary -Report $r

        $s.applied | Should -Be 2
        $s['skipped-not-applicable'] | Should -Be 1
        $s.failed | Should -Be 1
    }

    It 'reports zero for a status that never occurred' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'a' -Type 'registry' -Status 'applied'

        (Get-ReportSummary -Report $r).failed | Should -Be 0
    }
}

Describe 'Test-ReportHasFailure' {

    It 'is false when nothing failed' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'a' -Type 'registry' -Status 'applied'
        Add-EntryOutcome -Report $r -Id 'b' -Type 'appx' -Status 'skipped-not-applicable'

        Test-ReportHasFailure -Report $r | Should -BeFalse
    }

    It 'is true when any entry failed' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-EntryOutcome -Report $r -Id 'a' -Type 'registry' -Status 'failed'

        Test-ReportHasFailure -Report $r | Should -BeTrue
    }

    It 'is true when any assertion failed' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-ReportAssertion -Report $r -Id 'reg-a' -Description 'value present' -Expected '1' -Actual '0' -Passed $false

        Test-ReportHasFailure -Report $r | Should -BeTrue
    }
}

Describe 'Size accounting' {

    It 'records samples in order with the delta from the previous sample' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-SizeSample -Report $r -Label 'source' -Bytes 8000000000
        Add-SizeSample -Report $r -Label 'after-edition-trim' -Bytes 5000000000
        Add-SizeSample -Report $r -Label 'after-resetbase' -Bytes 3200000000

        $s = Get-SizeAccounting -Report $r

        @($s).Count | Should -Be 3
        $s[0].DeltaBytes | Should -Be 0
        $s[1].DeltaBytes | Should -Be -3000000000
        $s[2].DeltaBytes | Should -Be -1800000000
    }

    It 'computes the total reduction against the first sample' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-SizeSample -Report $r -Label 'source' -Bytes 8000000000
        Add-SizeSample -Report $r -Label 'final' -Bytes 4000000000

        $s = Get-SizeAccounting -Report $r
        $s[-1].TotalReductionPercent | Should -Be 50
    }

    It 'does not divide by zero when the first sample is zero' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-SizeSample -Report $r -Label 'source' -Bytes 0
        Add-SizeSample -Report $r -Label 'final' -Bytes 100

        { Get-SizeAccounting -Report $r } | Should -Not -Throw
    }
}

Describe 'Assertions' {

    It 'returns only the failed assertions' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-ReportAssertion -Report $r -Id 'a' -Description 'ok one' -Expected '1' -Actual '1' -Passed $true
        Add-ReportAssertion -Report $r -Id 'b' -Description 'bad one' -Expected '1' -Actual '0' -Passed $false

        $failed = @(Get-FailedAssertion -Report $r)

        $failed.Count | Should -Be 1
        $failed[0].Id | Should -Be 'b'
    }

    It 'returns an empty result rather than null when every assertion passed' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Add-ReportAssertion -Report $r -Id 'a' -Description 'ok' -Expected '1' -Actual '1' -Passed $true

        @(Get-FailedAssertion -Report $r).Count | Should -Be 0
    }
}

Describe 'Save-BuildReport' {

    It 'writes a JSON file that reads back with its entries intact' {
        $r = New-BuildReport -SourceIso 'x.iso'
        Set-ReportImageInfo -Report $r -Build 26100 -Editions @('Windows 11 Pro')
        Add-EntryOutcome -Report $r -Id 'reg-a' -Type 'registry' -Status 'applied'
        Add-SizeSample -Report $r -Label 'source' -Bytes 100

        $p = Join-Path $TestDrive 'report.json'
        Save-BuildReport -Report $r -Path $p

        $back = Read-JsonFile -Path $p
        $back['imageBuild'] | Should -Be 26100
        @($back['entries']).Count | Should -Be 1
        $back['entries'][0]['id'] | Should -Be 'reg-a'
    }

    It 'stamps a finish time when saved' {
        $r = New-BuildReport -SourceIso 'x.iso'
        $p = Join-Path $TestDrive 'report2.json'
        Save-BuildReport -Report $r -Path $p

        (Read-JsonFile -Path $p)['finishedUtc'] | Should -Not -BeNullOrEmpty
    }

    It 'creates the output directory when it does not exist' {
        $r = New-BuildReport -SourceIso 'x.iso'
        $p = Join-Path $TestDrive 'nested\deeper\report.json'

        { Save-BuildReport -Report $r -Path $p } | Should -Not -Throw
        Test-Path $p | Should -BeTrue
    }
}
