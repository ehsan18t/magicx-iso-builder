BeforeAll {
    $tools = Join-Path $PSScriptRoot '..\..\tools\cleanup'
    $entry = Join-Path $tools 'Export-CleanPro.ps1'
    $hostModule = Import-Module (Join-Path $tools 'CleanupHost.psm1') -Force -PassThru

    # Local stand-ins never attach storage or call the system DISM module.
    function Get-DiskImage($ImagePath) { [pscustomobject]@{ Attached = $case.Attached } }
    function Mount-DiskImage($ImagePath, $StorageType, $Access, [switch] $PassThru) {
        $case.Mounts++
        if ($ImagePath -ne $case.Source -or $StorageType -ne 'ISO' -or $Access -ne 'ReadOnly' -or -not $PassThru) {
            throw 'Unexpected attachment request'
        }
        return $case.Disk
    }
    function Dismount-DiskImage($InputObject) {
        if ($InputObject -ne $case.Disk) { throw 'Unexpected detach' }
        $case.Detaches++
        if ($case.DetachError) { throw 'Cannot detach' }
        if ($case.ChangeSource) { [IO.File]::AppendAllText($case.Source, 'changed') }
    }
    function Get-WindowsImage($ImagePath, $Index) {
        if ($ImagePath -eq $case.Wim) {
            if ($null -eq $Index) { return $case.Editions }
            if ($Index -ne 3) { throw 'Wrong source index' }
            return [pscustomobject]$case.Pro
        }
        if ($ImagePath -ne $case.Export) { throw 'Unexpected image' }
        if ($null -eq $Index) { return $case.Layout }
        if ($Index -ne 1) { throw 'Wrong destination index' }
        return [pscustomobject]$case.Result
    }
    function Export-WindowsImage($SourceImagePath, $SourceIndex, $DestinationImagePath, $CompressionType,
        [switch] $CheckIntegrity, $LogPath, $ScratchDirectory) {
        $case.Exports++
        if ($SourceImagePath -ne $case.Wim -or $SourceIndex -ne 3 -or $DestinationImagePath -ne $case.Export -or
            $CompressionType -ne 'Max' -or -not $CheckIntegrity) { throw 'Unexpected export arguments' }
        [IO.File]::WriteAllText($DestinationImagePath, 'only Pro')
    }
}

AfterAll { Remove-Module -ModuleInfo $hostModule }

Describe 'Clean Pro host path checks' {
    BeforeEach {
        Mock -ModuleName CleanupHost Get-CleanupDrive {
            [pscustomobject]@{ DriveType = 'Fixed'; DriveFormat = 'NTFS'; AvailableFreeSpace = 60GB }
        }
        Mock -ModuleName CleanupHost Get-Item {
            $attr = if ($LiteralPath -match '[\\/]junction$') { 'ReparsePoint' } else { 'Directory' }
            [pscustomobject]@{ PSIsContainer = $true; Attributes = [IO.FileAttributes]$attr }
        }
    }

    It 'refuses a junction above either the source or the new stage' {
        { Assert-CleanupPath -Path 'D:\parent\junction\media\stock.iso' } | Should -Throw '*junctions*'
        { Assert-CleanupPath -Path 'D:\parent\junction\work\new' -NewDirectory } | Should -Throw '*junctions*'
    }

    It 'refuses relative, network and traversal paths' {
        foreach ($path in 'relative.iso', '\\server\share\input.iso', 'D:\parent\..\file.iso') {
            { Assert-CleanupPath -Path $path } | Should -Throw
        }
    }

    It 'refuses an existing work folder or insufficient staging storage' {
        Mock -ModuleName CleanupHost Test-Path { $true }
        { Assert-CleanupPath -Path 'D:\work' -NewDirectory } | Should -Throw '*new staging*'
        { Assert-CleanupPath -Path 'D:\work' -NewDirectory -RequiredBytes 65GB } | Should -Throw '*free space*'
    }
}

Describe 'Export-CleanPro entry point with synthetic media' {
    BeforeEach {
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $folder = Join-Path $base 'stock media'
        $sources = (New-Item -Path (Join-Path $folder 'sources') -ItemType Directory -Force).FullName
        $work = Join-Path $base 'new working folder'
        $receipt = Join-Path $work 'export.json'
        $case = @{
            Source = Join-Path $base 'stock.iso'
            Wim = Join-Path $sources 'install.wim'
            Export = Join-Path $work 'pro.wim'
            Disk = [guid]::NewGuid()
            Attached = $false; DetachError = $false; ChangeSource = $false
            Mounts = 0; Detaches = 0; Exports = 0
            Editions = @(
                @{ ImageName = 'Windows 11 Home'; ImageIndex = 1 },
                @{ ImageName = 'Windows 11 Pro N'; ImageIndex = 2 },
                @{ ImageName = 'Windows 11 Pro'; ImageIndex = 3 }
            )
            Pro = @{
                ImageName = 'Windows 11 Pro'; EditionId = 'Professional'; ImageIndex = 3
                Architecture = 9; InstallationType = 'Client'; Languages = @('en-US'); Version = '10.0.26300.1'
            }
            Layout = @(@{ ImageIndex = 1 })
        }
        $case.Result = $case.Pro.Clone()
        $case.Result.ImageIndex = 1
        [IO.File]::WriteAllText($case.Source, 'original ISO')
        [IO.File]::WriteAllText($case.Wim, 'all editions')
        [IO.File]::WriteAllText((Join-Path $sources 'boot.wim'), 'boot')
        [IO.File]::WriteAllText((Join-Path $folder 'setup.exe'), 'setup')
        $options = @{
            SourceIso = $case.Source; Sha256 = (Get-FileHash -LiteralPath $case.Source).Hash; WorkRoot = $work
        }

        # Keep the already imported helpers in this scope so only host checks are substituted.
        Mock Import-Module {} -ParameterFilter { ($Name -join '') -like '*CleanupHost.psm1' }
        Mock Assert-CleanupPath {}
        Mock Get-MountedIsoRoot { $folder + [IO.Path]::DirectorySeparatorChar }
    }

    It 'selects the exact Pro edition, keeps Setup and boot bytes, and inventories the original WIM separately' {
        & $entry @options
        $case.Exports | Should -Be 1
        $case.Detaches | Should -Be 1
        Should -Invoke Assert-CleanupPath -Times 1 -Exactly -ParameterFilter { $Path -eq $case.Source -and -not $NewDirectory }
        Should -Invoke Assert-CleanupPath -Times 1 -Exactly -ParameterFilter { $Path -eq $work -and $NewDirectory -and $RequiredBytes -eq 55GB }
        [IO.File]::ReadAllText((Join-Path $work 'media\setup.exe')) | Should -Be 'setup'
        [IO.File]::ReadAllText((Join-Path $work 'media\sources\boot.wim')) | Should -Be 'boot'
        Test-Path -LiteralPath (Join-Path $work 'media\sources\install.wim') | Should -BeFalse
        $stock = Get-Content -Raw -LiteralPath (Join-Path $work 'source-files.json') | ConvertFrom-Json
        $stock.Count | Should -Be 3
        ($stock | Where-Object Path -eq 'sources/install.wim').Hash | Should -Be (Get-FileHash -LiteralPath $case.Wim).Hash
        $proof = Get-Content -Raw -LiteralPath $receipt | ConvertFrom-Json
        $proof.SourceIndex | Should -Be 3
        $proof.SourceEditionCount | Should -Be 3
        $proof.SourceSha256 | Should -Be $options.Sha256
        $proof.ExportSHA256 | Should -Be (Get-FileHash -LiteralPath $case.Export).Hash
    }

    It 'refuses a changed or already-mounted source without touching the attachment' {
        $case.Attached = $true
        { & $entry @options } | Should -Throw '*already mounted*'
        $case.Attached = $false
        [IO.File]::AppendAllText($case.Source, 'changed')
        { & $entry @options } | Should -Throw '*SHA-256 mismatch*'
        $case.Mounts | Should -Be 0
        $case.Detaches | Should -Be 0
        Test-Path -LiteralPath $work | Should -BeFalse
    }

    It 'rejects incompatible media before staging: <reason>' -ForEach @(
        @{ reason = 'mixed'; errorText = '*one install.wim*' }
        @{ reason = 'duplicate'; errorText = '*exactly one*' }
        @{ reason = 'architecture'; errorText = '*x64 Professional*' }
        @{ reason = 'languages'; errorText = '*en-US only*' }
    ) {
        switch ($reason) {
            mixed { [IO.File]::WriteAllText((Join-Path $sources 'install2.swm'), 'split part') }
            duplicate { $case.Editions += @{ ImageName = 'Windows 11 Pro'; ImageIndex = 4 } }
            architecture { $case.Pro.Architecture = 12 }
            languages { $case.Pro.Languages += 'fr-FR' }
        }
        { & $entry @options } | Should -Throw $errorText
        $case.Exports | Should -Be 0
        $case.Detaches | Should -Be 1
        Test-Path -LiteralPath $work | Should -BeFalse
    }

    It 'withholds the receipt on <reason>' -ForEach @(
        @{ reason = 'layout'; errorText = '*export layout*' }
        @{ reason = 'version'; errorText = '*mismatch: Version*' }
        @{ reason = 'detach'; errorText = '*Cannot detach*' }
        @{ reason = 'drift'; errorText = '*changed during export*' }
    ) {
        switch ($reason) {
            layout { $case.Layout += @{ ImageIndex = 2 } }
            version { $case.Result.Version = '10.0.26200.1' }
            detach { $case.DetachError = $true }
            drift { $case.ChangeSource = $true }
        }
        { & $entry @options } | Should -Throw $errorText
        $case.Exports | Should -Be 1
        $case.Detaches | Should -Be 1
        Test-Path -LiteralPath $receipt | Should -BeFalse
    }
}
