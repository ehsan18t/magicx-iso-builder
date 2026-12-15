#Requires -Version 5.1
Set-StrictMode -Version Latest

function Resolve-RepackPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [switch] $Source
    )

    # GetFullPath alone would silently resolve drive-relative paths against process state.
    $windows = [IO.Path]::DirectorySeparatorChar -eq '\'
    if (($windows -and $Path -notmatch '^[A-Za-z]:[\\/]') -or
        (-not $windows -and $Path -notmatch '^/(?!/)')) {
        throw "Expected an absolute local path: $Path"
    }
    $root = [IO.Path]::GetPathRoot($Path)
    if ($windows -and [IO.DriveInfo]::new($root).DriveType -notin 'Fixed', 'Removable') {
        throw "Expected a local disk: $root"
    }

    $full = [IO.Path]::GetFullPath($Path)
    $current = $root
    foreach ($piece in ($full.Substring($root.Length) -split '[\\/]')) {
        if (-not $piece) { continue }
        if ($piece -match '[<>:"|?*\x00-\x1f]|[ .]\z') { throw "Invalid path component: $piece" }
        $current = [IO.Path]::Combine($current, $piece)
        try { $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] {
            if ($Source) { throw "Source ISO not found: $Path" }
            continue
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Use a path without links or junctions: $current"
        }
        if (-not $item.PSIsContainer -and (-not $Source -or $current -ne $full)) {
            throw "Expected a directory, found a file: $current"
        }
    }
    return $full
}

function Get-RepackPlan {
    <#
    .SYNOPSIS
        Check a resolved build config without creating directories, mounting or changing media.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [hashtable] $Settings)

    $hash = [string]$Settings['source']['sha256']
    if ($hash -notmatch '\A[0-9A-Fa-f]{64}\z') {
        throw 'Set source.sha256 to the 64-digit SHA-256 published for the selected official ISO.'
    }
    $source = Resolve-RepackPath -Path $Settings['source']['isoPath'] -Source
    $file = Get-Item -LiteralPath $source -Force -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Extension -ine '.iso' -or $file.Length -eq 0) {
        throw 'The source must be a nonempty .iso file.'
    }
    $work = Resolve-RepackPath -Path $Settings['build']['workDirectory']
    $out = Resolve-RepackPath -Path $Settings['output']['directory']
    $name = [string]$Settings['output']['isoName']
    $label = [string]$Settings['output']['volumeLabel']
    if ($name -notmatch '\A[^<>:"/\\|?*\x00-\x1f]+\.iso\z' -or
        $name -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]) *\.' -or $name -ne $name.Trim()) {
        throw 'output.isoName must be a single valid .iso file name.'
    }
    if ($label -notmatch '\A[A-Za-z0-9_.-]{1,32}\z') {
        throw 'output.volumeLabel must be 1-32 ASCII letters, digits, dots, underscores or hyphens.'
    }

    $iso = [IO.Path]::Combine($out, $name)
    $report = "$iso.report.json"
    foreach ($target in $iso, $report) {
        if ($target -eq $source) { throw 'The output ISO cannot be the source ISO.' }
        if (Test-Path -LiteralPath $target -ErrorAction Stop) { throw "Output already exists: $target" }
        if ($work -eq $target -or $work.StartsWith($target + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Work directory conflicts with output: $target"
        }
    }
    $actual = (Get-FileHash -LiteralPath $source -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($actual -ne $hash) { throw "Source ISO SHA256 does not match config. Expected $hash, got $actual." }

    return [pscustomobject]@{
        SourceIso       = $source
        ExpectedHash    = $actual
        SourceLength    = $file.Length
        WorkDirectory   = $work
        OutputDirectory = $out
        OutputIso       = $iso
        ReportPath      = $report
        VolumeLabel     = $label
    }
}

Export-ModuleMember -Function Get-RepackPlan
