BeforeAll {
    $toolRoot = Join-Path $PSScriptRoot '..\..\tools\cleanup'
    $module = Import-Module (Join-Path $toolRoot 'CleanupImage.psm1') -Force -PassThru
    & $module {
        # Replacing the native boundary in this module keeps even a broken mock
        # from contacting the real DISM service in CI.
        function script:Mount-WindowsImage {
            [CmdletBinding()]
            param($Path, $ImagePath, $Index, $ScratchDirectory, $LogPath,
                [switch]$CheckIntegrity, [switch]$Optimize, [switch]$ReadOnly)
            throw 'Unexpected native image mount'
        }
        function script:Dismount-WindowsImage {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath, [switch]$CheckIntegrity, [switch]$Save, [switch]$Discard)
            throw 'Unexpected native image detach'
        }
        function script:Get-WindowsImage {
            [CmdletBinding()]
            param($ImagePath, $Index, [switch]$Mounted)
            throw 'Unexpected native image query'
        }
        function script:Get-AppxProvisionedPackage {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath)
            throw 'Unexpected native app inventory'
        }
        function script:Remove-AppxProvisionedPackage {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath, $PackageName)
            throw 'Unexpected native app removal'
        }
        function script:Get-WindowsCapability {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath, [switch]$LimitAccess)
            throw 'Unexpected native capability inventory'
        }
        function script:Get-WindowsOptionalFeature {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath)
            throw 'Unexpected native feature inventory'
        }
        function script:Get-WindowsPackage {
            [CmdletBinding()]
            param($Path, $ScratchDirectory, $LogPath)
            throw 'Unexpected native component inventory'
        }
        function script:Export-WindowsImage {
            [CmdletBinding()]
            param($SourceImagePath, $SourceIndex, $DestinationImagePath, $CompressionType, $ScratchDirectory, $LogPath,
                [switch]$CheckIntegrity)
            throw 'Unexpected native image export'
        }
        function script:Get-AuthenticodeSignature {
            [CmdletBinding()]
            param($LiteralPath)
            throw 'Unexpected signature check'
        }
    }

    function Read-CleanupReceipt([string]$Name) {
        Get-Content -LiteralPath (Join-Path $root "$Name.json") -Raw | ConvertFrom-Json
    }
    function Write-CleanupReceipt([string]$Name, $Value) {
        $Value | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $root "$Name.json") -Encoding UTF8
    }
    function Get-FixtureHash([string]$Path) {
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    }

    $defender = 'Program Files\Windows Defender\MsMpEng.exe'
    $protected = @($defender, 'Windows\System32\Recovery\Winre.wim', 'Windows\System32\wuaueng.dll')
    $weather = 'Microsoft.BingWeather_1.0.0.0_neutral_~_8wekyb3d8bbwe'
    $store = 'Microsoft.WindowsStore_1.0.0.0_neutral_~_8wekyb3d8bbwe'
    $other = 'Microsoft.BingWeatherNotes_1.0.0.0_neutral_~_8wekyb3d8bbwe'
    $version = '10.0.26300.9457'
}
AfterAll { Remove-Module -ModuleInfo $module }

Describe 'Offline cleanup transaction and verification' {
    BeforeEach {
        $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ("work " + [guid]::NewGuid().ToString('N')))).FullName
        $scratch = (New-Item -ItemType Directory -Path (Join-Path $root 'scratch')).FullName
        $stock = Join-Path $root 'pro.wim'
        $working = Join-Path $root 'working.wim'
        $wim = Join-Path $root 'install.wim'
        $esd = Join-Path $root 'install.esd'
        $roundtrip = Join-Path $root 'roundtrip.wim'
        $serviceReceipt = Join-Path $root 'serviced.json'
        $payloadReceipt = Join-Path $root 'payload.json'
        $finalReceipt = Join-Path $root 'final-inventory.json'
        $offline = Join-Path $root 'offline-apps'
        [IO.File]::WriteAllText($stock, 'stock Pro')
        $original = Get-FixtureHash $stock
        Write-CleanupReceipt 'export' @{ Version = $version; ExportSHA256 = $original }

        $case = @{
            Apps = @(
                [pscustomobject]@{ DisplayName = 'Microsoft.BingWeather'; PackageName = $weather },
                [pscustomobject]@{ DisplayName = 'Microsoft.WindowsStore'; PackageName = $store },
                [pscustomobject]@{ DisplayName = 'Microsoft.BingWeatherNotes'; PackageName = $other }
            )
            Removed = [Collections.Generic.List[string]]::new()
            Indices = @(1)
            Image = @{
                ImageName = 'Windows 11 Pro'; EditionId = 'Professional'; Architecture = 9
                InstallationType = 'Client'; Languages = @('en-US'); Version = $version
            }
            Fault = ''
            Mount = $null
            ImagePath = $null
            Saves = 0
            Discards = 0
        }

        Mock -ModuleName CleanupImage Mount-WindowsImage {
            if ($case.Mount -or $Index -ne 1 -or -not $CheckIntegrity -or $ScratchDirectory -ne $scratch -or
                -not [IO.File]::Exists($ImagePath)) { throw 'Unexpected fixture mount arguments' }
            $case.Mount = $Path
            $case.ImagePath = $ImagePath
            foreach ($relative in $protected) {
                $file = Join-Path $Path $relative
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
                [IO.File]::WriteAllText($file, $relative)
            }
        }
        Mock -ModuleName CleanupImage Dismount-WindowsImage {
            if ($Path -ne $case.Mount -or $Save -eq $Discard) { throw 'Unexpected fixture detach request' }
            if ($Save) {
                if (-not $CheckIntegrity -or $case.ImagePath -ne $working) { throw 'Unexpected fixture save' }
                $case.Saves++
                if ($case.Fault -like 'Save*') { throw 'Private Save failed' }
                [IO.File]::AppendAllText($working, '|serviced')
            }
            else {
                $case.Discards++
                if ($case.Fault -eq 'SaveAndDiscardFailure') { throw 'Private Discard also failed' }
            }
            $case.Mount = $null
        }
        Mock -ModuleName CleanupImage Get-WindowsImage {
            if ($Mounted) {
                if ($case.Mount) {
                    $image = if ($case.Fault -eq 'SaveForeign') { $stock } else { $case.ImagePath }
                    [pscustomobject]@{ Path = $case.Mount; ImagePath = $image; ImageIndex = 1 }
                }
                return
            }
            if (-not [IO.File]::Exists($ImagePath)) { throw 'Unexpected fixture metadata query' }
            if ($Index) {
                if ($Index -ne 1) { throw 'Unexpected image index' }
                $info = $case.Image.Clone()
                if ($case.Fault -eq 'RoundtripMetadata' -and $ImagePath -eq $roundtrip) { $info.Version = '10.0.1.0' }
                return [pscustomobject]$info
            }
            foreach ($i in $case.Indices) { [pscustomobject]@{ ImageIndex = $i } }
        }
        Mock -ModuleName CleanupImage Get-AppxProvisionedPackage {
            if ($Path -ne $case.Mount) { throw 'Unexpected app inventory path' }
            $apps = $case.Apps | Where-Object { $_.PackageName -cnotin $case.Removed -or $case.ImagePath -eq $stock }
            if ($case.Fault -eq 'InitialApps' -and $case.ImagePath -eq $working) { $apps | Where-Object PackageName -cne $other }
            elseif (($case.Fault -eq 'UnexpectedApp' -and $case.Removed.Count) -or $case.Fault -eq 'FinalApps') {
                $apps | Where-Object PackageName -cne $store
            }
            else { $apps }
        }
        Mock -ModuleName CleanupImage Remove-AppxProvisionedPackage {
            if ($Path -ne $case.Mount -or $case.ImagePath -ne $working -or $PackageName -cne $weather) {
                throw 'Not an exact approved package in the owned working image'
            }
            if ($case.Fault -eq 'Removal') { throw 'Fixture removal failed' }
            $case.Removed.Add($PackageName)
            if ($case.Fault -eq 'Protected') { [IO.File]::AppendAllText((Join-Path $Path $defender), 'changed') }
            [pscustomobject]@{ RestartNeeded = ($case.Fault -eq 'Restart') }
        }
        Mock -ModuleName CleanupImage Get-WindowsCapability {
            if ($Path -ne $case.Mount -or -not $LimitAccess) { throw 'Unexpected capability inventory' }
            [pscustomobject]@{ Name = 'Language.Basic~~~en-US~0.0.1.0'; State = 'Installed' }
        }
        Mock -ModuleName CleanupImage Get-WindowsOptionalFeature {
            if ($Path -ne $case.Mount) { throw 'Unexpected feature inventory' }
            [pscustomobject]@{ FeatureName = 'BitLocker'; State = 'Enabled' }
        }
        Mock -ModuleName CleanupImage Get-WindowsPackage {
            if ($Path -ne $case.Mount) { throw 'Unexpected package inventory' }
            $state = if ($case.Fault -eq 'Package' -and $case.Removed.Count) { 'Removed' } else { 'Installed' }
            [pscustomobject]@{ PackageName = 'Microsoft-Windows-WindowsUpdate-Client'; PackageState = $state }
        }
        Mock -ModuleName CleanupImage Export-WindowsImage {
            if ($case.Mount -or $SourceIndex -ne 1 -or -not $CheckIntegrity -or $CompressionType -ne 'Max' -or
                $ScratchDirectory -ne $scratch -or -not [IO.File]::Exists($SourceImagePath)) {
                throw 'Unexpected fixture export arguments'
            }
            # Deterministically distinct data so a swapped WIM or ESD hash is detectable.
            [IO.File]::WriteAllText($DestinationImagePath, 'Reopened: ' + [IO.File]::ReadAllText($SourceImagePath))
        }
    }

    It 'removes only the exact package, records the absent one, and reopens the optimized WIM read-only' {
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        Invoke-CleanupOffline -WorkRoot $root -RemoveApp @('Microsoft.BingWeather','Clipchamp.Clipchamp')
        Export-CleanupPayload -WorkRoot $root -Format Wim
        Test-OfflineCleanupImage -WorkRoot $root

        $case.Saves | Should -Be 1
        $case.Discards | Should -Be 2
        $case.Removed.Count | Should -Be 1
        $case.Removed[0] | Should -BeExactly $weather
        Get-FixtureHash $stock | Should -Be $original
        $service = Read-CleanupReceipt 'serviced'
        $service.Removed | Should -BeExactly $weather
        $service.Absent | Should -BeExactly 'Clipchamp.Clipchamp'
        $service.BeforeCount | Should -Be 3
        $service.AfterCount | Should -Be 2
        $service.WorkingSha256 | Should -Be (Get-FixtureHash $working)
        $payload = Read-CleanupReceipt 'payload'
        $payload.PayloadSha256 | Should -Be (Get-FixtureHash $wim)
        $payload.CheckImageSha256 | Should -Be $payload.PayloadSha256
        $final = Read-CleanupReceipt 'final-inventory'
        $final.Apps.PackageName | Should -Contain $store
        $final.Apps.PackageName | Should -Contain $other
        $final.Apps.PackageName | Should -Not -Contain $weather
        Should -Invoke Mount-WindowsImage -ModuleName CleanupImage -Times 2 -Exactly -ParameterFilter { $ReadOnly }
        Should -Invoke Mount-WindowsImage -ModuleName CleanupImage -Times 1 -Exactly -ParameterFilter {
            $ImagePath -eq $working -and $Path -eq $offline -and -not $ReadOnly
        }
    }

    It 'rejects a target set before it can create a writable image: <label>' -ForEach @(
        @{ label = 'protected plus real target'; targets = @('Microsoft.BingWeather','Microsoft.WindowsStore'); errorText = '*exact optional app IDs*' }
        @{ label = 'case-insensitive request'; targets = @('microsoft.bingweather'); errorText = '*exact optional app IDs*' }
        @{ label = 'partial name or wildcard'; targets = @('Microsoft.Bing*'); errorText = '*exact optional app IDs*' }
        @{ label = 'all requested apps absent'; targets = @('Microsoft.YourPhone'); errorText = '*None of*provisioned*' }
        @{ label = 'malformed package identity'; targets = @('Microsoft.BingWeather'); errorText = '*Package identity mismatch*' }
    ) {
        if ($label -eq 'malformed package identity') { $case.Apps[0].PackageName = $store }
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        { Invoke-CleanupOffline -WorkRoot $root -RemoveApp $targets } | Should -Throw $errorText
        Test-Path -LiteralPath $working | Should -BeFalse
        Test-Path -LiteralPath $serviceReceipt | Should -BeFalse
        Should -Invoke Mount-WindowsImage -ModuleName CleanupImage -Times 0 -Exactly -ParameterFilter { -not $ReadOnly }
        Should -Invoke Remove-AppxProvisionedPackage -ModuleName CleanupImage -Times 0 -Exactly
    }

    It 'discards only the working mount and publishes no receipt on <fault>' -ForEach @(
        @{ fault = 'InitialApps'; errorText = '*Unexpected initial app inventory*'; didRemove = 0 }
        @{ fault = 'Removal'; errorText = '*Fixture removal failed*'; didRemove = 0 }
        @{ fault = 'Restart'; errorText = '*Pending restart*'; didRemove = 1 }
        @{ fault = 'UnexpectedApp'; errorText = '*Unexpected change in provisioned apps*'; didRemove = 1 }
        @{ fault = 'Package'; errorText = '*Unexpected Windows inventory: Packages*'; didRemove = 1 }
        @{ fault = 'Protected'; errorText = '*Protected file changed*'; didRemove = 1 }
    ) {
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        $case.Fault = $fault
        { Invoke-CleanupOffline -WorkRoot $root -RemoveApp 'Microsoft.BingWeather' } | Should -Throw $errorText
        $case.Removed.Count | Should -Be $didRemove
        $case.Saves | Should -Be 0
        Should -Invoke Dismount-WindowsImage -ModuleName CleanupImage -Times 1 -Exactly -ParameterFilter {
            $Path -eq $offline -and $Discard -and -not $Save
        }
        Test-Path -LiteralPath $serviceReceipt | Should -BeFalse
        Get-FixtureHash $stock | Should -Be $original
    }

    It 'refuses a serviced-WIM checksum mismatch without exporting a payload' {
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        Invoke-CleanupOffline -WorkRoot $root -RemoveApp 'Microsoft.BingWeather'
        [IO.File]::AppendAllText($working, 'modified')
        { Export-CleanupPayload -WorkRoot $root -Format Wim } | Should -Throw '*does not match its receipt*'
        Should -Invoke Export-WindowsImage -ModuleName CleanupImage -Times 0 -Exactly
        Test-Path -LiteralPath $payloadReceipt | Should -BeFalse
    }

    It 'rejects an unexpected reopened inventory even with matching image metadata and checksums' {
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        Invoke-CleanupOffline -WorkRoot $root -RemoveApp 'Microsoft.BingWeather'
        Export-CleanupPayload -WorkRoot $root -Format Wim
        $case.Fault = 'FinalApps'
        { Test-OfflineCleanupImage -WorkRoot $root } | Should -Throw '*Unexpected change in provisioned apps*'
        $case.Saves | Should -Be 1
        $case.Discards | Should -Be 2
        Test-Path -LiteralPath $finalReceipt | Should -BeFalse
    }

    It 'requires image index 1, exact edition, architecture, language, and version: <property>' -ForEach @(
        @{ property = 'ImageName'; value = 'Windows 11 Pro N' }
        @{ property = 'Architecture'; value = 12 }
        @{ property = 'Languages'; value = @('en-US', 'fr-FR') }
        @{ property = 'Version'; value = '10.0.1.0' }
        @{ property = 'Indices'; value = @(1,2) }
        @{ property = 'Indices'; value = @(2) }
    ) {
        if ($property -eq 'Indices') { $case.Indices = $value } else { $case.Image[$property] = $value }
        $errorText = if ($property -eq 'Indices') { '*image at index 1*' } else { '*cleanup image*' }
        { Test-OfflineCleanupImage -WorkRoot $root -Stock } | Should -Throw $errorText
        Should -Invoke Mount-WindowsImage -ModuleName CleanupImage -Times 0 -Exactly
        Test-Path -LiteralPath (Join-Path $root 'stock-inventory.json') | Should -BeFalse
    }

    It 'preserves the original Save error and handles only its own remaining mount: <fault>' -ForEach @(
        @{ fault = 'Save'; ownedDiscards = 1 }
        @{ fault = 'SaveForeign'; ownedDiscards = 0 }
        @{ fault = 'SaveAndDiscardFailure'; ownedDiscards = 1 }
    ) {
        Test-OfflineCleanupImage -WorkRoot $root -Stock
        $case.Fault = $fault
        { Invoke-CleanupOffline -WorkRoot $root -RemoveApp 'Microsoft.BingWeather' } | Should -Throw '*Private Save failed*'
        Should -Invoke Dismount-WindowsImage -ModuleName CleanupImage -Times 1 -Exactly -ParameterFilter {
            $Path -eq $offline -and $Save -and $CheckIntegrity
        }
        Should -Invoke Dismount-WindowsImage -ModuleName CleanupImage -Times $ownedDiscards -Exactly -ParameterFilter {
            $Path -eq $offline -and $Discard
        }
        Test-Path -LiteralPath $serviceReceipt | Should -BeFalse
        Get-FixtureHash $stock | Should -Be $original
    }

    Context 'Recovery-compressed ESD' {
        BeforeEach {
            $fixtureTool = Join-Path $root 'fixture DISM.exe'
            Mock -ModuleName CleanupImage Get-CleanupDismPath { $fixtureTool }
            Mock -ModuleName CleanupImage Get-AuthenticodeSignature {
                if ($LiteralPath -ne $fixtureTool) { throw 'Unexpected signature path' }
                $status = if ($case.Fault -eq 'Unsigned') { 'NotSigned' } else { 'Valid' }
                $subject = if ($case.Fault -eq 'DifferentSigner') { 'CN=Other Publisher, O=Other Corporation, C=US' }
                           else { 'CN=Microsoft Windows, O=Microsoft Corporation, C=US' }
                [pscustomobject]@{ Status = $status; SignerCertificate = [pscustomobject]@{ Subject = $subject } }
            }
            Mock -ModuleName CleanupImage Invoke-CleanupDism {
                if ($Tool -ne $fixtureTool -or $case.Mount -or -not [IO.File]::Exists($wim)) {
                    throw 'Unexpected ESD fixture request'
                }
                foreach ($argument in '/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:1',
                    "/DestinationImageFile:$esd", '/Compress:recovery', '/CheckIntegrity', "/ScratchDir:$scratch") {
                    if ($argument -cnotin $Arguments) { throw "Missing ESD argument: $argument" }
                }
                if ($case.Fault -eq 'NotSmaller') { [IO.File]::Copy($wim, $esd) }
                else { [IO.File]::WriteAllText($esd, 'ESD') }
                if ($case.Fault -eq 'NativeExit') { return 9 }
                return 0
            }
            Test-OfflineCleanupImage -WorkRoot $root -Stock
            Invoke-CleanupOffline -WorkRoot $root -RemoveApp 'Microsoft.BingWeather'
        }

        It 'uses only the trusted tool, records a smaller ESD, and verifies the re-exported WIM inventory' {
            Export-CleanupPayload -WorkRoot $root -Format Esd
            Test-OfflineCleanupImage -WorkRoot $root
            $receipt = Read-CleanupReceipt 'payload'
            $receipt.Format | Should -Be 'Esd'
            $receipt.PayloadBytes | Should -BeLessThan $receipt.WimBytes
            $receipt.PayloadSha256 | Should -Be (Get-FixtureHash $esd)
            $receipt.CheckImageSha256 | Should -Be (Get-FixtureHash $roundtrip)
            Should -Invoke Invoke-CleanupDism -ModuleName CleanupImage -Times 1 -Exactly
            Should -Invoke Export-WindowsImage -ModuleName CleanupImage -Times 1 -Exactly -ParameterFilter {
                $SourceImagePath -eq $esd -and $DestinationImagePath -eq $roundtrip
            }
            Should -Invoke Mount-WindowsImage -ModuleName CleanupImage -Times 1 -Exactly -ParameterFilter {
                $ImagePath -eq $roundtrip -and $ReadOnly
            }
            (Read-CleanupReceipt 'final-inventory').Apps.PackageName | Should -Contain $store
        }

        It 'never invokes an untrusted tool: <fault>' -ForEach @(
            @{ fault = 'Unsigned' }
            @{ fault = 'DifferentSigner' }
        ) {
            $case.Fault = $fault
            { Export-CleanupPayload -WorkRoot $root -Format Esd } | Should -Throw '*Microsoft signed native DISM*'
            Should -Invoke Invoke-CleanupDism -ModuleName CleanupImage -Times 0 -Exactly
            Test-Path -LiteralPath $esd | Should -BeFalse
            Test-Path -LiteralPath $payloadReceipt | Should -BeFalse
        }

        It 'withholds a payload receipt when the ESD or check WIM fails verification: <fault>' -ForEach @(
            @{ fault = 'NativeExit'; errorText = '*ESD export failed (9)*'; roundtripCreated = $false }
            @{ fault = 'NotSmaller'; errorText = '*did not reduce the WIM*'; roundtripCreated = $false }
            @{ fault = 'RoundtripMetadata'; errorText = '*cleanup image*'; roundtripCreated = $true }
        ) {
            $case.Fault = $fault
            { Export-CleanupPayload -WorkRoot $root -Format Esd } | Should -Throw $errorText
            Test-Path -LiteralPath $roundtrip | Should -Be $roundtripCreated
            Test-Path -LiteralPath $payloadReceipt | Should -BeFalse
        }

        It 'never replaces an existing ESD or check WIM: <name>' -ForEach @(
            @{ name = 'install.esd' }
            @{ name = 'roundtrip.wim' }
        ) {
            $path = Join-Path $root $name
            [IO.File]::WriteAllText($path, 'previous file')
            { Export-CleanupPayload -WorkRoot $root -Format Esd } | Should -Throw '*must be new*'
            [IO.File]::ReadAllText($path) | Should -Be 'previous file'
            Should -Invoke Invoke-CleanupDism -ModuleName CleanupImage -Times 0 -Exactly
            Test-Path -LiteralPath $payloadReceipt | Should -BeFalse
        }
    }
}
