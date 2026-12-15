#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\BuildConfig.psm1') -Force
    $script:SchemaPath = Join-Path $script:ModuleRoot 'schema\config.schema.json'

    function New-MinimalConfig {
        param([hashtable] $Override = @{})
        $c = @{
            source   = @{ isoPath = 'C:\isos\win11.iso' }
            output   = @{ directory = '.\out' }
            editions = @{ keep = @('Windows 11 Pro') }
            catalog  = @{ profile = 'balanced' }
        }
        foreach ($k in $Override.Keys) { $c[$k] = $Override[$k] }
        return $c
    }

    function Write-ConfigFile {
        param([hashtable] $Config, [string] $Directory, [string] $Name = 'config.json')
        if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
        $path = Join-Path $Directory $Name
        Set-Content -LiteralPath $path -Value (ConvertTo-Json -InputObject $Config -Depth 20) -Encoding UTF8
        return $path
    }

    function Write-ProfileFile {
        param([string] $Directory, [string] $Name, [string[]] $Tiers, [string[]] $Include = @(), [string[]] $Exclude = @())
        if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
        $doc = @{ name = $Name; description = "test profile $Name"; tiers = $Tiers; include = $Include; exclude = $Exclude }
        $path = Join-Path $Directory "$Name.json"
        Set-Content -LiteralPath $path -Value (ConvertTo-Json -InputObject $doc -Depth 10) -Encoding UTF8
        return $path
    }
}

Describe 'Import-BuildConfig validation' {

    It 'loads a minimal valid config' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $path = Write-ConfigFile -Config (New-MinimalConfig) -Directory $dir

        $cfg = Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath

        $cfg['editions']['keep'][0] | Should -Be 'Windows 11 Pro'
    }

    It 'names the config file when validation fails' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig
        $bad.Remove('editions')
        $path = Write-ConfigFile -Config $bad -Directory $dir -Name 'broken.json'

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*broken.json*'
    }

    It 'names the missing section' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig
        $bad.Remove('source')
        $path = Write-ConfigFile -Config $bad -Directory $dir

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*source*'
    }

    It 'rejects an unknown top-level property' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig -Override @{ editons = @{ keep = @('x') } }
        $path = Write-ConfigFile -Config $bad -Directory $dir

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*editons*'
    }

    It 'rejects an unknown property inside a section' {
        # Typo detection is the whole reason additionalProperties is false in the schema:
        # a misspelled key would otherwise be silently ignored and the setting never applied.
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig
        $bad['output'] = @{ directory = '.\out'; isoNmae = 'typo.iso' }
        $path = Write-ConfigFile -Config $bad -Directory $dir

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*isoNmae*'
    }

    It 'rejects an invalid packaging mode' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig -Override @{ packaging = @{ mode = 'squashfs' } }
        $path = Write-ConfigFile -Config $bad -Directory $dir

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*squashfs*'
    }

    It 'rejects an empty editions keep list' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $bad = New-MinimalConfig -Override @{ editions = @{ keep = @() } }
        $path = Write-ConfigFile -Config $bad -Directory $dir

        { Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath } | Should -Throw
    }

    It 'throws naming the file when the config does not exist' {
        { Import-BuildConfig -Path (Join-Path $TestDrive 'absent.json') -SchemaPath $script:SchemaPath } |
            Should -Throw -ExpectedMessage '*absent.json*'
    }
}

Describe 'Import-BuildConfig defaults' {

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $script:Path = Write-ConfigFile -Config (New-MinimalConfig) -Directory $script:Dir
        $script:Cfg = Import-BuildConfig -Path $script:Path -SchemaPath $script:SchemaPath
    }

    It 'defaults packaging mode to the mountable one' {
        # wim-max, not esd: the result stays inspectable and re-serviceable.
        $script:Cfg['packaging']['mode'] | Should -Be 'wim-max'
    }

    It 'defaults resume to on' {
        $script:Cfg['build']['resume'] | Should -BeTrue
    }

    It 'defaults ResetBase to on, since it is where the size reduction comes from' {
        $script:Cfg['cleanup']['resetBase'] | Should -BeTrue
    }

    It 'defaults WinRE servicing to on rather than deleting it' {
        $script:Cfg['winre']['service'] | Should -BeTrue
    }

    It 'defaults the hardware check bypass to off' {
        $script:Cfg['unattend']['bypassHardwareChecks'] | Should -BeFalse
    }

    It 'defaults offline assertions to on' {
        $script:Cfg['verify']['offlineAssertions'] | Should -BeTrue
    }

    It 'does not overwrite a value the config actually set' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $path = Write-ConfigFile -Config (New-MinimalConfig -Override @{ packaging = @{ mode = 'esd' } }) -Directory $dir

        (Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath)['packaging']['mode'] | Should -Be 'esd'
    }

    It 'keeps a false the config set, rather than replacing it with a true default' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $path = Write-ConfigFile -Config (New-MinimalConfig -Override @{ cleanup = @{ resetBase = $false } }) -Directory $dir

        (Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath)['cleanup']['resetBase'] | Should -BeFalse
    }
}

Describe 'Resolve-BuildPath' {

    It 'resolves a relative path against the base directory' {
        $base = Join-Path $TestDrive 'project'

        Resolve-BuildPath -Path '.\out' -BaseDirectory $base | Should -Be (Join-Path $base 'out')
    }

    It 'leaves an absolute path alone' {
        Resolve-BuildPath -Path 'C:\isos\win11.iso' -BaseDirectory (Join-Path $TestDrive 'project') |
            Should -Be 'C:\isos\win11.iso'
    }

    It 'does not resolve a drive-relative name against ambient process state' {
        { Resolve-BuildPath -Path 'C:source.iso' -BaseDirectory (Join-Path $TestDrive 'project') } |
            Should -Throw '*drive-relative*'
    }

    It 'does not require the path to exist yet' {
        $base = Join-Path $TestDrive 'project'

        { Resolve-BuildPath -Path '.\does\not\exist' -BaseDirectory $base } | Should -Not -Throw
    }

    It 'resolves every path in a config against the base directory' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        $path = Write-ConfigFile -Config (New-MinimalConfig) -Directory $dir
        $cfg = Import-BuildConfig -Path $path -SchemaPath $script:SchemaPath
        $base = Join-Path $TestDrive 'project'

        $resolved = Resolve-BuildConfigPath -Config $cfg -BaseDirectory $base

        $resolved['output']['directory'] | Should -Be (Join-Path $base 'out')
        [System.IO.Path]::IsPathRooted($resolved['build']['workDirectory']) | Should -BeTrue
        [System.IO.Path]::IsPathRooted($resolved['catalog']['directory']) | Should -BeTrue
    }
}

Describe 'Import-CatalogProfile' {

    It 'reads the tiers, include and exclude lists' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        Write-ProfileFile -Directory $dir -Name 'balanced' -Tiers @('safe', 'moderate') -Include @('a') -Exclude @('b') | Out-Null

        $p = Import-CatalogProfile -ProfilesDirectory $dir -Name 'balanced'

        ($p.Tiers -join ',') | Should -Be 'safe,moderate'
        ($p.Include -join ',') | Should -Be 'a'
        ($p.Exclude -join ',') | Should -Be 'b'
    }

    It 'returns empty include and exclude lists rather than null when the profile omits them' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $doc = @{ name = 'bare'; tiers = @('safe') }
        Set-Content -LiteralPath (Join-Path $dir 'bare.json') -Value (ConvertTo-Json $doc -Depth 10) -Encoding UTF8

        $p = Import-CatalogProfile -ProfilesDirectory $dir -Name 'bare'

        @($p.Include).Count | Should -Be 0
        @($p.Exclude).Count | Should -Be 0
    }

    It 'throws naming the profile and listing what is available' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        Write-ProfileFile -Directory $dir -Name 'safe' -Tiers @('safe') | Out-Null

        { Import-CatalogProfile -ProfilesDirectory $dir -Name 'nonexistent' } |
            Should -Throw -ExpectedMessage '*nonexistent*'
    }

    It 'lists the available profiles in the failure message' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        Write-ProfileFile -Directory $dir -Name 'safe' -Tiers @('safe') | Out-Null

        { Import-CatalogProfile -ProfilesDirectory $dir -Name 'nope' } |
            Should -Throw -ExpectedMessage '*safe*'
    }

    It 'preserves an explicitly empty tier list without a hidden default' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        Write-ProfileFile -Directory $dir -Name 'empty' -Tiers @() | Out-Null

        $p = Import-CatalogProfile -ProfilesDirectory $dir -Name 'empty'
        $p.Tiers.Count | Should -Be 0
    }
}

Describe 'Assert-FreeSpace' {

    It 'passes when the requirement is trivially met' {
        { Assert-FreeSpace -Path $TestDrive -RequiredGb 0 } | Should -Not -Throw
    }

    It 'throws naming the shortfall when there is not enough room' {
        # Preflight has to fail here rather than forty minutes in, halfway through an export.
        { Assert-FreeSpace -Path $TestDrive -RequiredGb 100000000 } |
            Should -Throw -ExpectedMessage '*100000000*'
    }

    It 'reports the drive it checked' {
        { Assert-FreeSpace -Path $TestDrive -RequiredGb 100000000 } | Should -Throw -ExpectedMessage '*GB*'
    }
}
