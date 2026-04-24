BeforeAll {
    Import-Module "$PSScriptRoot/../EnvVarTool.psd1" -Force
}

Describe 'Add-EnvironmentVariable' {

    # ── Result object shape ───────────────────────────────────────────
    Context 'Result object shape' {

        AfterEach {
            [Environment]::SetEnvironmentVariable('_AEVTEST_SHAPE', $null, 'Process')
        }

        It 'returns an EnvironmentVariableResult' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SHAPE' -Value 'hello' -Scope Process -Force
            $r | Should -BeOfType ([EnvironmentVariableResult])
        }

        It 'has visible properties: Name, Scope, Changed, Backend' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SHAPE' -Value 'hello' -Scope Process -Force
            $r.Name    | Should -Be '_AEVTEST_SHAPE'
            $r.Scope   | Should -Be ([EnvironmentVariableScope]::Process)
            $r.Changed | Should -BeTrue
            $r.Backend | Should -Be 'Process'
        }

        It 'has hidden properties: Value, PreviousValue, PathVariable, PathAction, SessionUpdated' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SHAPE' -Value 'hello' -Scope Process -Force
            $props = $r.PSObject.Properties
            $props['Value'].MemberType       | Should -Be 'Property'
            $props['PreviousValue'].MemberType | Should -Be 'Property'
            $r.Value         | Should -Be 'hello'
            $r.PathVariable  | Should -BeFalse
            $r.PathAction    | Should -Be ([PathAction]::Prepend)
        }
    }

    # ── Scalar variables ──────────────────────────────────────────────
    Context 'Scalar variables (Process scope)' {

        AfterEach {
            [Environment]::SetEnvironmentVariable('_AEVTEST_SCALAR', $null, 'Process')
        }

        It 'creates a new scalar variable' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SCALAR' -Value 'abc' -Scope Process -Force
            $r.Changed | Should -BeTrue
            [Environment]::GetEnvironmentVariable('_AEVTEST_SCALAR') | Should -Be 'abc'
        }

        It 'reports Changed=$false when value is identical' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_SCALAR', 'same', 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SCALAR' -Value 'same' -Scope Process -Force
            $r.Changed | Should -BeFalse
        }

        It 'overwrites existing value with -Force' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_SCALAR', 'old', 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SCALAR' -Value 'new' -Scope Process -Force
            $r.Changed       | Should -BeTrue
            $r.PreviousValue | Should -Be 'old'
            $r.Value         | Should -Be 'new'
            [Environment]::GetEnvironmentVariable('_AEVTEST_SCALAR') | Should -Be 'new'
        }

        It 'respects -WhatIf (does not write)' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_SCALAR' -Value 'nope' -Scope Process -Force -WhatIf
            [Environment]::GetEnvironmentVariable('_AEVTEST_SCALAR') | Should -BeNullOrEmpty
        }
    }

    # ── Path variable auto-detection ──────────────────────────────────
    Context 'Path variable detection' {

        AfterEach {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATHAUTO', $null, 'Process')
            [Environment]::SetEnvironmentVariable('PYTHONPATH', $null, 'Process')
        }

        It 'auto-detects PYTHONPATH as a path variable' {
            $r = Add-EnvironmentVariable -Name 'PYTHONPATH' -Value '/opt/lib' -Scope Process -Force
            $r.PathVariable | Should -BeTrue
        }

        It 'treats unknown name as scalar unless -PathVariable is set' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATHAUTO' -Value '/foo' -Scope Process -Force
            $r.PathVariable | Should -BeFalse
        }

        It 'forces path treatment with -PathVariable switch' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATHAUTO' -Value '/foo' -Scope Process -PathVariable -Force
            $r.PathVariable | Should -BeTrue
        }
    }

    # ── Path operations ───────────────────────────────────────────────
    Context 'Path segment operations (Process scope)' {

        BeforeAll {
            $sep = [IO.Path]::PathSeparator
        }

        AfterEach {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', $null, 'Process')
        }

        It 'prepends new segments by default' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "existing1${sep}existing2", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'newval' -Scope Process -PathVariable -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            $segments[0] | Should -Be 'newval'
            $segments | Should -Contain 'existing1'
            $segments | Should -Contain 'existing2'
        }

        It 'appends new segments with -PathAction Append' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "existing1${sep}existing2", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'newval' -Scope Process -PathVariable -PathAction Append -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            $segments[-1] | Should -Be 'newval'
        }

        It 'replaces all segments with -PathAction Replace' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "old1${sep}old2", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'new1','new2' -Scope Process -PathVariable -PathAction Replace -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            $segments | Should -Be @('new1', 'new2')
        }

        It 'deduplicates path segments' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "a${sep}b${sep}c", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'b' -Scope Process -PathVariable -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            # 'b' should appear exactly once, at the front (prepend is default)
            ($segments | Where-Object { $_ -eq 'b' }).Count | Should -Be 1
            $segments[0] | Should -Be 'b'
        }

        It 'handles multiple new segments with dedup' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "x${sep}y", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'y','z' -Scope Process -PathVariable -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            ($segments | Where-Object { $_ -eq 'y' }).Count | Should -Be 1
            $segments | Should -Contain 'z'
        }

        It 'accepts platform-delimited string as Value' {
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value "a${sep}b${sep}c" -Scope Process -PathVariable -Force
            $val = [Environment]::GetEnvironmentVariable('_AEVTEST_PATH')
            $segments = $val -split [regex]::Escape($sep)
            $segments | Should -Be @('a', 'b', 'c')
        }

        It 'reports AddedSegments correctly' {
            [Environment]::SetEnvironmentVariable('_AEVTEST_PATH', "existing", 'Process')
            $r = Add-EnvironmentVariable -Name '_AEVTEST_PATH' -Value 'brand_new' -Scope Process -PathVariable -Force
            $r.AddedSegments | Should -Contain 'brand_new'
        }
    }

    # ── Enum validation ───────────────────────────────────────────────
    Context 'Parameter validation' {

        It 'rejects invalid Scope value' {
            { Add-EnvironmentVariable -Name 'X' -Value 'Y' -Scope 'Invalid' } |
                Should -Throw
        }

        It 'rejects invalid PathAction value' {
            { Add-EnvironmentVariable -Name 'X' -Value 'Y' -Scope Process -PathAction 'Invalid' } |
                Should -Throw
        }

        It 'requires -Name parameter' {
            { Add-EnvironmentVariable -Value 'Y' -Scope Process } |
                Should -Throw
        }

        It 'requires -Value parameter' {
            { Add-EnvironmentVariable -Name 'X' -Scope Process } |
                Should -Throw
        }

        It 'requires -Scope parameter' {
            { Add-EnvironmentVariable -Name 'X' -Value 'Y' } |
                Should -Throw
        }
    }
}
