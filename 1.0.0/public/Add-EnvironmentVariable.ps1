using namespace System.IO
using namespace System.Security.Principal
using namespace System.Management.Automation

function Add-EnvironmentVariable {
    <#
    .SYNOPSIS
        Sets an environment variable with platform-native persistence.

    .DESCRIPTION
        Creates or updates an environment variable at the specified scope. Handles
        PATH-like variables (auto-detected or explicit) with segment deduplication,
        ordering control, and platform-appropriate persistence backends.

        Windows  : Registry API for User/System (preserves REG_EXPAND_SZ).
        Linux    : ~/.config/environment.d/ for User, /etc/environment for System.
        macOS    : launchctl + LaunchAgent plist for User, /etc/paths.d/ or
                   LaunchDaemon plist for System.

        The current process session is always updated, even when writing to User or
        System scope.

    .PARAMETER Name
        Name of the environment variable.

    .PARAMETER Value
        Value to set. Accepts a single string, an array of strings, or a string
        containing platform-delimited path segments (e.g. "C:\foo;C:\bar").

    .PARAMETER Scope
        Target scope: Process, User, or System. Mandatory with no default.

    .PARAMETER PathVariable
        Forces the variable to be treated as a path-list variable even if its name
        is not auto-detected. Without this switch, only well-known names (PATH,
        PSModulePath, PYTHONPATH, etc.) receive path-list handling.

    .PARAMETER PathAction
        How new segments are merged into an existing path list. Prepend (default),
        Append, or Replace.

    .PARAMETER Force
        Suppresses confirmation prompts for overwriting an existing scalar value or
        reordering an existing path list.

    .EXAMPLE
        Add-EnvironmentVariable -Name EDITOR -Value 'code --wait' -Scope User

    .EXAMPLE
        Add-EnvironmentVariable -Name PATH -Value '/opt/myapp/bin' -Scope User -PathAction Append

    .EXAMPLE
        Add-EnvironmentVariable -Name MY_PATHS -Value 'C:\a','C:\b' -Scope System -PathVariable -Force
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([EnvironmentVariableResult])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string[]]$Value,

        [Parameter(Mandatory)]
        [EnvironmentVariableScope]$Scope,

        [switch]$PathVariable,

        [PathAction]$PathAction = [PathAction]::Prepend,

        [switch]$Force
    )

    $ErrorActionPreference = 'Stop'
    $sep = [Path]::PathSeparator
    # Convert enums to strings for internal helper consumption
    [string]$scopeStr  = "$Scope"
    [string]$actionStr = "$PathAction"

    # ── Platform detection ────────────────────────────────────────────
    $platform = Get-CurrentPlatform

    # ── Admin check for System scope ──────────────────────────────────
    if ($scopeStr -eq 'System') {
        $isAdmin = Test-IsAdmin -Platform $platform
        if (-not $isAdmin) {
            $err = [ErrorRecord]::new(
                [InvalidOperationException]::new(
                    "Scope 'System' requires elevated privileges. Restart your session as administrator/root."
                ),
                'InsufficientPrivileges',
                [ErrorCategory]::PermissionDenied,
                $null
            )
            $PSCmdlet.ThrowTerminatingError($err)
        }
    }

    # ── Path-variable detection ───────────────────────────────────────
    $knownPathVars = @('PATH', 'Path', 'PSModulePath', 'PYTHONPATH', 'GOPATH',
        'NODE_PATH', 'GEM_PATH', 'MANPATH', 'INFOPATH', 'LD_LIBRARY_PATH',
        'DYLD_LIBRARY_PATH', 'CLASSPATH', 'PERL5LIB')
    $isPathVar = $PathVariable.IsPresent -or ($Name -in $knownPathVars)

    # ── Normalise incoming value segments ─────────────────────────────
    # Split any delimited strings, flatten array, drop empties.
    [string[]]$newSegments = $Value | ForEach-Object { $_ -split [regex]::Escape($sep) } |
        Where-Object { $_ -ne '' }

    # ── Read current value ────────────────────────────────────────────
    $previousValue = Read-EnvironmentVariable -Name $Name -Scope $scopeStr -Platform $platform
    $previousSessionValue = [Environment]::GetEnvironmentVariable($Name)

    # ── Compute final value ───────────────────────────────────────────
    if ($isPathVar) {
        [string[]]$currentSegments = if ($previousValue) {
            $previousValue -split [regex]::Escape($sep) | Where-Object { $_ -ne '' }
        } else { @() }

        $mergeResult = Merge-PathSegments -NewSegments $newSegments `
            -CurrentSegments $currentSegments -Action $actionStr -Platform $platform

        $finalValue      = $mergeResult.FinalValue
        $addedSegments   = $mergeResult.AddedSegments
        $removedSegments = $mergeResult.RemovedSegments
        $changed         = $finalValue -ne $previousValue

        # Prompt if reordering and not forced
        if ($changed -and $currentSegments.Count -gt 0 -and $actionStr -ne 'Replace' -and -not $Force) {
            $promptMsg = "Path variable '$Name' will be reordered. Proceed?"
            $response = Read-ConfirmationPrompt -Message $promptMsg
            if ($response -eq 'n') {
                Write-Warning "Declined to update '$Name'. No changes made."
                return
            }
        }
    }
    else {
        $finalValue      = $newSegments -join $sep
        $addedSegments   = @()
        $removedSegments = @()
        $changed         = $finalValue -ne $previousValue

        # Prompt if overwriting existing scalar and not forced
        if ($previousValue -and $changed -and -not $Force) {
            $promptMsg = "'$Name' already has value: $previousValue`nOverwrite with: $finalValue ?"
            $response = Read-ConfirmationPrompt -Message $promptMsg
            if ($response -eq 'n') {
                Write-Warning "Declined to update '$Name'. No changes made."
                return
            }
        }
    }

    # ── ShouldProcess gate ────────────────────────────────────────────
    $target = "Environment variable '$Name' at scope '$scopeStr'"
    $action = if ($changed) { "Set value to '$finalValue'" } else { 'No change (value identical)' }
    if (-not $PSCmdlet.ShouldProcess($target, $action)) { return }

    # ── Write ─────────────────────────────────────────────────────────
    $backend = 'None'
    if ($changed) {
        $writeParams = @{
            Name      = $Name
            Value     = $finalValue
            Scope     = $scopeStr
            Platform  = $platform
            IsPathVar = $isPathVar
        }
        $backend = Write-EnvironmentVariable @writeParams
    }

    # ── Always sync process session for User/System ───────────────────
    $sessionUpdated = $false
    if ($scopeStr -ne 'Process') {
        # For path vars, combine persisted scope value with the complementary scope
        # so the process session reflects both. For non-path, just set the value.
        if ($isPathVar) {
            $sessionValue = Build-SessionPathValue -Name $Name -Scope $scopeStr `
                -WrittenValue $finalValue -Platform $platform
            [Environment]::SetEnvironmentVariable($Name, $sessionValue, 'Process')
        }
        else {
            [Environment]::SetEnvironmentVariable($Name, $finalValue, 'Process')
        }
        $sessionUpdated = $true
    }

    # ── Build result ──────────────────────────────────────────────────
    $result            = [EnvironmentVariableResult]::new()
    $result.Name       = $Name
    $result.Scope      = $Scope
    $result.Changed    = $changed
    $result.Backend    = $backend
    $result.Value      = $finalValue
    $result.PreviousValue    = $previousValue
    $result.PathVariable     = $isPathVar
    $result.PathAction       = $PathAction
    $result.SessionUpdated   = $sessionUpdated
    $result.AddedSegments    = $addedSegments
    $result.RemovedSegments  = $removedSegments

    $result
}


# ══════════════════════════════════════════════════════════════════════
#  Private helpers (file-scoped, not exported)
#  NOTE: All helpers use [string] for Scope/Action parameters to avoid
#  parse-time type-resolution issues with custom enums. The public
#  function converts enum values to strings before calling helpers.
# ══════════════════════════════════════════════════════════════════════

function Get-CurrentPlatform {
    if     ($IsWindows -or ($env:OS -match 'Windows')) { 'Windows' }
    elseif ($IsLinux)  { 'Linux' }
    elseif ($IsMacOS)  { 'macOS' }
    else               { 'Unknown' }
}

function Test-IsAdmin {
    param([string]$Platform)
    switch ($Platform) {
        'Windows' {
            $id = [WindowsIdentity]::GetCurrent()
            [WindowsPrincipal]::new($id).IsInRole([WindowsBuiltinRole]::Administrator)
        }
        default {
            # EUID 0 = root on Unix
            $(id -u) -eq 0
        }
    }
}

function Read-ConfirmationPrompt {
    <#
    .SYNOPSIS
        Minimal inline prompt helper. Returns 'y' or 'n'.
    #>
    param([string]$Message)
    $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
        [System.Management.Automation.Host.ChoiceDescription]::new('&Yes', 'Proceed')
        [System.Management.Automation.Host.ChoiceDescription]::new('&No',  'Cancel')
    )
    $result = $Host.UI.PromptForChoice('Confirm', $Message, $choices, 1)  # default No
    if ($result -eq 0) { 'y' } else { 'n' }
}

# ── Read helpers ──────────────────────────────────────────────────────

function Read-EnvironmentVariable {
    <#
    .SYNOPSIS
        Reads the persisted value for a given scope, using the native backend.
        On Windows User/System this reads the registry with DoNotExpandEnvironmentNames
        so we get the raw value (preserving %VAR% references).
    #>
    param(
        [string]$Name,
        [string]$Scope,
        [string]$Platform
    )

    if ($Scope -eq 'Process') {
        return [Environment]::GetEnvironmentVariable($Name)
    }

    switch ($Platform) {
        'Windows' { Read-WindowsRegistryEnvVar -Name $Name -Scope $Scope }
        'Linux'   { Read-LinuxEnvVar   -Name $Name -Scope $Scope }
        'macOS'   { Read-MacOSEnvVar   -Name $Name -Scope $Scope }
        default   {
            # Fallback — .NET API (loses REG_EXPAND_SZ fidelity, but works)
            $dotnetScope = if ($Scope -eq 'User') { 'User' } else { 'Machine' }
            [Environment]::GetEnvironmentVariable($Name, $dotnetScope)
        }
    }
}

function Read-WindowsRegistryEnvVar {
    param([string]$Name, [string]$Scope)
    $keyPath = switch ($Scope) {
        'User'   { 'Environment' }
        'System' { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' }
    }
    $hive = switch ($Scope) {
        'User'   { [Microsoft.Win32.Registry]::CurrentUser }
        'System' { [Microsoft.Win32.Registry]::LocalMachine }
    }
    try {
        $key = $hive.OpenSubKey($keyPath, $false)
        if ($null -eq $key) { return $null }
        $raw = $key.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
        return $raw
    }
    finally {
        if ($null -ne $key) { $key.Dispose() }
    }
}

function Read-LinuxEnvVar {
    param([string]$Name, [string]$Scope)
    $file = switch ($Scope) {
        'User' {
            $dir = [Path]::Combine([Environment]::GetFolderPath('UserProfile'), '.config', 'environment.d')
            [Path]::Combine($dir, '99-pwsh-env.conf')
        }
        'System' { '/etc/environment' }
    }
    if (-not (Test-Path $file)) { return $null }
    $pattern = "^$([regex]::Escape($Name))=(.*)"
    $match = Select-String -Path $file -Pattern $pattern | Select-Object -Last 1
    if ($match) {
        # Strip optional surrounding quotes
        $val = $match.Matches[0].Groups[1].Value
        $val = $val -replace '^["'']|["'']$', ''
        return $val
    }
    return $null
}

function Read-MacOSEnvVar {
    param([string]$Name, [string]$Scope)
    switch ($Scope) {
        'User' {
            # Try to read from launchctl
            $raw = & launchctl getenv $Name 2>$null
            if ($LASTEXITCODE -eq 0 -and $raw) { return $raw }
            return $null
        }
        'System' {
            if ($Name -eq 'PATH' -or $Name -eq 'Path') {
                $pathFile = '/etc/paths.d/pwsh-managed'
                if (Test-Path $pathFile) {
                    return (Get-Content $pathFile | Where-Object { $_ -ne '' }) -join [Path]::PathSeparator
                }
            }
            # Try LaunchDaemon plist
            $plistPath = "/Library/LaunchDaemons/com.pwsh.env.$Name.plist"
            if (Test-Path $plistPath) {
                $raw = & /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:$Name" $plistPath 2>$null
                if ($raw) { return $raw }
            }
            return $null
        }
    }
}

# ── Path merge ────────────────────────────────────────────────────────

function Merge-PathSegments {
    <#
    .SYNOPSIS
        Merges new path segments into current segments with deduplication.
        Returns a hashtable with FinalValue, AddedSegments, RemovedSegments.
    #>
    param(
        [string[]]$NewSegments,
        [string[]]$CurrentSegments,
        [string]$Action,
        [string]$Platform
    )
    $sep = [Path]::PathSeparator
    $comparer = if ($Platform -eq 'Windows') {
        [System.StringComparer]::OrdinalIgnoreCase
    } else {
        [System.StringComparer]::Ordinal
    }

    switch ($Action) {
        'Replace' {
            # Dedupe the new segments only
            $seen = [System.Collections.Generic.HashSet[string]]::new($comparer)
            $deduped = [System.Collections.Generic.List[string]]::new()
            foreach ($s in $NewSegments) {
                if ($seen.Add($s)) { $deduped.Add($s) }
            }
            return @{
                FinalValue      = $deduped -join $sep
                AddedSegments   = [string[]]$NewSegments
                RemovedSegments = [string[]]$CurrentSegments
            }
        }
        default {
            # Prepend or Append: merge new into current, deduplicating.
            # New segments get priority placement; duplicates from current are removed.
            $seen = [System.Collections.Generic.HashSet[string]]::new($comparer)
            $merged = [System.Collections.Generic.List[string]]::new()

            $first  = if ($Action -eq 'Prepend') { $NewSegments } else { $CurrentSegments }
            $second = if ($Action -eq 'Prepend') { $CurrentSegments } else { $NewSegments }

            foreach ($s in $first) {
                if ($seen.Add($s)) { $merged.Add($s) }
            }
            foreach ($s in $second) {
                if ($seen.Add($s)) { $merged.Add($s) }
            }

            $added = @($NewSegments | Where-Object {
                $seg = $_
                -not ($CurrentSegments | Where-Object { $comparer.Equals($_, $seg) } | Select-Object -First 1)
            })

            return @{
                FinalValue      = $merged -join $sep
                AddedSegments   = [string[]]$added
                RemovedSegments = [string[]]@()
            }
        }
    }
}

# ── Session path builder ─────────────────────────────────────────────

function Build-SessionPathValue {
    <#
    .SYNOPSIS
        Builds the process-session value for a path variable after a User or System
        scope write. Combines the written scope's value with the complementary scope's
        value (System paths come first, then User paths).
    #>
    param(
        [string]$Name,
        [string]$Scope,
        [string]$WrittenValue,
        [string]$Platform
    )

    if ($Platform -ne 'Windows') {
        # On Unix, there is no dual-scope merge like Windows — just set the value.
        return $WrittenValue
    }

    $sep = [Path]::PathSeparator
    $compScope = if ($Scope -eq 'User') { 'System' } else { 'User' }
    $compValue = Read-EnvironmentVariable -Name $Name -Scope $compScope -Platform $Platform

    if (-not $compValue) { return $WrittenValue }

    # System scope comes first, User scope second (Windows convention).
    if ($Scope -eq 'System') {
        return $WrittenValue + $sep + $compValue
    }
    else {
        return $compValue + $sep + $WrittenValue
    }
}

# ══════════════════════════════════════════════════════════════════════
#  Write backends
# ══════════════════════════════════════════════════════════════════════

function Write-EnvironmentVariable {
    <#
    .SYNOPSIS
        Dispatches to the platform-specific write backend. Returns backend name string.
    #>
    param(
        [string]$Name,
        [string]$Value,
        [string]$Scope,
        [string]$Platform,
        [bool]$IsPathVar
    )

    if ($Scope -eq 'Process') {
        [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
        return 'Process'
    }

    switch ($Platform) {
        'Windows' { Write-WindowsEnvVar -Name $Name -Value $Value -Scope $Scope -IsPathVar $IsPathVar }
        'Linux'   { Write-LinuxEnvVar   -Name $Name -Value $Value -Scope $Scope }
        'macOS'   { Write-MacOSEnvVar   -Name $Name -Value $Value -Scope $Scope -IsPathVar $IsPathVar }
        default {
            $err = [ErrorRecord]::new(
                [PlatformNotSupportedException]::new("Unsupported platform: $Platform"),
                'UnsupportedPlatform',
                [ErrorCategory]::NotImplemented,
                $null
            )
            $PSCmdlet.ThrowTerminatingError($err)
        }
    }
}

# ── Windows ───────────────────────────────────────────────────────────

function Write-WindowsEnvVar {
    <#
    .SYNOPSIS
        Writes an environment variable to the Windows registry, preserving the
        existing value kind (REG_EXPAND_SZ vs REG_SZ). Path-like variables are
        always written as ExpandString.
    #>
    param(
        [string]$Name,
        [string]$Value,
        [string]$Scope,
        [bool]$IsPathVar
    )

    $keyPath = switch ($Scope) {
        'User'   { 'Environment' }
        'System' { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' }
    }
    $hive = switch ($Scope) {
        'User'   { [Microsoft.Win32.Registry]::CurrentUser }
        'System' { [Microsoft.Win32.Registry]::LocalMachine }
    }

    try {
        $key = $hive.OpenSubKey($keyPath, $true)
        if ($null -eq $key) {
            $err = [ErrorRecord]::new(
                [InvalidOperationException]::new("Failed to open registry key: $keyPath"),
                'RegistryKeyOpenFailed',
                [ErrorCategory]::ResourceUnavailable,
                $null
            )
            $PSCmdlet.ThrowTerminatingError($err)
        }

        # Determine value kind
        $valueKind = if ($IsPathVar) {
            [Microsoft.Win32.RegistryValueKind]::ExpandString
        }
        else {
            # Preserve existing kind; default to String for new variables
            $existingKind = try { $key.GetValueKind($Name) } catch { $null }
            if ($null -ne $existingKind) { $existingKind }
            else { [Microsoft.Win32.RegistryValueKind]::String }
        }

        $key.SetValue($Name, $Value, $valueKind)
    }
    finally {
        if ($null -ne $key) { $key.Dispose() }
    }

    return "Registry ($Scope)"
}

# ── Linux ─────────────────────────────────────────────────────────────

function Write-LinuxEnvVar {
    <#
    .SYNOPSIS
        Linux persistence:
          User   → ~/.config/environment.d/99-pwsh-env.conf
          System → /etc/environment
        Format: NAME=VALUE (one per line). Updates in-place if the variable already
        exists, otherwise appends.
    #>
    param(
        [string]$Name,
        [string]$Value,
        [string]$Scope
    )

    $file = switch ($Scope) {
        'User' {
            $dir = [Path]::Combine([Environment]::GetFolderPath('UserProfile'), '.config', 'environment.d')
            if (-not (Test-Path $dir)) {
                New-Item -Path $dir -ItemType Directory -Force | Out-Null
            }
            [Path]::Combine($dir, '99-pwsh-env.conf')
        }
        'System' { '/etc/environment' }
    }

    # Ensure file exists
    if (-not (Test-Path $file)) {
        New-Item -Path $file -ItemType File -Force | Out-Null
    }

    $escapedName = [regex]::Escape($Name)
    $pattern = "^$escapedName="
    $newLine = "$Name=$Value"

    $lines = Get-Content $file -ErrorAction SilentlyContinue
    $found = $false
    $updated = @(foreach ($line in $lines) {
        if ($line -match $pattern) {
            $newLine
            $found = $true
        }
        else { $line }
    })
    if (-not $found) { $updated += $newLine }

    $updated | Set-Content $file -Force

    $scopeLabel = switch ($Scope) {
        'User'   { 'environment.d (User)' }
        'System' { '/etc/environment (System)' }
    }

    # Also set in process so the current session reflects the change
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')

    return $scopeLabel
}

# ── macOS ─────────────────────────────────────────────────────────────

function Write-MacOSEnvVar {
    <#
    .SYNOPSIS
        macOS persistence:
          User   → launchctl setenv (session) + LaunchAgent plist (persist)
          System → PATH via /etc/paths.d/pwsh-managed,
                   non-PATH via LaunchDaemon plist
    #>
    param(
        [string]$Name,
        [string]$Value,
        [string]$Scope,
        [bool]$IsPathVar
    )

    switch ($Scope) {
        'User' {
            # Immediate session
            & launchctl setenv $Name $Value

            # Persistent LaunchAgent
            $agentDir = [Path]::Combine(
                [Environment]::GetFolderPath('UserProfile'),
                'Library', 'LaunchAgents'
            )
            if (-not (Test-Path $agentDir)) {
                New-Item -Path $agentDir -ItemType Directory -Force | Out-Null
            }
            $plistPath = [Path]::Combine($agentDir, "com.pwsh.env.$Name.plist")
            $plistContent = @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.pwsh.env.$Name</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/launchctl</string>
        <string>setenv</string>
        <string>$Name</string>
        <string>$Value</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
"@
            Set-Content -Path $plistPath -Value $plistContent -Force

            # Also set in process
            [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')

            return 'launchctl + LaunchAgent (User)'
        }

        'System' {
            if ($IsPathVar -and ($Name -eq 'PATH' -or $Name -eq 'Path')) {
                # Use /etc/paths.d/ for system PATH
                $pathsDir = '/etc/paths.d'
                if (-not (Test-Path $pathsDir)) {
                    New-Item -Path $pathsDir -ItemType Directory -Force | Out-Null
                }
                $pathFile = [Path]::Combine($pathsDir, 'pwsh-managed')
                # /etc/paths.d/ files have one path per line
                $segments = $Value -split [regex]::Escape([Path]::PathSeparator) |
                    Where-Object { $_ -ne '' }
                $segments | Set-Content $pathFile -Force

                [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
                return '/etc/paths.d (System)'
            }
            else {
                # LaunchDaemon plist for non-PATH system env vars
                $daemonDir = '/Library/LaunchDaemons'
                if (-not (Test-Path $daemonDir)) {
                    $err = [ErrorRecord]::new(
                        [DirectoryNotFoundException]::new(
                            "/Library/LaunchDaemons does not exist. Cannot persist system-scope non-PATH variables on this macOS installation."
                        ),
                        'MacOSSystemBackendUnavailable',
                        [ErrorCategory]::ResourceUnavailable,
                        $null
                    )
                    $PSCmdlet.ThrowTerminatingError($err)
                }
                $plistPath = [Path]::Combine($daemonDir, "com.pwsh.env.$Name.plist")
                $plistContent = @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.pwsh.env.$Name</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/launchctl</string>
        <string>setenv</string>
        <string>$Name</string>
        <string>$Value</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
"@
                Set-Content -Path $plistPath -Value $plistContent -Force

                # Also set in process
                [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
                return 'LaunchDaemon (System)'
            }
        }
    }
}
