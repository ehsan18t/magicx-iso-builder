BeforeAll {
    $tools = Join-Path $PSScriptRoot '..\..\tools\cleanup'
    $verifier = Import-Module (Join-Path $tools 'IsoVerification.psm1') -Force -PassThru
    $module = Import-Module (Join-Path $tools 'CleanupMedia.psm1') -Force -PassThru
    # This is a PowerShell-only test drive, not an attached drive or image.
    $inUse = @(Get-PSDrive | ForEach-Object Name)
    $letter = 90..65 | ForEach-Object { [string][char]$_ } | Where-Object { $_ -notin $inUse } | Select-Object -First 1
    if (-not $letter) { throw 'No test drive letter is available.' }
    $fixtureDrive = New-PSDrive -Name $letter -PSProvider FileSystem -Root $TestDrive -Scope Global -ErrorAction Stop
    $mountedRoot = '{0}:\' -f $letter
    & $module {
        function script:Get-DiskImage {
            [CmdletBinding()]
            param($ImagePath)
            throw 'Unexpected native storage query'
        }
        function script:Mount-DiskImage {
            [CmdletBinding()]
            param($ImagePath, $StorageType, $Access, [switch]$PassThru)
            throw 'Unexpected native attachment'
        }
        function script:Get-Volume {
            [CmdletBinding()]
            param($DiskImage)
            throw 'Unexpected native volume query'
        }
        function script:Dismount-DiskImage {
            [CmdletBinding()]
            param($InputObject)
            throw 'Unexpected native detach'
        }
        function script:Assert-CleanProImage {
            param($Path, $Version)
            throw 'Unexpected native image check'
        }
        function script:Get-WindowsImage {
            [CmdletBinding()]
            param($ImagePath)
            throw 'Unexpected native WIM query'
        }
        function script:New-BootableIso {
            param($MediaPath, $OutputPath, $VolumeLabel, $OscdimgPath, $ExpectedManifest)
            throw 'Unexpected native mastering'
        }
        function script:Assert-RepackedMedia {
            param($CandidateIso, $VolumeLabel, $ExpectedManifest)
            throw 'Unexpected native ISO verification'
        }
    }
    $version = '10.0.26300.9457'
    $removed = 'Microsoft.BingWeather_1.0.0.0_neutral_~_8wekyb3d8bbwe'

    function Write-MediaFixture($Root, $Name, $Text) {
        $file = Join-Path $Root $Name
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
        [IO.File]::WriteAllText($file, $Text)
    }
    function Save-MediaFixtureReceipt($Name, $Content) {
        $Content | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $work "$Name.json") -Encoding UTF8
    }
    function Get-MediaFixtureHash($Path) {
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    }
    function Initialize-PublishFixture([string]$Format) {
        $name = if ($Format -eq 'Esd') { 'install.esd' } else { 'install.wim' }
        $payload = Join-Path $work $name
        $check = if ($Format -eq 'Esd') { Join-Path $work 'roundtrip.wim' } else { $payload }
        [IO.File]::WriteAllText($payload, 'clean payload')
        if ($Format -eq 'Esd') { [IO.File]::WriteAllText($check, 'separately re-exported WIM') }
        $case.Payload = $payload
        $case.CheckImage = $check
        $case.MountedPath = Join-Path $mountedRoot "sources\$name"
        Save-MediaFixtureReceipt 'payload' @{
            Format = $Format; PayloadSha256 = Get-MediaFixtureHash $payload; PayloadBytes = (Get-Item -LiteralPath $payload).Length
            CheckImageSha256 = Get-MediaFixtureHash $check
        }
    }
}
AfterAll {
    if ($fixtureDrive) { Remove-PSDrive -Name $fixtureDrive.Name -Scope Global }
    Remove-Module -ModuleInfo $module, $verifier
}

Describe 'Verified cleanup media and publication' {
    BeforeEach {
        $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ("build " + [guid]::NewGuid().ToString('N')))).FullName
        $stock = Join-Path $root 'original.iso'
        $stockMedia = Join-Path $root 'original-files'
        $work = Join-Path $root 'work'
        $media = Join-Path $work 'media'
        $candidate = Join-Path $work 'verified-candidate.iso'
        $output = Join-Path $root 'clean result.iso'
        [IO.File]::WriteAllText($stock, ('stock ' * 50))
        $sha = Get-MediaFixtureHash $stock
        $assets = @('boot/etfsboot.com','efi/microsoft/boot/efisys.bin','sources/boot.wim','setup.exe',
            'sources/spp/token.dat','sources/install.wim')
        foreach ($file in $assets) {
            Write-MediaFixture $stockMedia $file "stock: $file"
            if ($file -ne 'sources/install.wim') { Write-MediaFixture $media $file "stock: $file" }
        }
        $stockManifest = Get-MediaTreeManifest -Root $stockMedia
        $items = @($stockManifest.GetEnumerator() | ForEach-Object {
            [pscustomobject]@{ Path = $_.Key; Length = $_.Value.Length; Hash = $_.Value.Hash }
        })
        Save-MediaFixtureReceipt 'source-files' $items
        Save-MediaFixtureReceipt 'export' @{ SourceSha256 = $sha; SourceLength = (Get-Item -LiteralPath $stock).Length; Version = $version }
        Save-MediaFixtureReceipt 'final-inventory' @{ Apps = @(@{ DisplayName = 'Store' }, @{ DisplayName = 'System' }) }
        Save-MediaFixtureReceipt 'serviced' @{ AfterCount = 2; Removed = @($removed) }
        $case = @{
            Fault = ''; OwnedDisk = [pscustomobject]@{ Tag = [guid]::NewGuid().ToString() }
            Mounted = $false; Detached = $false; CandidateBody = 'candidate ISO'
            Expected = $null; Payload = ''; CheckImage = ''; MountedPath = ''
        }
        Initialize-PublishFixture 'Esd'

        $params = @{
            WorkRoot = $work; SourceIso = $stock; Sha256 = $sha; OutputPath = $output
            VolumeLabel = 'TEST_X64'; Manifest = (Read-CleanupManifest -WorkRoot $work)
        }
        Mock -ModuleName CleanupMedia New-ImapiCandidate {
            if ($OutputPath -ne $candidate -or $MediaPath -ne $media -or $VolumeLabel -cne 'TEST_X64') {
                throw 'Unexpected IMAPI fixture output'
            }
            [IO.File]::WriteAllText($candidate, $case.CandidateBody)
        }
        Mock -ModuleName CleanupMedia New-BootableIso {
            if ($OutputPath -ne $candidate -or $MediaPath -ne $media -or $OscdimgPath -ne 'fixture-oscdimg') {
                throw 'Unexpected ADK fixture output'
            }
            Assert-MediaTreeMatchesExpected -ExpectedManifest $ExpectedManifest -ActualRoot $media
            $case.Expected = $ExpectedManifest
            [IO.File]::WriteAllText($candidate, $case.CandidateBody)
        }
        Mock -ModuleName CleanupMedia Assert-RepackedMedia {
            if ($CandidateIso -ne $candidate -or -not [IO.File]::Exists($candidate) -or $VolumeLabel -cne 'TEST_X64') {
                throw 'Unexpected candidate verification'
            }
            Assert-MediaTreeMatchesExpected -ExpectedManifest $ExpectedManifest -ActualRoot $media
            $case.Expected = $ExpectedManifest
        }
        Mock -ModuleName CleanupMedia Get-DiskImage {
            if ($ImagePath -ne $candidate -or -not $case.Expected) { throw 'Candidate must be verified first' }
            [pscustomobject]@{ Attached = ($case.Fault -eq 'Attached') }
        }
        Mock -ModuleName CleanupMedia Mount-DiskImage {
            if ($ImagePath -ne $candidate -or $StorageType -ne 'ISO' -or $Access -ne 'ReadOnly' -or -not $PassThru) {
                throw 'Unexpected candidate mount'
            }
            $case.Mounted = $true
            return $case.OwnedDisk
        }
        Mock -ModuleName CleanupMedia Get-Volume {
            if ($DiskImage.Tag -ne $case.OwnedDisk.Tag -or -not $case.Mounted) { throw 'Unexpected candidate volume' }
            $fs = if ($case.Fault -eq 'Filesystem') { 'CDFS' } else { 'UDF' }
            [pscustomobject]@{ DriveLetter = $letter; FileSystem = $fs }
        }
        Mock -ModuleName CleanupMedia Assert-CleanProImage {
            if ($Version -ne $version) { throw 'Unexpected edition version' }
            if (($case.Mounted -and $Path -ne $case.MountedPath) -or (-not $case.Mounted -and $Path -ne $case.Payload)) {
                throw 'Unexpected edition path'
            }
            if ($case.Mounted -and $case.Fault -eq 'MountedMetadata') { throw 'Fixture changed mounted edition' }
        }
        Mock -ModuleName CleanupMedia Get-WindowsImage {
            if (-not $case.Mounted -or $ImagePath -ne (Join-Path $mountedRoot 'sources\boot.wim')) {
                throw 'Expected actual reopened candidate boot.wim'
            }
            [pscustomobject]@{ ImageName = 'Microsoft Windows PE (x64)' }
            if ($case.Fault -ne 'MissingSetup') { [pscustomobject]@{ ImageName = 'Microsoft Windows Setup (x64)' } }
        }
        Mock -ModuleName CleanupMedia Dismount-DiskImage {
            if ($InputObject.Tag -ne $case.OwnedDisk.Tag -or -not $case.Mounted -or [IO.File]::Exists($output)) {
                throw 'Unexpected detach or output published before close'
            }
            if ($case.Fault -eq 'Detach') { throw 'Fixture could not dismount' }
            $case.Mounted = $false
            $case.Detached = $true
            if ($case.Fault -eq 'BusyOutput') { [IO.File]::WriteAllText($output, 'competing output') }
            if ($case.Fault -eq 'SourceDrift') { [IO.File]::AppendAllText($stock, 'changed') }
        }
    }

    It 'preserves each stock file except the selected payload and publishes only after reopening: <format>' -ForEach @(
        @{ format = 'Esd'; mastering = 'IMAPI'; newName = 'install.esd' }
        @{ format = 'Wim'; mastering = 'ADK'; newName = 'install.wim' }
    ) {
        Initialize-PublishFixture $format
        if ($mastering -eq 'ADK') { $params.OscdimgPath = 'fixture-oscdimg' }
        $result = New-VerifiedCleanupIso @params
        $case.Detached | Should -BeTrue
        $result.Payload | Should -BeExactly $newName
        $result.Sha256 | Should -Be (Get-MediaFixtureHash $output)
        $result.SavedBytes | Should -Be ((Get-Item -LiteralPath $stock).Length - (Get-Item -LiteralPath $output).Length)
        $result.FilesChecked | Should -Be $assets.Count
        $result.RemovedApps | Should -BeExactly $removed
        $result.BootTested | Should -BeFalse
        Get-MediaFixtureHash $stock | Should -Be $sha
        Test-Path -LiteralPath $candidate | Should -BeFalse
        $params.Manifest['sources/install.wim'].Hash | Should -Be $stockManifest['sources/install.wim'].Hash
        $case.Expected["sources/$newName"].Hash | Should -Be (Get-MediaFixtureHash $case.Payload)
        $case.Expected.ContainsKey('sources/install.wim') | Should -Be ($format -eq 'Wim')
        Should -Invoke Mount-DiskImage -ModuleName CleanupMedia -Times 1 -Exactly
        Should -Invoke Assert-CleanProImage -ModuleName CleanupMedia -Times 2 -Exactly
    }

    It 'rejects a same-length ESD substitution even when the separately checked WIM is unchanged' {
        $check = Get-MediaFixtureHash $case.CheckImage
        [IO.File]::WriteAllText($case.Payload, 'alter payload')
        (Get-Item -LiteralPath $case.Payload).Length | Should -Be 13
        { New-VerifiedCleanupIso @params } | Should -Throw '*compressed payload differs*'
        Get-MediaFixtureHash $case.CheckImage | Should -Be $check
        Test-Path -LiteralPath $output | Should -BeFalse
        Should -Invoke New-ImapiCandidate -ModuleName CleanupMedia -Times 0 -Exactly
    }

    It 'rejects receipts that disagree about the source or retained apps' {
        Save-MediaFixtureReceipt 'serviced' @{ AfterCount = 1; Removed = @($removed) }
        { New-VerifiedCleanupIso @params } | Should -Throw '*Inconsistent inventory*'
        Should -Invoke New-ImapiCandidate -ModuleName CleanupMedia -Times 0 -Exactly
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'refuses input media with unintended or ambiguous setup files: <extraName>' -ForEach @(
        @{ extraName = 'sources/ei.cfg' }
        @{ extraName = 'sources/pid.txt' }
        @{ extraName = 'autounattend.xml' }
        @{ extraName = 'sources/install.esd' }
    ) {
        $extra = [pscustomobject]@{ Path = $extraName; Length = 3; Hash = $sha }
        Save-MediaFixtureReceipt 'source-files' ($items + $extra)
        { Read-CleanupManifest -WorkRoot $work } | Should -Throw '*Unsupported source override or payload*'
    }

    It 'keeps the source manifest authoritative for Setup media: <changed>' -ForEach @(
        @{ changed = 'setup.exe' }
        @{ changed = 'sources/boot.wim' }
        @{ changed = 'sources/spp/token.dat' }
    ) {
        Write-MediaFixture $media $changed 'altered'
        { New-VerifiedCleanupIso @params } | Should -Throw '*Repacked content mismatch*'
        Test-Path -LiteralPath $output | Should -BeFalse
        Should -Invoke Mount-DiskImage -ModuleName CleanupMedia -Times 0 -Exactly
    }

    It 'retains an existing output and does not master another ISO' {
        [IO.File]::WriteAllText($output, 'existing output')
        { New-VerifiedCleanupIso @params } | Should -Throw '*paths must be new*'
        [IO.File]::ReadAllText($output) | Should -Be 'existing output'
        Should -Invoke New-ImapiCandidate -ModuleName CleanupMedia -Times 0 -Exactly
    }

    It 'does not overwrite an output claimed during candidate verification' {
        $case.Fault = 'BusyOutput'
        { New-VerifiedCleanupIso @params } | Should -Throw
        $case.Detached | Should -BeTrue
        [IO.File]::ReadAllText($output) | Should -Be 'competing output'
    }

    It 'does not attach or detach a candidate that is preattached or not smaller: <fault>' -ForEach @(
        @{ fault = 'Attached'; errorText = '*Candidate already mounted*' }
        @{ fault = 'NoSavings'; errorText = '*not smaller*' }
    ) {
        $case.Fault = $fault
        if ($fault -eq 'NoSavings') { $case.CandidateBody = [IO.File]::ReadAllText($stock) }
        { New-VerifiedCleanupIso @params } | Should -Throw $errorText
        Should -Invoke Mount-DiskImage -ModuleName CleanupMedia -Times 0 -Exactly
        Should -Invoke Dismount-DiskImage -ModuleName CleanupMedia -Times 0 -Exactly
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'refuses to publish and attempts only its own detach on <fault>' -ForEach @(
        @{ fault = 'Filesystem'; errorText = '*Expected one UDF volume*' }
        @{ fault = 'MountedMetadata'; errorText = '*Fixture changed mounted edition*' }
        @{ fault = 'MissingSetup'; errorText = '*No Windows Setup image*' }
        @{ fault = 'Detach'; errorText = '*Fixture could not dismount*' }
        @{ fault = 'SourceDrift'; errorText = '*Original ISO changed*' }
    ) {
        $case.Fault = $fault
        { New-VerifiedCleanupIso @params } | Should -Throw $errorText
        Should -Invoke Dismount-DiskImage -ModuleName CleanupMedia -Times 1 -Exactly -ParameterFilter {
            $InputObject.Tag -eq $case.OwnedDisk.Tag
        }
        Test-Path -LiteralPath $output | Should -BeFalse
    }
}
