Set-StrictMode -Version Latest

function Get-CleanupAllowList {
    @(
        'Clipchamp.Clipchamp',
        'Microsoft.BingNews',
        'Microsoft.BingWeather',
        'Microsoft.GetHelp',
        'Microsoft.MicrosoftOfficeHub',
        'Microsoft.MicrosoftSolitaireCollection',
        'Microsoft.OutlookForWindows',
        'Microsoft.PowerAutomateDesktop',
        'Microsoft.Todos',
        'Microsoft.Windows.DevHome',
        'Microsoft.WindowsFeedbackHub',
        'Microsoft.YourPhone',
        'MSTeams'
    )
}

function Get-CleanupTargets {
    param([object[]] $Apps, [string[]] $RemoveApp)
    $allowed = @(Get-CleanupAllowList)
    if (-not $RemoveApp.Count -or @($RemoveApp | Where-Object { $_ -cnotin $allowed }).Count) {
        throw 'Choose one or more exact optional app IDs from the cleanup list.'
    }
    $targets = @($Apps | Where-Object { $_.DisplayName -cin $RemoveApp })
    if (-not $targets.Count) { throw 'None of the requested optional apps are provisioned.' }
    foreach ($app in $targets) {
        if (-not $app.PackageName.StartsWith($app.DisplayName + '_', [StringComparison]::Ordinal)) {
            throw "Package identity mismatch: $($app.DisplayName)"
        }
    }
    return $targets
}

function Assert-CleanupInventory {
    param($Before, $After, [string[]] $Removed)
    $expected = @($Before.Apps | Where-Object { $_.PackageName -cnotin $Removed } | ForEach-Object { $_.PackageName } | Sort-Object)
    $actual = @($After.Apps | ForEach-Object { $_.PackageName } | Sort-Object)
    if ($expected.Count + $Removed.Count -ne $Before.Apps.Count -or
        (Compare-Object -ReferenceObject $expected -DifferenceObject $actual -CaseSensitive)) {
        throw 'Unexpected change in provisioned apps.'
    }
    foreach ($group in 'Capabilities','Features','Packages') {
        if (-not $Before.$group.Count -or
            (Compare-Object -ReferenceObject $Before.$group -DifferenceObject $After.$group -CaseSensitive)) {
            throw "Unexpected Windows inventory: $group."
        }
    }
    foreach ($key in 'Windows\System32\Recovery\Winre.wim','Windows\System32\wuaueng.dll','Program Files\Windows Defender\MsMpEng.exe') {
        if (-not $Before.Protected.$key -or $After.Protected.$key -ne $Before.Protected.$key) { throw "Protected file changed: $key" }
    }
}

function Get-CleanupInventory {
    [CmdletBinding()]
    param([string] $Path, [string] $Scratch, [string] $Log)
    $opts = @{Path=$Path; ScratchDirectory=$Scratch; LogPath=$Log; ErrorAction='Stop'}
    $apps = @(Get-AppxProvisionedPackage @opts | Sort-Object PackageName | Select-Object DisplayName,PackageName)
    $packages = @(Get-WindowsPackage @opts | ForEach-Object { "$($_.PackageName)=$($_.PackageState)" } | Sort-Object)
    $features = @(Get-WindowsOptionalFeature @opts | ForEach-Object { "$($_.FeatureName)=$($_.State)" } | Sort-Object)
    $capabilities = @(Get-WindowsCapability @opts -LimitAccess | ForEach-Object { "$($_.Name)=$($_.State)" } | Sort-Object)
    $protected = [ordered]@{}
    foreach ($relative in @('Windows\System32\Recovery\Winre.wim', 'Windows\System32\wuaueng.dll', 'Program Files\Windows Defender\MsMpEng.exe')) {
        $file = Join-Path $Path $relative
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            $protected[$relative] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        }
    }
    if ($protected.Count -ne 3) { throw 'Missing recovery, Update, or Defender component in offline image.' }
    [pscustomobject]@{Apps=$apps; Packages=$packages; Features=$features; Capabilities=$capabilities; Protected=$protected}
}

function Get-CleanupDismPath {
    Join-Path ([Environment]::SystemDirectory) 'Dism.exe'
}

function Invoke-CleanupDism {
    param([string] $Tool, [string[]] $Arguments)
    & $Tool @Arguments | ForEach-Object { if ($_ -notmatch '^\[') { Write-Verbose $_ } }
    return $LASTEXITCODE
}

function Save-CleanupMount {
    param([hashtable] $Options, [string] $Image)
    try {
        Dismount-WindowsImage @Options -Save -CheckIntegrity | Out-Null
    }
    catch {
        $failure = $_
        try {
            $owned = @(Get-WindowsImage -Mounted -ErrorAction Stop | Where-Object {
                $_.Path -eq $Options.Path -and $_.ImagePath -eq $Image -and $_.ImageIndex -eq 1
            })
            if ($owned.Count -eq 1) { Dismount-WindowsImage @Options -Discard | Out-Null }
        }
        catch {
            Write-Warning "Could not discard the failed mount at $($Options.Path). No global cleanup attempted."
        }
        throw $failure
    }
}

function Invoke-CleanupOffline {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $WorkRoot, [Parameter(Mandatory)] [string[]] $RemoveApp)

    $ErrorActionPreference = 'Stop'
    $base = Join-Path $WorkRoot 'pro.wim'
    $copy = Join-Path $WorkRoot 'working.wim'
    $log = Join-Path $WorkRoot 'service.log'
    $scratch = Join-Path $WorkRoot 'scratch'
    $proof = Get-Content -LiteralPath (Join-Path $WorkRoot 'export.json') -Raw | ConvertFrom-Json
    $before = Get-Content -LiteralPath (Join-Path $WorkRoot 'stock-inventory.json') -Raw | ConvertFrom-Json
    $targets = @(Get-CleanupTargets -Apps $before.Apps -RemoveApp $RemoveApp)
    $removed = @($targets | ForEach-Object { $_.PackageName })
    $stage = (New-Item -ItemType Directory -Path (Join-Path $WorkRoot 'offline-apps')).FullName
    [IO.File]::Copy($base, $copy)
    if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne $proof.ExportSHA256) {
        throw 'Working WIM differs from verified Pro image.'
    }
    $opts = @{Path=$stage; LogPath=$log; ScratchDirectory=$scratch; ErrorAction='Stop'}
    Mount-WindowsImage @opts -ImagePath $copy -Index 1 -CheckIntegrity -Optimize | Out-Null
    $verified = $false
    try {
        $live = @(Get-AppxProvisionedPackage @opts)
        if ((Compare-Object -ReferenceObject $before.Apps.PackageName -DifferenceObject $live.PackageName -CaseSensitive)) {
            throw 'Unexpected initial app inventory in private mount.'
        }
        foreach ($app in $targets) {
            Write-Host "Offline only: removing $($app.DisplayName) from provisional image."
            $change = Remove-AppxProvisionedPackage @opts -PackageName $app.PackageName
            if ($change.RestartNeeded) { throw "Pending restart: $($app.DisplayName)" }
        }
        $after = Get-CleanupInventory -Path $stage -Scratch $scratch -Log $log
        Assert-CleanupInventory -Before $before -After $after -Removed $removed
        $verified = $true
    }
    finally {
        if ($verified) {
            Save-CleanupMount -Options $opts -Image $copy
        }
        else {
            Dismount-WindowsImage @opts -Discard | Out-Null
        }
    }
    [pscustomobject]@{
        Removed = $removed
        Absent = @($RemoveApp | Where-Object { $_ -cnotin $targets.DisplayName })
        BeforeCount = $before.Apps.Count
        AfterCount = $after.Apps.Count
        WorkingSha256 = (Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash
    } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $WorkRoot 'serviced.json') -Encoding UTF8
    Write-Host "Saved app changes to working WIM: $($before.Apps.Count) -> $($after.Apps.Count)."
}

function Assert-CleanProImage {
    [CmdletBinding()]
    param([string] $Path, [string] $Version)

    $images = @(Get-WindowsImage -ImagePath $Path -ErrorAction Stop)
    if ($images.Count -ne 1 -or $images[0].ImageIndex -ne 1) { throw 'Expected one image at index 1.' }
    $info = Get-WindowsImage -ImagePath $Path -Index 1 -ErrorAction Stop
    if ($info.ImageName -cne 'Windows 11 Pro' -or $info.EditionId -ne 'Professional' -or
        $info.Architecture -ne 9 -or $info.InstallationType -ne 'Client' -or
        (@($info.Languages) -join ',') -ne 'en-US' -or [string]$info.Version -ne $Version) {
        throw 'Unexpected edition, architecture, version, or language in cleanup image.'
    }
}

function Export-CleanupPayload {
    [CmdletBinding()]
    param([string] $WorkRoot, [ValidateSet('Wim','Esd')] [string] $Format = 'Esd')
    $ErrorActionPreference = 'Stop'
    $working = Join-Path $WorkRoot 'working.wim'
    $log = Join-Path $WorkRoot 'compress.log'
    $scratch = Join-Path $WorkRoot 'scratch'
    $receipt = Get-Content -LiteralPath (Join-Path $WorkRoot 'serviced.json') -Raw | ConvertFrom-Json
    $version = (Get-Content -LiteralPath (Join-Path $WorkRoot 'export.json') -Raw | ConvertFrom-Json).Version
    if ($receipt.WorkingSha256 -ne (Get-FileHash -LiteralPath $working -Algorithm SHA256).Hash) {
        throw 'Serviced WIM does not match its receipt.'
    }
    $max = Join-Path $WorkRoot 'install.wim'
    if (Test-Path -LiteralPath $max) { throw 'The optimized target must be new.' }
    Export-WindowsImage -SourceImagePath $working -SourceIndex 1 -DestinationImagePath $max -CompressionType Max -CheckIntegrity -ScratchDirectory $scratch -LogPath $log | Out-Null
    Assert-CleanProImage -Path $max -Version $version
    $wimBytes = (Get-Item -LiteralPath $max).Length
    Write-Host "Optimized Pro WIM: $wimBytes bytes."
    $payload = $max
    $verify = $max
    if ($Format -eq 'Esd') {
        $dism = Get-CleanupDismPath
        $signature = Get-AuthenticodeSignature -LiteralPath $dism
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation,') {
            throw 'Expected Microsoft signed native DISM.'
        }
        $payload = Join-Path $WorkRoot 'install.esd'
        $verify = Join-Path $WorkRoot 'roundtrip.wim'
        if ((Test-Path -LiteralPath $payload) -or (Test-Path -LiteralPath $verify)) { throw 'ESD and check WIM must be new files.' }
        $arguments = @('/English','/Export-Image',"/SourceImageFile:$max",'/SourceIndex:1',
            "/DestinationImageFile:$payload",'/Compress:recovery','/CheckIntegrity',"/LogPath:$log","/ScratchDir:$scratch")
        $code = Invoke-CleanupDism -Tool $dism -Arguments $arguments
        if ($code -ne 0) { throw "DISM ESD export failed ($code). See $log" }
        Assert-CleanProImage -Path $payload -Version $version
        $esdBytes = (Get-Item -LiteralPath $payload).Length
        if ($esdBytes -ge $wimBytes) { throw 'Recovery compression did not reduce the WIM.' }
        Write-Host "Pro ESD: $esdBytes bytes; re-exporting for independent verification."
        Export-WindowsImage -SourceImagePath $payload -SourceIndex 1 -DestinationImagePath $verify -CompressionType Max -CheckIntegrity -ScratchDirectory $scratch -LogPath $log | Out-Null
        Assert-CleanProImage -Path $verify -Version $version
    }
    $result = [ordered]@{
        Format = $Format
        WimBytes = $wimBytes
        PayloadBytes = (Get-Item -LiteralPath $payload).Length
        PayloadSha256 = (Get-FileHash -LiteralPath $payload -Algorithm SHA256).Hash
        CheckImageSha256 = (Get-FileHash -LiteralPath $verify -Algorithm SHA256).Hash
    }
    $result | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $WorkRoot 'payload.json') -Encoding UTF8
    Write-Host ($result | ConvertTo-Json)
}

function Test-OfflineCleanupImage {
    [CmdletBinding()]
    param([string] $WorkRoot, [switch] $Stock)

    $ErrorActionPreference = 'Stop'
    $dir = if ($Stock) { 'stock-inventory' } else { 'final-inventory' }
    $log = Join-Path $WorkRoot ($dir+'.log')
    $scratch = Join-Path $WorkRoot 'scratch'
    $baseline = Join-Path $WorkRoot 'stock-inventory.json'
    $export = Get-Content -LiteralPath (Join-Path $WorkRoot 'export.json') -Raw | ConvertFrom-Json
    if ($Stock) {
        $base = Join-Path $WorkRoot 'pro.wim'
        $expected = $export.ExportSHA256
    }
    else {
        $payload = Get-Content -LiteralPath (Join-Path $WorkRoot 'payload.json') -Raw | ConvertFrom-Json
        $base = if ($payload.Format -eq 'Esd') { Join-Path $WorkRoot 'roundtrip.wim' } else { Join-Path $WorkRoot 'install.wim' }
        $expected = $payload.CheckImageSha256
    }
    if ($expected -ne (Get-FileHash -LiteralPath $base -Algorithm SHA256).Hash) { throw 'Check WIM mismatch.' }
    Assert-CleanProImage -Path $base -Version $export.Version
    $stage = (New-Item -ItemType Directory -Path (Join-Path $WorkRoot $dir)).FullName
    $opts = @{Path=$stage; LogPath=$log; ScratchDirectory=$scratch; ErrorAction='Stop'}
    Mount-WindowsImage @opts -ImagePath $base -Index 1 -CheckIntegrity -ReadOnly | Out-Null
    try {
        $inventory = Get-CleanupInventory -Path $stage -Scratch $scratch -Log $log
        if (-not $Stock) {
            $before = Get-Content -LiteralPath $baseline -Raw | ConvertFrom-Json
            $service = Get-Content -LiteralPath (Join-Path $WorkRoot 'serviced.json') -Raw | ConvertFrom-Json
            Assert-CleanupInventory -Before $before -After $inventory -Removed $service.Removed
        }
    }
    finally {
        Dismount-WindowsImage @opts -Discard | Out-Null
    }
    $inventory | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $WorkRoot ($dir+'.json')) -Encoding UTF8
    Write-Host "Verified $dir with $($inventory.Apps.Count) provisioned apps."
}

Export-ModuleMember -Function Get-CleanupAllowList, Invoke-CleanupOffline, Export-CleanupPayload, Test-OfflineCleanupImage, Assert-CleanProImage
