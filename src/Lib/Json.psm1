<#
.SYNOPSIS
    JSON helpers and a dependency-free JSON Schema subset validator.

.DESCRIPTION
    Windows PowerShell 5.1 has no Test-Json (it arrived in PowerShell 6.1), and the build
    target is 5.1. Rather than take a Newtonsoft.Json.Schema binary dependency or force
    PowerShell 7 onto the build host, this module implements the subset of JSON Schema that
    the catalog and config files actually use, reading the same schema/*.json files so
    editors still get completion from the $schema key.

    Supported keywords:
        $ref (local, #/definitions/... and #/$defs/...)
        type (including type arrays for nullables), const, enum
        required, properties, additionalProperties (false only)
        pattern, minLength, maxLength
        minimum, maximum
        minItems, maxItems, items
        allOf, oneOf

    Deliberately unsupported: anyOf, not, patternProperties, dependencies, remote $ref,
    format. If a schema file starts needing one of those, add it here with a test first
    rather than working around it in the schema.
#>

Set-StrictMode -Version Latest

$script:NumericTypes = @(
    [int], [long], [double], [decimal], [single],
    [byte], [sbyte], [int16], [uint16], [uint32], [uint64]
)

function Test-IsJsonNumber {
    <#
    .SYNOPSIS
        True when the value is a JSON number. Booleans are excluded, which PowerShell's
        own numeric coercion would otherwise let through.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] $Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return $false }
    foreach ($t in $script:NumericTypes) {
        if ($Value.GetType() -eq $t) { return $true }
    }
    return $false
}

function Test-IsJsonInteger {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] $Value)

    if (-not (Test-IsJsonNumber -Value $Value)) { return $false }
    $d = [double]$Value
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $false }
    return ($d -eq [Math]::Truncate($d))
}

function Get-JsonTypeName {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] $Value)

    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return 'boolean' }
    if ($Value -is [string]) { return 'string' }
    if (Test-IsJsonInteger -Value $Value) { return 'integer' }
    if (Test-IsJsonNumber -Value $Value) { return 'number' }
    if ($Value -is [System.Collections.IDictionary]) { return 'object' }
    if ($Value -is [System.Collections.IEnumerable]) { return 'array' }
    return $Value.GetType().Name
}

function Test-JsonTypeMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()] $Value,
        [string[]] $Types
    )

    foreach ($t in $Types) {
        switch ($t) {
            'null' { if ($null -eq $Value) { return $true } }
            'boolean' { if ($Value -is [bool]) { return $true } }
            'string' { if ($Value -is [string]) { return $true } }
            'integer' { if (Test-IsJsonInteger -Value $Value) { return $true } }
            'number' { if (Test-IsJsonNumber -Value $Value) { return $true } }
            'object' { if ($Value -is [System.Collections.IDictionary]) { return $true } }
            'array' {
                if ($null -ne $Value -and $Value -isnot [string] -and
                    $Value -isnot [System.Collections.IDictionary] -and
                    $Value -is [System.Collections.IEnumerable]) { return $true }
            }
            default { throw "Unsupported schema type '$t'." }
        }
    }
    return $false
}

function ConvertTo-HashtableDeep {
    <#
    .SYNOPSIS
        Converts ConvertFrom-Json output (nested PSCustomObject) into nested hashtables.

    .DESCRIPTION
        Windows PowerShell 5.1's ConvertFrom-Json has no -AsHashtable. Nulls are preserved
        as present keys with null values, and empty arrays stay empty arrays rather than
        collapsing to null, both of which matter when the result is validated or diffed.
    #>
    [CmdletBinding()]
    param([AllowNull()] $InputObject)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [string]) { return $InputObject }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($key in @($InputObject.Keys)) {
            $out[[string]$key] = ConvertTo-HashtableDeep -InputObject $InputObject[$key]
        }
        return $out
    }

    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $out = @{}
        foreach ($p in @($InputObject.PSObject.Properties)) {
            $out[[string]$p.Name] = ConvertTo-HashtableDeep -InputObject $p.Value
        }
        return $out
    }

    if ($InputObject -is [System.Collections.IEnumerable]) {
        $list = @()
        foreach ($item in $InputObject) {
            $list += , (ConvertTo-HashtableDeep -InputObject $item)
        }
        # Comma prevents the pipeline from unrolling the array, which would turn an empty
        # array into $null and a single-element array into a bare scalar.
        return , $list
    }

    return $InputObject
}

function Resolve-JsonSchemaRef {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Ref,
        [Parameter(Mandatory)] [hashtable] $Root
    )

    if ($Ref -notmatch '^#/') {
        throw "Only local schema references are supported; got '$Ref'."
    }

    $node = $Root
    foreach ($segment in ($Ref.Substring(2) -split '/')) {
        if ([string]::IsNullOrEmpty($segment)) { continue }
        $key = $segment.Replace('~1', '/').Replace('~0', '~')
        if ($node -isnot [System.Collections.IDictionary] -or -not $node.ContainsKey($key)) {
            throw "Schema reference '$Ref' could not be resolved (missing segment '$key')."
        }
        $node = $node[$key]
    }
    return $node
}

function Get-JsonSchemaViolation {
    <#
    .SYNOPSIS
        Recursive validation core. Private.

    .DESCRIPTION
        Returns violations UNWRAPPED, so an empty result emits nothing to the pipeline and
        recursive aggregation is a plain foreach. The public Test-JsonSchema wraps the
        final result with a comma so a single violation survives as an array element.
        Wrapping here instead would make every child recursion contribute its own empty
        array as a phantom element.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()] $Data,
        [AllowNull()] $Schema,
        [string] $Path = '',
        [Parameter(Mandatory)] [hashtable] $Root
    )

    $violations = New-Object System.Collections.Generic.List[string]
    $label = if ($Path) { $Path } else { '(root)' }

    if ($null -eq $Schema -or $Schema -isnot [System.Collections.IDictionary]) {
        return $violations.ToArray()
    }

    if ($Schema.ContainsKey('$ref')) {
        $target = Resolve-JsonSchemaRef -Ref $Schema['$ref'] -Root $Root
        return Get-JsonSchemaViolation -Data $Data -Schema $target -Path $Path -Root $Root
    }

    # --- type ---------------------------------------------------------------
    # A wrong type makes every other keyword meaningless, so report it and stop.
    if ($Schema.ContainsKey('type')) {
        $types = @($Schema['type'])
        if (-not (Test-JsonTypeMatch -Value $Data -Types $types)) {
            $violations.Add("${label}: expected type $($types -join ' or '), got $(Get-JsonTypeName -Value $Data)")
            return $violations.ToArray()
        }
    }

    # --- const and enum -----------------------------------------------------
    if ($Schema.ContainsKey('const')) {
        if ($Schema['const'] -ne $Data) {
            $violations.Add("${label}: expected the constant '$($Schema['const'])', got '$Data'")
        }
    }

    if ($Schema.ContainsKey('enum')) {
        $allowed = @($Schema['enum'])
        if ($allowed -notcontains $Data) {
            $violations.Add("${label}: value '$Data' is not one of: $($allowed -join ', ')")
        }
    }

    # --- strings ------------------------------------------------------------
    if ($Data -is [string]) {
        if ($Schema.ContainsKey('pattern') -and $Data -notmatch $Schema['pattern']) {
            $violations.Add("${label}: value '$Data' does not match pattern $($Schema['pattern'])")
        }
        if ($Schema.ContainsKey('minLength') -and $Data.Length -lt [int]$Schema['minLength']) {
            $violations.Add("${label}: string length $($Data.Length) is below minLength $($Schema['minLength'])")
        }
        if ($Schema.ContainsKey('maxLength') -and $Data.Length -gt [int]$Schema['maxLength']) {
            $violations.Add("${label}: string length $($Data.Length) exceeds maxLength $($Schema['maxLength'])")
        }
    }

    # --- numbers ------------------------------------------------------------
    if (Test-IsJsonNumber -Value $Data) {
        if ($Schema.ContainsKey('minimum') -and [double]$Data -lt [double]$Schema['minimum']) {
            $violations.Add("${label}: value $Data is below minimum $($Schema['minimum'])")
        }
        if ($Schema.ContainsKey('maximum') -and [double]$Data -gt [double]$Schema['maximum']) {
            $violations.Add("${label}: value $Data exceeds maximum $($Schema['maximum'])")
        }
    }

    # --- arrays -------------------------------------------------------------
    $isArray = ($null -ne $Data -and $Data -isnot [string] -and
        $Data -isnot [System.Collections.IDictionary] -and
        $Data -is [System.Collections.IEnumerable])

    if ($isArray) {
        $items = @($Data)
        if ($Schema.ContainsKey('minItems') -and $items.Count -lt [int]$Schema['minItems']) {
            $violations.Add("${label}: array has $($items.Count) item(s), minItems is $($Schema['minItems'])")
        }
        if ($Schema.ContainsKey('maxItems') -and $items.Count -gt [int]$Schema['maxItems']) {
            $violations.Add("${label}: array has $($items.Count) item(s), maxItems is $($Schema['maxItems'])")
        }
        if ($Schema.ContainsKey('items')) {
            for ($i = 0; $i -lt $items.Count; $i++) {
                foreach ($x in Get-JsonSchemaViolation -Data $items[$i] -Schema $Schema['items'] -Path "$Path[$i]" -Root $Root) {
                    $violations.Add($x)
                }
            }
        }
    }

    # --- objects ------------------------------------------------------------
    if ($Data -is [System.Collections.IDictionary]) {
        $declared = @()
        if ($Schema.ContainsKey('properties') -and $Schema['properties'] -is [System.Collections.IDictionary]) {
            $declared = @($Schema['properties'].Keys)
        }

        if ($Schema.ContainsKey('required')) {
            foreach ($req in @($Schema['required'])) {
                if (-not $Data.ContainsKey($req)) {
                    $childPath = if ($Path) { "$Path.$req" } else { "$req" }
                    $violations.Add("${childPath}: required property is missing")
                }
            }
        }

        foreach ($propName in $declared) {
            if (-not $Data.ContainsKey($propName)) { continue }
            $childPath = if ($Path) { "$Path.$propName" } else { "$propName" }
            foreach ($x in Get-JsonSchemaViolation -Data $Data[$propName] -Schema $Schema['properties'][$propName] -Path $childPath -Root $Root) {
                $violations.Add($x)
            }
        }

        if ($Schema.ContainsKey('additionalProperties') -and $Schema['additionalProperties'] -eq $false) {
            foreach ($key in @($Data.Keys)) {
                if ($declared -notcontains $key) {
                    $childPath = if ($Path) { "$Path.$key" } else { "$key" }
                    $violations.Add("${childPath}: property '$key' is not allowed here")
                }
            }
        }
    }

    # --- combinators --------------------------------------------------------
    if ($Schema.ContainsKey('allOf')) {
        foreach ($branch in @($Schema['allOf'])) {
            foreach ($x in Get-JsonSchemaViolation -Data $Data -Schema $branch -Path $Path -Root $Root) {
                $violations.Add($x)
            }
        }
    }

    if ($Schema.ContainsKey('oneOf')) {
        $branches = @($Schema['oneOf'])
        $matched = 0
        $closest = @()
        foreach ($branch in $branches) {
            $bv = @(Get-JsonSchemaViolation -Data $Data -Schema $branch -Path $Path -Root $Root)
            if ($bv.Count -eq 0) {
                $matched++
            }
            elseif ($closest.Count -eq 0 -or $bv.Count -lt $closest.Count) {
                $closest = $bv
            }
        }
        if ($matched -ne 1) {
            $detail = if ($matched -eq 0 -and $closest.Count -gt 0) { " Closest shape reported: $($closest[0])" } else { '' }
            $violations.Add("${label}: does not match exactly one of the $($branches.Count) allowed shapes (matched $matched).$detail")
        }
    }

    return $violations.ToArray()
}

function Test-JsonSchema {
    <#
    .SYNOPSIS
        Validates data against a JSON Schema subset and returns human-readable violations.

    .OUTPUTS
        An array of strings, empty when the data is valid. Each string is
        "<path>: <what is wrong>", where path is dotted for objects and bracketed for
        array indices, for example "entries[3].applies.minBuild".
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowNull()] $Data,
        [Parameter(Mandatory)] [AllowNull()] $Schema,
        [string] $Path = ''
    )

    $normalisedSchema = ConvertTo-HashtableDeep -InputObject $Schema
    if ($normalisedSchema -isnot [hashtable]) { throw 'Schema must be a JSON object.' }
    $normalisedData = ConvertTo-HashtableDeep -InputObject $Data

    # Returned unwrapped, so that @(Test-JsonSchema ...) reports the real violation count.
    # Wrapping with a comma here would make every call site see exactly one element no
    # matter how many violations there were. Callers that index the result should wrap it
    # themselves, because PowerShell hands back a bare string rather than a one-element
    # array when there is exactly one violation.
    return @(Get-JsonSchemaViolation -Data $normalisedData -Schema $normalisedSchema -Path $Path -Root $normalisedSchema)
}

function Assert-UniqueJsonObject {
    param([string] $Raw)
    if (-not $Raw.TrimStart().StartsWith('{')) { throw 'Expected a JSON object at the root.' }

    # Windows PowerShell and modern PowerShell accept different JSON extensions.
    # Check standard lexical tokens and detect duplicate keys before conversion
    # loses them. ConvertFrom-Json still owns the actual structure and data types.
    $scopes = [Collections.Generic.Stack[object]]::new()
    $keySuffix = [regex]'\G[ \t\r\n]*:'
    $trailingComma = [regex]'\G[ \t\r\n]*[}\]]'
    $lex = '[{}\[\],:]|"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"|(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)(?=$|[ \t\r\n,}\]])'
    $end = 0
    $nameEnd = -1
    foreach ($token in [regex]::Matches($Raw, $lex)) {
        if ($Raw.Substring($end, $token.Index - $end) -match '[^ \t\r\n]') { throw 'Expected standard JSON tokens.' }
        $end = $token.Index + $token.Length
        $value = $token.Value
        if ($value -eq '{') {
            $scopes.Push([Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase))
        }
        elseif ($value -eq '[') { $scopes.Push($false) }
        elseif ($value -in '}', ']') {
            if ($scopes.Count) { [void]$scopes.Pop() }
        }
        elseif ($value -eq ',' -and $trailingComma.IsMatch($Raw, $end)) { throw 'Trailing JSON comma.' }
        elseif ($value -eq ':') {
            if ($nameEnd -lt 0 -or -not $keySuffix.IsMatch($Raw, $nameEnd)) { throw 'Expected a quoted JSON property name.' }
            $nameEnd = -1
        }
        elseif ($value.StartsWith('"') -and $scopes.Count -and
            $scopes.Peek() -is [Collections.Generic.HashSet[string]] -and $keySuffix.IsMatch($Raw, $end)) {
            $nameEnd = $end
            $name = if ($value.Contains('\')) {
                (ConvertFrom-Json -InputObject ('{"name":' + $value + '}') -ErrorAction Stop).name
            }
            else { $value.Substring(1, $value.Length - 2) }
            if (-not $scopes.Peek().Add($name)) { throw "Duplicate JSON property '$name'." }
        }
    }
    if ($Raw.Substring($end) -match '[^ \t\r\n]') { throw 'Expected standard JSON tokens.' }
}

function Read-JsonFile {
    <#
    .SYNOPSIS
        Reads a JSON file into nested hashtables, naming the file on a parse failure.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path, [switch] $RequireUniqueObject)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "JSON file not found: $Path"
    }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "JSON file is empty: $Path"
    }

    try {
        if ($RequireUniqueObject) { Assert-UniqueJsonObject -Raw $raw }
        $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    }
    catch {
        throw "Failed to parse JSON in '$Path': $($_.Exception.Message)"
    }

    return ConvertTo-HashtableDeep -InputObject $obj
}

function Write-JsonFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowNull()] $InputObject,
        [int] $Depth = 20
    )

    # 5.1's ConvertTo-Json defaults to -Depth 2 and silently truncates past it.
    $json = ConvertTo-Json -InputObject $InputObject -Depth $Depth

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Set-Content -LiteralPath $Path -Value $json -Encoding UTF8
}

Export-ModuleMember -Function @(
    'ConvertTo-HashtableDeep',
    'Test-JsonSchema',
    'Read-JsonFile',
    'Write-JsonFile',
    'Test-IsJsonNumber',
    'Test-IsJsonInteger',
    'Get-JsonTypeName'
)
