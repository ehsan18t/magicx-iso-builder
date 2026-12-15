#Requires -Modules Pester

BeforeAll {
    $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModuleRoot 'src\Lib\Json.psm1') -Force
}

Describe 'ConvertTo-HashtableDeep' {

    It 'converts a nested PSCustomObject into nested hashtables' {
        $obj = '{"a":1,"b":{"c":"x"},"d":[{"e":true}]}' | ConvertFrom-Json
        $h = ConvertTo-HashtableDeep -InputObject $obj

        $h | Should -BeOfType ([hashtable])
        $h['a'] | Should -Be 1
        $h['b'] | Should -BeOfType ([hashtable])
        $h['b']['c'] | Should -Be 'x'
        , $h['d'] | Should -BeOfType ([System.Collections.IList])
        $h['d'][0]['e'] | Should -BeTrue
    }

    It 'leaves a null value as null rather than dropping the key' {
        $h = ConvertTo-HashtableDeep -InputObject ('{"a":null}' | ConvertFrom-Json)
        $h.ContainsKey('a') | Should -BeTrue
        $null -eq $h['a'] | Should -BeTrue
    }

    It 'preserves an empty array as an empty list, not null' {
        $h = ConvertTo-HashtableDeep -InputObject ('{"a":[]}' | ConvertFrom-Json)
        , $h['a'] | Should -BeOfType ([System.Collections.IList])
        @($h['a']).Count | Should -Be 0
    }
}

Describe 'Test-JsonSchema' {

    Context 'required and type' {

        BeforeAll {
            $script:Schema = @{
                type       = 'object'
                required   = @('id', 'count')
                properties = @{
                    id    = @{ type = 'string' }
                    count = @{ type = 'integer' }
                }
            }
        }

        It 'returns no violations for a valid object' {
            Test-JsonSchema -Data @{ id = 'a'; count = 3 } -Schema $script:Schema | Should -BeNullOrEmpty
        }

        It 'names the missing property and its path' {
            $v = @(Test-JsonSchema -Data @{ id = 'a' } -Schema $script:Schema)
            @($v).Count | Should -Be 1
            $v[0] | Should -BeLike '*count*'
            $v[0] | Should -BeLike '*required*'
        }

        It 'reports a type mismatch naming the expected type' {
            $v = @(Test-JsonSchema -Data @{ id = 'a'; count = 'three' } -Schema $script:Schema)
            @($v).Count | Should -Be 1
            $v[0] | Should -BeLike '*count*'
            $v[0] | Should -BeLike '*integer*'
        }

        It 'accepts an integer-valued double as an integer' {
            Test-JsonSchema -Data @{ id = 'a'; count = [double]3 } -Schema $script:Schema | Should -BeNullOrEmpty
        }

        It 'rejects a fractional value for an integer property' {
            $v = Test-JsonSchema -Data @{ id = 'a'; count = 3.5 } -Schema $script:Schema
            @($v).Count | Should -Be 1
        }
    }

    Context 'enum, const and pattern' {

        It 'rejects a value outside the enum and lists the allowed values' {
            $schema = @{ type = 'object'; properties = @{ tier = @{ enum = @('safe', 'moderate', 'aggressive') } } }
            $v = @(Test-JsonSchema -Data @{ tier = 'reckless' } -Schema $schema)
            @($v).Count | Should -Be 1
            $v[0] | Should -BeLike '*safe*'
            $v[0] | Should -BeLike '*reckless*'
        }

        It 'accepts a value inside the enum' {
            $schema = @{ type = 'object'; properties = @{ tier = @{ enum = @('safe', 'moderate') } } }
            Test-JsonSchema -Data @{ tier = 'safe' } -Schema $schema | Should -BeNullOrEmpty
        }

        It 'enforces const' {
            $schema = @{ type = 'object'; properties = @{ type = @{ const = 'registry' } } }
            Test-JsonSchema -Data @{ type = 'registry' } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ type = 'service' } -Schema $schema).Count | Should -Be 1
        }

        It 'enforces pattern against the whole string' {
            $schema = @{ type = 'object'; properties = @{ id = @{ type = 'string'; pattern = '^[a-z0-9-]+$' } } }
            Test-JsonSchema -Data @{ id = 'reg-telemetry-0' } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ id = 'Reg Telemetry' } -Schema $schema).Count | Should -Be 1
        }
    }

    Context 'additionalProperties' {

        It 'names an unexpected property when additionalProperties is false' {
            $schema = @{
                type                 = 'object'
                properties           = @{ id = @{ type = 'string' } }
                additionalProperties = $false
            }
            $v = @(Test-JsonSchema -Data @{ id = 'a'; typo = 1 } -Schema $schema)
            @($v).Count | Should -Be 1
            $v[0] | Should -BeLike '*typo*'
        }

        It 'allows unexpected properties when additionalProperties is absent' {
            $schema = @{ type = 'object'; properties = @{ id = @{ type = 'string' } } }
            Test-JsonSchema -Data @{ id = 'a'; extra = 1 } -Schema $schema | Should -BeNullOrEmpty
        }
    }

    Context 'numbers and arrays' {

        It 'enforces minimum and maximum' {
            $schema = @{ type = 'object'; properties = @{ start = @{ type = 'integer'; minimum = 0; maximum = 4 } } }
            Test-JsonSchema -Data @{ start = 4 } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ start = 5 } -Schema $schema).Count | Should -Be 1
            @(Test-JsonSchema -Data @{ start = -1 } -Schema $schema).Count | Should -Be 1
        }

        It 'enforces minItems' {
            $schema = @{ type = 'object'; properties = @{ keep = @{ type = 'array'; minItems = 1 } } }
            @(Test-JsonSchema -Data @{ keep = @() } -Schema $schema).Count | Should -Be 1
            Test-JsonSchema -Data @{ keep = @('en-US') } -Schema $schema | Should -BeNullOrEmpty
        }

        It 'validates each array item and reports the offending index' {
            $schema = @{
                type       = 'object'
                properties = @{ items = @{ type = 'array'; items = @{ type = 'string' } } }
            }
            $v = @(Test-JsonSchema -Data @{ items = @('a', 2, 'c') } -Schema $schema)
            @($v).Count | Should -Be 1
            # -Match, not -BeLike: in a -like pattern "[1]" is a character class, so
            # "*items[1]*" can never match the literal text "items[1]".
            $v[0] | Should -Match 'items\[1\]'
        }

        It 'enforces minLength and maxLength on strings' {
            $schema = @{ type = 'object'; properties = @{ reason = @{ type = 'string'; minLength = 10; maxLength = 20 } } }
            Test-JsonSchema -Data @{ reason = 'long enough here' } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ reason = 'short' } -Schema $schema).Count | Should -Be 1
            @(Test-JsonSchema -Data @{ reason = ('x' * 21) } -Schema $schema).Count | Should -Be 1
        }
    }

    Context 'allOf' {

        It 'reports violations from every allOf branch' {
            $schema = @{
                allOf = @(
                    @{ type = 'object'; required = @('a') },
                    @{ type = 'object'; required = @('b') }
                )
            }
            Test-JsonSchema -Data @{ a = 1; b = 2 } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{} -Schema $schema).Count | Should -Be 2
        }
    }

    Context '$ref and oneOf' {

        BeforeAll {
            $script:RefSchema = @{
                definitions = @{
                    tier = @{ enum = @('safe', 'moderate', 'aggressive') }
                }
                type        = 'object'
                required    = @('tier')
                properties  = @{ tier = @{ '$ref' = '#/definitions/tier' } }
            }
        }

        It 'resolves a local $ref' {
            Test-JsonSchema -Data @{ tier = 'safe' } -Schema $script:RefSchema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ tier = 'nope' } -Schema $script:RefSchema).Count | Should -Be 1
        }

        It 'accepts an object matching exactly one oneOf branch' {
            $schema = @{
                oneOf = @(
                    @{ type = 'object'; required = @('kind', 'data'); properties = @{ kind = @{ const = 'dword' }; data = @{ type = 'integer' } } },
                    @{ type = 'object'; required = @('kind', 'data'); properties = @{ kind = @{ const = 'string' }; data = @{ type = 'string' } } }
                )
            }
            Test-JsonSchema -Data @{ kind = 'dword'; data = 1 } -Schema $schema | Should -BeNullOrEmpty
            Test-JsonSchema -Data @{ kind = 'string'; data = 'x' } -Schema $schema | Should -BeNullOrEmpty
        }

        It 'rejects an object matching no oneOf branch' {
            $schema = @{
                oneOf = @(
                    @{ type = 'object'; required = @('kind'); properties = @{ kind = @{ const = 'dword' } } },
                    @{ type = 'object'; required = @('kind'); properties = @{ kind = @{ const = 'string' } } }
                )
            }
            @(Test-JsonSchema -Data @{ kind = 'binary' } -Schema $schema).Count | Should -BeGreaterThan 0
        }
    }

    Context 'path reporting' {

        It 'reports a nested violation with a dotted path' {
            $schema = @{
                type       = 'object'
                properties = @{
                    applies = @{
                        type       = 'object'
                        properties = @{ minBuild = @{ type = 'integer' } }
                    }
                }
            }
            $v = @(Test-JsonSchema -Data @{ applies = @{ minBuild = 'x' } } -Schema $schema)
            @($v).Count | Should -Be 1
            $v[0] | Should -BeLike '*applies.minBuild*'
        }
    }

    Context 'nullable via type arrays' {

        It 'accepts null when the type list includes null' {
            $schema = @{ type = 'object'; properties = @{ maxBuild = @{ type = @('integer', 'null') } } }
            Test-JsonSchema -Data @{ maxBuild = $null } -Schema $schema | Should -BeNullOrEmpty
            Test-JsonSchema -Data @{ maxBuild = 26100 } -Schema $schema | Should -BeNullOrEmpty
            @(Test-JsonSchema -Data @{ maxBuild = 'x' } -Schema $schema).Count | Should -Be 1
        }
    }
}

Describe 'Read-JsonFile' {

    It 'reads a file into nested hashtables' {
        $p = Join-Path $TestDrive 'a.json'
        '{"a":{"b":[1,2]}}' | Set-Content -Path $p -Encoding UTF8
        $h = Read-JsonFile -Path $p
        $h['a']['b'][1] | Should -Be 2
    }

    It 'throws a message naming the file when the JSON is malformed' {
        $p = Join-Path $TestDrive 'bad.json'
        '{"a":' | Set-Content -Path $p -Encoding UTF8
        { Read-JsonFile -Path $p } | Should -Throw -ExpectedMessage '*bad.json*'
    }
}

Describe 'Object-only config and catalog JSON' {
    It 'rejects <what> before accepting a lossy object' -ForEach @(
        @{ what = 'an array wrapped around the config'; raw = '[{"keep":["safe"]}]'; message = '*object at the root*' }
        @{ what = 'a repeated key'; raw = '{"catalog":{"exclude":["one"],"exclude":[]}}'; message = '*Duplicate JSON property*' }
        @{ what = 'an escaped equivalent key'; raw = '{"catalog":{"exclude":["one"],"exclu\u0064e":[]}}'; message = '*Duplicate JSON property*' }
        @{ what = 'a case-only alternate key'; raw = '{"catalog":{"exclude":["one"],"Exclude":[]}}'; message = '*Duplicate JSON property*' }
        @{ what = 'a comment hiding duplicate keys'; raw = '{"keep":1, /*[*/"keep":2}'; message = '*standard JSON tokens*' }
        @{ what = 'single-quoted names'; raw = "{'keep':1,'keep':2}"; message = '*standard JSON tokens*' }
        @{ what = 'an unquoted name'; raw = '{keep:1}'; message = '*standard JSON tokens*' }
        @{ what = 'a nonfinite number'; raw = '{"space":NaN}'; message = '*standard JSON tokens*' }
        @{ what = 'a trailing comma'; raw = '{"catalog":1,}'; message = '*Trailing JSON comma*' }
    ) {
        $file = Join-Path $TestDrive 'invalid.json'
        Set-Content -LiteralPath $file -Value $raw
        { Read-JsonFile -Path $file -RequireUniqueObject } | Should -Throw $message
    }

    It 'permits the same key in separate object scopes and ignores JSON-like string content' {
        $file = Join-Path $TestDrive 'valid.json'
        Set-Content -LiteralPath $file -Value '{"row":[{"id":1,"notes":"{\"id\": 3}"},{"id":2}]}'
        $r = Read-JsonFile -Path $file -RequireUniqueObject
        $r.row[0].id | Should -Be 1
        $r.row[1].id | Should -Be 2
    }
}
