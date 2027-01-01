#Requires -Version 5.1
<#
.SYNOPSIS
    Idempotent full revert of Win11 macOS-Edition back to stock Windows 11 appearance.
#>
[CmdletBinding()]
param(
    [switch]$KeepAgentControl,
    [switch]$RemoveAgentControl,
    [switch]$KeepPowerToys,
    [switch]$KeepAllApps,
    [switch]$Purge,
    [switch]$UserFileCleanup,
    [ValidateSet('All', 'CmdShortcuts')][string]$UserCleanupScope = 'All',
    [switch]$UserCleanupDone
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$backupDir = Join-Path $kitRoot 'backup'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
$logName = 'uninstall.log'
Write-WinMacOSLog -Message '=== Uninstall-MacOSTheme starting ===' -LogName $logName

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class WinMacOSRevertNative {
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
}
"@ -ErrorAction SilentlyContinue

function Test-WinMacOSElevated {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-WinMacOSKitPath {
    param([string]$Path)
    try {
        $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path))
        $root = [IO.Path]::GetFullPath($kitRoot).TrimEnd([char]'\', [char]'/')
        return $full.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($root + '/', [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Get-WinMacOSUserFileTargets {
    # Kit-owned files that live in the user's own profile.
    $targets = New-Object System.Collections.Generic.List[object]
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ($desktop) {
        foreach ($lnk in @('Switch Theme Mode.lnk', 'Toggle Agent Control.lnk', 'Uninstall macOS Theme.lnk', 'Start Agent Browser Debug.lnk', 'Reset Agent Browser Profile.lnk', 'Win11MacOS Trust Report.txt')) {
            $targets.Add([PSCustomObject]@{ Path = (Join-Path $desktop $lnk); FileOnly = $true })
        }
    }
    $programs = [Environment]::GetFolderPath('Programs')
    if ($programs) {
        $targets.Add([PSCustomObject]@{ Path = (Join-Path $programs 'Win11 macOS'); FileOnly = $false })
    }
    if ($env:LOCALAPPDATA) {
        $targets.Add([PSCustomObject]@{ Path = (Join-Path $env:LOCALAPPDATA 'Win11MacOS\Cursors'); FileOnly = $false })
    }
    return $targets.ToArray()
}

function Remove-WinMacOSUserFiles {
    # Runs in the user's own, non-elevated context when possible.
    $failures = 0
    $roots = @(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    foreach ($t in @(Get-WinMacOSUserFileTargets)) {
        try {
            Remove-WinMacOSSafeItem -Path ([string]$t.Path) -Root $roots -FileOnly:([bool]$t.FileOnly) -LogName $logName -ErrorAction Stop | Out-Null
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Could not remove $($t.Path): $_" -Level 'ERROR' -LogName $logName
        }
    }
    return $failures
}

function Invoke-WinMacOSUserFileCleanupTask {
    # Starts this script with -UserFileCleanup as the interactive user at limited
    # (non-elevated) run level, so every delete in the user's profile runs with the
    # user's own rights. The outcome is judged only by the scheduled task's
    # LastTaskResult, which the Task Scheduler records. No result file is used, so
    # nothing the user can write influences the decision.
    # Returns $true only when the step finished with exit code 0.
    param([ValidateSet('All', 'CmdShortcuts')][string]$Scope = 'All')
    $taskName = 'Win11MacOS User File Cleanup ' + [guid]::NewGuid().ToString('N')
    $registered = $false
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $sid = $identity.User.Value
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $self = Join-Path $scriptsDir 'Uninstall-MacOSTheme.ps1'
        Assert-WinMacOSNoReparsePoint -Path $self -ErrorAction Stop
        $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$self`" -UserFileCleanup -UserCleanupScope $Scope"
        $action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -ErrorAction Stop
        $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited -ErrorAction Stop
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -ErrorAction Stop
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
        $registered = $true
        $startedAt = Get-Date
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $deadline = (Get-Date).AddMinutes(5)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($null -eq $task) { break }
            $state = [string]$task.State
            if ($state -eq 'Running' -or $state -eq 'Queued') { continue }
            $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction Stop
            # A task that has not run yet reports an old LastRunTime.
            if ($info.LastRunTime -lt $startedAt.AddSeconds(-5)) { continue }
            $code = [int]$info.LastTaskResult
            if ($code -eq 0) {
                Write-WinMacOSLog -Message 'The non-elevated user cleanup step finished successfully (exit code 0).' -LogName $logName
                return $true
            }
            Write-WinMacOSLog -Message "The non-elevated user cleanup step failed with exit code $code." -Level 'ERROR' -LogName $logName
            return $false
        }
        Write-WinMacOSLog -Message 'The non-elevated user cleanup step did not finish in time.' -Level 'ERROR' -LogName $logName
        try { Stop-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue } catch {}
        return $false
    } catch {
        Write-WinMacOSLog -Message "The non-elevated user cleanup step could not run: $_" -Level 'ERROR' -LogName $logName
        return $false
    } finally {
        if ($registered) {
            Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-WinMacOSLimitedUserCleanup {
    # Runs the Limited step, and retries it once as the user if it fails.
    # Never falls back to deleting user files from the elevated process.
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (Invoke-WinMacOSUserFileCleanupTask -Scope 'All') { return $true }
        if ($attempt -eq 1) {
            Write-WinMacOSLog -Message 'Retrying the non-elevated user cleanup step once.' -Level 'WARN' -LogName $logName
        }
    }
    return $false
}

function Restore-WinMacOSLimitedBaselineConfigDeletes {
    # Limited step only: delete baseline configuration files that did not exist
    # before the kit and live in the user's profile. Uses the same allowlist as
    # the elevated restore. Copies of existing files stay in the elevated restore.
    $state = Read-BackupState
    $failures = 0
    if (-not $state -or ($state.PSObject.Properties['extrasOnly'] -and $state.extrasOnly)) { return 0 }
    if (-not $state.configs) { return 0 }
    $roots = @(Get-WinMacOSUserDeleteRoots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    foreach ($prop in $state.configs.PSObject.Properties) {
        $entry = $prop.Value
        $approved = $null
        try {
            $approved = Resolve-WinMacOSThemeConfigRestore -Name ([string]$prop.Name) -Entry $entry -ErrorAction Stop
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Rejected restore of baseline configuration '$($prop.Name)': $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
            continue
        }
        if ($null -eq $approved -or $approved.Existed) { continue }
        $targetText = [string]$approved.Target
        $keyboardPending = $false
        if (Get-Module -Name 'Extras') {
            try { $keyboardPending = [bool](Get-XFlag 'CmdEnabled' $false) } catch { $keyboardPending = $true }
        }
        if ($keyboardPending) {
            $themeTargets = Get-WinMacOSThemeConfigTargets
            $keyboardDir = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\Keyboard Manager'
            $powerToysSettings = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$themeTargets['powerToys']))
            if ($prop.Name -eq 'powerToys' -or
                $targetText.Equals($powerToysSettings, [System.StringComparison]::OrdinalIgnoreCase) -or
                $targetText.StartsWith($keyboardDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                Write-WinMacOSLog -Message "Skipping baseline restore of $targetText because Cmd-style shortcuts remain enabled." -Level 'WARN' -LogName $logName
                continue
            }
        }
        $inUserRoot = $false
        try {
            $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($targetText))
            foreach ($r in $roots) {
                $rr = ([IO.Path]::GetFullPath($r)).TrimEnd([char]'\', [char]'/')
                if ($full.StartsWith($rr + '\', [System.StringComparison]::OrdinalIgnoreCase) -or
                    $full.StartsWith($rr + '/', [System.StringComparison]::OrdinalIgnoreCase)) { $inUserRoot = $true; break }
            }
        } catch { $inUserRoot = $false }
        if (-not $inUserRoot) {
            # Not a per-user path; the elevated restore handles kit paths.
            continue
        }
        try {
            Remove-WinMacOSSafeItem -Path $targetText -Root $roots -FileOnly -LogName $logName -ErrorAction Stop | Out-Null
        } catch {
            $failures++
            Write-WinMacOSLog -Message "Could not remove $targetText : $_" -Level 'ERROR' -LogName $logName
        }
    }
    return $failures
}

# Restore older theme registry exports value by value. Parse and validate the
# entire backup before writing any registry data.
function Restore-WinMacOSLegacyRegistry {
    param(
        [Parameter(Mandatory = $true)][string]$Backup,
        [Parameter(Mandatory = $true)][ValidateSet('HKEY_CURRENT_USER\AppEvents\Schemes', 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID')][string]$Root
    )
    $item = Get-Item -LiteralPath $Backup -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to restore registry backup that is a reparse point: $Backup"
    }
    $content = [System.IO.File]::ReadAllText($Backup)
    $lines = $content -split '\r?\n'
    if ($lines.Count -eq 0 -or $lines[0].Trim([char]0xFEFF) -ne 'Windows Registry Editor Version 5.00') {
        throw "Invalid registry backup: $Backup"
    }

    $unescape = {
        param([string]$Text)
        [regex]::Replace($Text, '\\(.)', '$1')
    }
    $operations = New-Object System.Collections.Generic.List[object]
    $current = $null
    $pending = ''
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $raw = [string]$lines[$i]
        if ($pending) { $line = $pending + $raw.Trim() } else { $line = $raw }
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith(';')) { continue }
        if ($trimmed -match '^(?:@|"(?:[^"\\]|\\.)*")=hex(?:\([0-9a-fA-F]+\))?:' -and $trimmed.EndsWith('\')) {
            $pending = $trimmed.Substring(0, $trimmed.Length - 1)
            continue
        }
        $pending = ''

        if ($trimmed.StartsWith('[')) {
            if (-not $trimmed.EndsWith(']')) { throw "Invalid registry key line in $Backup" }
            $current = $trimmed.Substring(1, $trimmed.Length - 2)
            if (-not ($current.Equals($Root, [System.StringComparison]::OrdinalIgnoreCase) -or
                      $current.StartsWith($Root + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
                Write-WinMacOSLog -Message "Rejected legacy registry restore target: $current" -Level 'ERROR' -LogName $logName
                throw "Legacy registry restore target is not allowed: $current"
            }
            $operations.Add([PSCustomObject]@{ Path = $current; IsKey = $true; Name = ''; Kind = ''; Data = $null })
            continue
        }

        if ($null -eq $current) { throw "Registry value before any key in $Backup" }
        $m = [regex]::Match($trimmed, '^(?:@|"(?<name>(?:[^"\\]|\\.)*)")=(?<data>.*)$')
        if (-not $m.Success) { throw "Invalid registry value line in $Backup" }
        $name = ''
        if (-not $trimmed.StartsWith('@')) { $name = & $unescape $m.Groups['name'].Value }
        $data = $m.Groups['data'].Value
        $kind = ''
        $value = $null
        if ($data.StartsWith('"') -and $data.EndsWith('"') -and $data.Length -ge 2) {
            $kind = 'String'
            $value = & $unescape $data.Substring(1, $data.Length - 2)
        } elseif ($data -match '^dword:([0-9a-fA-F]{1,8})$') {
            $kind = 'DWord'
            $unsigned = [Convert]::ToUInt32($Matches[1], 16)
            $value = [BitConverter]::ToInt32([BitConverter]::GetBytes($unsigned), 0)
        } elseif ($data -match '^hex(?:\((?<type>[0-9a-fA-F]+)\))?:(?<bytes>.*)$') {
            $type = 3
            if ($Matches['type']) { $type = [Convert]::ToInt32($Matches['type'], 16) }
            $bytes = New-Object System.Collections.Generic.List[byte]
            foreach ($part in $Matches['bytes'].Split(',')) {
                if ($part.Trim()) { $bytes.Add([Convert]::ToByte($part.Trim(), 16)) }
            }
            $array = $bytes.ToArray()
            switch ($type) {
                0 { $kind = 'Binary'; $value = $array }
                1 { $kind = 'String'; $value = [System.Text.Encoding]::Unicode.GetString($array).TrimEnd([char]0) }
                2 { $kind = 'ExpandString'; $value = [System.Text.Encoding]::Unicode.GetString($array).TrimEnd([char]0) }
                3 { $kind = 'Binary'; $value = $array }
                4 { $kind = 'DWord'; $value = [BitConverter]::ToInt32($array, 0) }
                7 {
                    $kind = 'MultiString'
                    $text = [System.Text.Encoding]::Unicode.GetString($array).TrimEnd([char]0)
                    if ($text.Length -eq 0) { $value = [string[]]@() }
                    else { $value = [string[]]$text.Split([char]0) }
                }
                11 { $kind = 'QWord'; $value = [BitConverter]::ToInt64($array, 0) }
                default { throw "Unsupported registry value type $type in $Backup" }
            }
        } elseif ($data -eq '-') {
            $kind = 'Delete'
        } else {
            throw "Unsupported registry value in $Backup"
        }
        $operations.Add([PSCustomObject]@{ Path = $current; IsKey = $false; Name = [string]$name; Kind = $kind; Data = $value })
    }
    if ($pending) { throw "Incomplete registry backup: $Backup" }

    $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        foreach ($op in $operations) {
            $sub = $op.Path.Substring('HKEY_CURRENT_USER\'.Length)
            $key = $hive.CreateSubKey($sub)
            try {
                if ($op.IsKey) { continue }
                if ($op.Kind -eq 'Delete') {
                    $key.DeleteValue([string]$op.Name, $false)
                } else {
                    $registryKind = [Microsoft.Win32.RegistryValueKind]$op.Kind
                    $val = $op.Data
                    switch ([string]$op.Kind) {
                        'Binary' { $val = [byte[]]@($op.Data) }
                        'MultiString' { $val = [string[]]@($op.Data) }
                        'DWord' { $val = [int]$op.Data }
                        'QWord' { $val = [long]$op.Data }
                        default { $val = [string]$op.Data }
                    }
                    if ($op.Kind -eq 'String') { $val = [string]$op.Data }
                    $key.SetValue([string]$op.Name, $val, $registryKind)
                }
            } finally { $key.Dispose() }
        }
    } finally { $hive.Dispose() }
}

function Invoke-ThemeRestore {
    param(
        [Parameter(Mandatory = $true)][string]$Description,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    try {
        $ErrorActionPreference = 'Stop'
        & $Action
    } catch {
        $script:extrasRestoreFailures++
        Write-WinMacOSLog -Message "Could not restore $($Description): $_" -Level 'ERROR' -LogName $logName
    }
}

function Restore-ThemeRegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Name,
        [Parameter(Mandatory = $true)][AllowNull()]$Entry
    )
    if ($null -eq $Entry) { $Entry = [PSCustomObject]@{ Exists = $false } }
    Invoke-ThemeRestore -Description "$Path value '$Name'" -Action {
        Restore-RegistryValueFromSnapshot -Path $Path -Name $Name -Entry $Entry -ThrowOnError -ErrorAction Stop
    }
}

function Remove-ThemeObject {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$IsValue,
        [AllowEmptyString()][string]$Name = '',
        [switch]$FileOnly
    )
    Invoke-ThemeRestore -Description $(if ($IsValue) { "$Path value '$Name'" } else { $Path }) -Action {
        $isRegistry = ($Path -match '^(?i)(HKCU:|HKLM:|Registry::|HKEY_)')
        if ($isRegistry) {
            if (Test-Path -LiteralPath $Path -ErrorAction Stop) {
                if ($IsValue) {
                    Remove-WinMacOSRegistryValue -Path $Path -Name $Name -ErrorAction Stop
                } else {
                    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
                }
            }
            return
        }
        # File-system deletes never follow junctions or symbolic links and must stay
        # inside a per-user kit location or the kit folder.
        $roots = @(@(Get-WinMacOSUserDeleteRoots) + @(Get-WinMacOSKitDeleteRoots) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        Remove-WinMacOSSafeItem -Path $Path -Root $roots -FileOnly:$FileOnly -LogName $logName -ErrorAction Stop | Out-Null
    }
}

# Non-elevated user step. Started by the elevated uninstall (or by an elevated
# Cmd-shortcut toggle) as a limited scheduled task for the same user. It performs
# every delete in the user's profile: kit shortcuts, the Start Menu folder, the
# cursor folder, Cmd-style shortcut files, extras-restore file and folder deletes,
# and baseline configuration files that did not exist before the kit.
if ($UserFileCleanup) {
    if (Test-WinMacOSElevated) {
        Write-WinMacOSLog -Message 'The user cleanup step was started elevated; refusing to delete user files.' -Level 'ERROR' -LogName $logName
        exit 1
    }
    $extrasModule = Join-Path $scriptsDir 'lib\Extras.psm1'
    $userStepFailures = 0
    if (Test-Path -LiteralPath $extrasModule) {
        # Set the module-scoped flag only after the elevation check above.
        # Enable-XLimitedStep checks the current token again and refuses if elevated.
        try {
            Import-Module $extrasModule -Force -ErrorAction Stop
            Enable-XLimitedStep -ErrorAction Stop
        } catch {
            Write-WinMacOSLog -Message "Could not start the non-elevated user cleanup step: $_" -Level 'ERROR' -LogName $logName
            exit 1
        }
    }
    if (Test-Path -LiteralPath $extrasModule) {
        try {
            Disable-XCmdShortcuts -ErrorAction Stop
            if ([bool](Get-XFlag 'CmdEnabled' $false)) { throw 'Cmd-style shortcuts are still enabled after the disable operation.' }
        } catch {
            $userStepFailures++
            Write-WinMacOSLog -Message "Could not disable Cmd-style shortcuts in the user step: $_" -Level 'ERROR' -LogName $logName
        }
    }
    if ($UserCleanupScope -eq 'All') {
        $userStepFailures += [int](Remove-WinMacOSUserFiles)
        if (Test-Path -LiteralPath $extrasModule) {
            try { Stop-XDesktopExtras } catch {}
            try {
                $r = @(Restore-XDesktopExtras -UserScopeOnly -SkipCmdRetry:($userStepFailures -gt 0))
                foreach ($item in $r) { if ($item -is [int]) { $userStepFailures += $item } }
            } catch {
                $userStepFailures++
                Write-WinMacOSLog -Message "Could not restore additional desktop features in the user step: $_" -Level 'ERROR' -LogName $logName
            }
        }
        $userStepFailures += [int](Restore-WinMacOSLimitedBaselineConfigDeletes)
        # Limited step only: remove per-user Agent Control audit and hot-corners data.
        if ($env:LOCALAPPDATA) {
            $agentUserRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'
            foreach ($childName in @('audit', 'hotcorners')) {
                $child = Join-Path $agentUserRoot $childName
                if ([System.IO.Directory]::Exists($child) -or [System.IO.File]::Exists($child)) {
                    try {
                        if (-not (Remove-WinMacOSSafeItem -Path $child -Root $env:LOCALAPPDATA -LogName $logName -ErrorAction Stop)) {
                            throw "Path still exists after deletion: $child"
                        }
                        Write-WinMacOSLog -Message "Removed per-user Agent Control data: $child" -LogName $logName
                    } catch {
                        $userStepFailures++
                        Write-WinMacOSLog -Message "Could not safely remove $child : $_" -Level 'ERROR' -LogName $logName
                    }
                }
            }
        }
    }
    if ($userStepFailures -gt 0) {
        Write-WinMacOSLog -Message "Non-elevated user cleanup finished with $userStepFailures failure(s)." -Level 'ERROR' -LogName $logName
        exit 1
    }
    Write-WinMacOSLog -Message 'Non-elevated user cleanup finished.' -LogName $logName
    exit 0
}

# Cancel a pending FirstLogon resume before any restore step (also with -KeepAgentControl).
$script:firstLogonUninstallFailures = 0
try {
    $script:firstLogonUninstallFailures = [int](Stop-WinMacOSFirstLogonResumeForUninstall -KitRoot $kitRoot -LogName $logName -ErrorAction Stop)
} catch {
    $script:firstLogonUninstallFailures = 1
    Write-WinMacOSLog -Message "Could not cancel FirstLogon resume: $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
    exit 1
}

# Run every delete in the user's profile in a non-elevated step before the elevated
# restore starts. There is no elevated fallback: if the step fails, user files are
# left in place and the uninstall reports the failure.
$script:deferUserDeletes = $false
$script:limitedUserCleanupOk = $false
if (-not $UserCleanupDone -and (Test-WinMacOSElevated)) {
    $script:deferUserDeletes = $true
    $script:limitedUserCleanupOk = [bool](Invoke-WinMacOSLimitedUserCleanup)
    if (-not $script:limitedUserCleanupOk) {
        $message = 'The non-elevated user cleanup step failed. Files in the user profile were left in place; the elevated uninstall does not delete them. Run Uninstall-MacOSTheme.ps1 again to retry.'
        Write-WinMacOSLog -Message $message -Level 'ERROR' -LogName $logName
        Write-Host $message
    }
} elseif ($UserCleanupDone) {
    # The caller already ran the Limited step for this uninstall.
    $script:deferUserDeletes = [bool](Test-WinMacOSElevated)
    $script:limitedUserCleanupOk = $true
}

# Remove additional desktop features before removing the agent virtual environment.
$extrasModule = Join-Path $scriptsDir 'lib\Extras.psm1'
$hasExtras = Test-Path -LiteralPath $extrasModule
$cmdDisableFailures = 0
$script:agentUninstallFailures = 0
if ($hasExtras) {
    try {
        Import-Module $extrasModule -Force -ErrorAction Stop
        Disable-XCmdShortcuts -ErrorAction Stop
        if ([bool](Get-XFlag 'CmdEnabled' $false)) {
            throw 'Cmd-style shortcuts are still enabled after the disable operation.'
        }
    } catch {
        $cmdDisableFailures++
        Write-WinMacOSLog -Message "Could not disable Cmd-style shortcuts; Keyboard Manager snapshot retained: $_" -Level 'ERROR' -LogName $logName
    }
    try { Stop-XDesktopExtras } catch {
        Write-WinMacOSLog -Message "Could not stop additional desktop features: $_" -Level 'ERROR' -LogName $logName
    }
} else {
    $initialState = Read-BackupState
    if ($initialState -and $initialState.PSObject.Properties['extras'] -and $initialState.extras) {
        $cmdDisableFailures++
        Write-WinMacOSLog -Message "Cannot restore additional desktop features because $extrasModule is missing. Snapshots retained." -Level 'ERROR' -LogName $logName
    }
}

# 1. Remove Agent Control unless -KeepAgentControl is given
if (-not $KeepAgentControl -or $RemoveAgentControl) {
    $uninstallAgent = Join-Path $scriptsDir 'Uninstall-AgentControl.ps1'
    if (Test-Path -LiteralPath $uninstallAgent) {
        $global:LASTEXITCODE = 0
        & $uninstallAgent
        if ($LASTEXITCODE -ne 0) { $script:agentUninstallFailures++ }
    }
}


# 2. Stop UX apps (stopping Seelen restores native Windows taskbar)
$appsToStop = @('seelen-ui', 'Flow.Launcher', 'PowerToys', 'PowerToys.FancyZones', 'AutoDarkModeApp', 'AutoDarkModeSvc', 'flameshot', 'AltAppSwitcher', 'QuickLook', 'ModernFlyoutsHost')
foreach ($procName in $appsToStop) {
    Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

$state = Read-BackupState
$extrasRestoreFailures = [int]$script:firstLogonUninstallFailures
$lateRestoreFailures = 0
if ($hasExtras) {
    try {
        $restoreResult = @(Restore-XDesktopExtras -SkipCmdRetry:([bool]($cmdDisableFailures -gt 0)))
        foreach ($item in $restoreResult) {
            if ($item -is [int]) { $lateRestoreFailures += $item }
        }
    } catch {
        $lateRestoreFailures++
        Write-WinMacOSLog -Message "Could not restore additional desktop features: $_" -Level 'ERROR' -LogName $logName
    }
}
$extrasRestoreFailures = $lateRestoreFailures + $script:agentUninstallFailures
if ($cmdDisableFailures -gt 0) {
    # Count the initial disable failure once, including when the restore step threw.
    $retained = $false
    if ($hasExtras) {
        try { $retained = [bool](Get-XFlag 'CmdEnabled' $false) } catch {}
    }
    if (-not $retained -or $lateRestoreFailures -eq 0) {
        $extrasRestoreFailures += $cmdDisableFailures
    }
}

# 3. Remove kit-created shortcuts and startup entries
# These live in the user's profile and are removed only by the non-elevated step
# when this process is elevated. They are never deleted by the elevated process.
$desktopPath = [Environment]::GetFolderPath('Desktop')
$startDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Win11 macOS'
if (-not $script:deferUserDeletes) {
    foreach ($lnk in @('Switch Theme Mode.lnk', 'Toggle Agent Control.lnk', 'Uninstall macOS Theme.lnk', 'Start Agent Browser Debug.lnk', 'Reset Agent Browser Profile.lnk', 'Win11MacOS Trust Report.txt')) {
        Remove-ThemeObject -Path (Join-Path $desktopPath $lnk) -FileOnly
    }
    if (Test-Path -LiteralPath $startDir) {
        Remove-ThemeObject -Path $startDir
    }
} elseif (-not $script:limitedUserCleanupOk) {
    Write-WinMacOSLog -Message 'Skipped removal of desktop shortcuts and the Start Menu folder because the non-elevated user cleanup step did not succeed.' -Level 'WARN' -LogName $logName
}

$runPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
foreach ($runVal in @('FlowLauncher', 'Flameshot', 'AutoDarkMode', 'AltAppSwitcher', 'QuickLook', 'ModernFlyouts')) {
    Remove-ThemeObject -Path $runPath -IsValue -Name $runVal
}

# Remove AltAppSwitcher binaries
$altAppDir = Join-Path $kitRoot 'tools\AltAppSwitcher'
if (Test-Path -LiteralPath $altAppDir) {
    Remove-ThemeObject -Path $altAppDir
}

# 4. Uninstall kit-installed winget packages unless -KeepAllApps
$state = Read-BackupState
if (-not $KeepAllApps -and $state -and $state.PSObject.Properties['installedByKit'] -and $state.installedByKit) {
    $pinnedPackages = @(Get-WinMacOSPinnedPackages)
    foreach ($pkg in @($state.installedByKit)) {
        if (-not ($pkg -is [string]) -or $pinnedPackages -notcontains $pkg) {
            Write-WinMacOSLog -Message "Rejected uninstall of package that is not in the kit's pinned list: $pkg" -Level 'ERROR' -LogName $logName
            continue
        }
        if ($hasExtras) {
            # Stop apps again in case a previous step restarted them.
            try { Stop-XDesktopExtras } catch {}
        }
        if ($KeepPowerToys -and $pkg -eq 'Microsoft.PowerToys') { continue }
        Uninstall-PinnedWingetPackage -PackageId $pkg -LogName $logName | Out-Null
    }
}

# 5. Restore all snapshotted registry keys, sounds, cursors, icons, PrintScreen, lock screen, Explorer, Desktop, and configs
# A state created only by an optional toggle contains no theme baseline.
if ($state -and -not ($state.PSObject.Properties['extrasOnly'] -and $state.extrasOnly)) {
    $advPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $persPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    $deskPath = 'HKCU:\Control Panel\Desktop'
    $curPath = 'HKCU:\Control Panel\Cursors'
    $kbPath = 'HKCU:\Control Panel\Keyboard'
    $hideDeskPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
    $soundPath = 'HKCU:\AppEvents\Schemes'
    $lockPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'

    if ($state.taskbar) {
        foreach ($prop in @('TaskbarAl', 'TaskbarDa', 'TaskbarMn', 'ShowTaskViewButton', 'TaskbarSd')) {
            if ($state.taskbar.PSObject.Properties[$prop]) {
                Restore-ThemeRegistryValue -Path $advPath -Name $prop -Entry $state.taskbar.$prop
            }
        }
        if ($state.taskbar.PSObject.Properties['SearchboxTaskbarMode']) {
            Restore-ThemeRegistryValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'SearchboxTaskbarMode' -Entry $state.taskbar.SearchboxTaskbarMode
        }
    }

    if ($state.explorer) {
        foreach ($prop in @('HideFileExt', 'ShowSyncProviderNotifications', 'LaunchTo')) {
            if ($state.explorer.PSObject.Properties[$prop]) {
                Restore-ThemeRegistryValue -Path $advPath -Name $prop -Entry $state.explorer.$prop
            }
        }
    }

    if ($state.theme) {
        foreach ($prop in @('AppsUseLightTheme', 'SystemUsesLightTheme', 'ColorPrevalence')) {
            if ($state.theme.PSObject.Properties[$prop]) {
                Restore-ThemeRegistryValue -Path $persPath -Name $prop -Entry $state.theme.$prop
            }
        }
    }

    if ($state.wallpaper) {
        foreach ($prop in @('WallPaper', 'WallpaperStyle', 'TileWallpaper')) {
            if ($state.wallpaper.PSObject.Properties[$prop]) {
                Restore-ThemeRegistryValue -Path $deskPath -Name $prop -Entry $state.wallpaper.$prop
            }
        }
        if ($state.wallpaper.WallPaper -and $state.wallpaper.WallPaper.Exists -and $state.wallpaper.WallPaper.Value) {
            Invoke-ThemeRestore -Description 'wallpaper' -Action { [WinMacOSRevertNative]::SystemParametersInfo(0x0014, 0, [string]$state.wallpaper.WallPaper.Value, 0x03) | Out-Null }
        }
    }

    if ($state.cursors) {
        foreach ($prop in $state.cursors.PSObject.Properties) {
            $regName = if ($prop.Name -eq '(Default)') { '' } else { $prop.Name }
            Restore-ThemeRegistryValue -Path $curPath -Name $regName -Entry $prop.Value
        }
        Invoke-ThemeRestore -Description 'cursors' -Action { [WinMacOSRevertNative]::SystemParametersInfo(0x0057, 0, $null, 0x03) | Out-Null }
    }

    if ($state.desktopIcons -and $state.desktopIcons.PSObject.Properties['RecycleBin']) {
        Restore-ThemeRegistryValue -Path $hideDeskPath -Name '{645FF040-5081-101B-9F08-00AA002F954E}' -Entry $state.desktopIcons.RecycleBin
    }

    if ($state.screenshotKey -and $state.screenshotKey.PSObject.Properties['PrintScreenKeyForSnippingEnabled']) {
        Restore-ThemeRegistryValue -Path $kbPath -Name 'PrintScreenKeyForSnippingEnabled' -Entry $state.screenshotKey.PrintScreenKeyForSnippingEnabled
    }

    if ($state.lockScreen -and $state.lockScreen.PSObject.Properties['LockScreenImage']) {
        Restore-ThemeRegistryValue -Path $lockPolicyPath -Name 'LockScreenImage' -Entry $state.lockScreen.LockScreenImage
    }
    if ($state.lockScreen -and $state.lockScreen.PSObject.Properties['NoLockScreenCamera']) {
        Restore-ThemeRegistryValue -Path $lockPolicyPath -Name 'NoLockScreenCamera' -Entry $state.lockScreen.NoLockScreenCamera
    }

    # Restore sound scheme & delete Win11MacOS custom scheme keys
    if ($state.sounds -and $state.sounds.PSObject.Properties['SchemeDefault']) {
        Restore-ThemeRegistryValue -Path $soundPath -Name '' -Entry $state.sounds.SchemeDefault
    }
    Remove-ThemeObject -Path 'HKCU:\AppEvents\Schemes\Names\Win11MacOS'
    foreach ($evt in @('SystemNotification', 'SystemAsterisk', 'SystemExclamation', 'EmptyRecycleBin', 'SystemDefault')) {
        Remove-ThemeObject -Path "HKCU:\AppEvents\Schemes\Apps\.Default\$evt\Win11MacOS"
    }
    $soundRegBak = Join-Path $backupDir 'sound-schemes.reg'
    if (Test-Path -LiteralPath $soundRegBak) {
        try {
            Restore-WinMacOSLegacyRegistry -Backup $soundRegBak -Root 'HKEY_CURRENT_USER\AppEvents\Schemes'
        } catch {
            $extrasRestoreFailures++
            Write-WinMacOSLog -Message "Could not restore sound schemes: $_" -Level 'ERROR' -LogName $logName
        }
    }

    # Remove per-user shell .ico overrides
    foreach ($clsid in @(
        '{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}',
        '{FDD39AD0-238F-46AF-ADB4-6C85480369C7}',
        '{374DE290-123F-4565-9164-39C4925E467B}',
        '{4BD8D571-6D19-48D3-BE97-422220080E43}',
        '{33E28130-4E1E-4676-835A-98395C3BC3BB}',
        '{18989B1D-99B5-455B-841C-AB7C74E4DDFC}'
    )) {
        Remove-ThemeObject -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID\$clsid\DefaultIcon"
    }
    $clsidBak = Join-Path $backupDir 'explorer-clsid.reg'
    if (Test-Path -LiteralPath $clsidBak) {
        try {
            Restore-WinMacOSLegacyRegistry -Backup $clsidBak -Root 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID'
        } catch {
            $extrasRestoreFailures++
            Write-WinMacOSLog -Message "Could not restore Explorer icons: $_" -Level 'ERROR' -LogName $logName
        }
    }
    $shellIconsReg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons'
    if ($state.PSObject.Properties['shellIcons'] -and $state.shellIcons) {
        if ($state.shellIcons.PSObject.Properties['FolderClosed']) {
            Restore-ThemeRegistryValue -Path $shellIconsReg -Name '3' -Entry $state.shellIcons.FolderClosed
        }
        if ($state.shellIcons.PSObject.Properties['FolderOpen']) {
            Restore-ThemeRegistryValue -Path $shellIconsReg -Name '4' -Entry $state.shellIcons.FolderOpen
        }
    } else {
        Remove-ThemeObject -Path $shellIconsReg -IsValue -Name '3'
        Remove-ThemeObject -Path $shellIconsReg -IsValue -Name '4'
    }

    # Restore config files (including FancyZones settings.json / custom-layouts.json / applied-layouts.json, Flameshot, Seelen, Flow, PowerToys, AutoDarkMode, PowerShell profile)
    if ($state.configs) {
        $script:approvedConfigResult = $null
        foreach ($prop in $state.configs.PSObject.Properties) {
            $entry = $prop.Value
            $script:approvedConfigResult = $null
            Invoke-ThemeRestore -Description "baseline configuration '$($prop.Name)'" -Action {
                try {
                    $script:approvedConfigResult = Resolve-WinMacOSThemeConfigRestore -Name ([string]$prop.Name) -Entry $entry -ErrorAction Stop
                } catch {
                    throw "Rejected restore: $($_.Exception.Message)"
                }
            }
            $approvedConfig = $script:approvedConfigResult
            if ($null -eq $approvedConfig) { continue }

            $keyboardPending = ($cmdDisableFailures -gt 0)
            if ($hasExtras -and -not $keyboardPending) {
                try { $keyboardPending = [bool](Get-XFlag 'CmdEnabled' $false) }
                catch { $keyboardPending = $true }
            }
            if ($keyboardPending) {
                $targetText = [string]$approvedConfig.Target
                $themeTargets = Get-WinMacOSThemeConfigTargets
                $keyboardDir = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\Keyboard Manager'
                $powerToysSettings = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$themeTargets['powerToys']))
                if ($prop.Name -eq 'powerToys' -or
                    $targetText.Equals($powerToysSettings, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $targetText.StartsWith($keyboardDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    Write-WinMacOSLog -Message "Skipping baseline restore of $targetText because Cmd-style shortcuts remain enabled." -Level 'WARN' -LogName $logName
                    continue
                }
            }
            if ($approvedConfig.Existed) {
                Invoke-ThemeRestore -Description ([string]$approvedConfig.Target) -Action {
                    Assert-WinMacOSNoReparsePoint -Path $approvedConfig.Target -ErrorAction Stop
                    if (-not $approvedConfig.Backup -or -not (Test-Path -LiteralPath $approvedConfig.Backup -ErrorAction Stop)) {
                        throw "Missing configuration backup for $($approvedConfig.Target)"
                    }
                    $dstDir = Split-Path -Parent $approvedConfig.Target
                    if ($dstDir -and -not (Test-Path -LiteralPath $dstDir)) {
                        New-Item -ItemType Directory -Path $dstDir -Force -ErrorAction Stop | Out-Null
                    }
                    Copy-Item -LiteralPath $approvedConfig.Backup -Destination $approvedConfig.Target -Force -ErrorAction Stop
                }
            } elseif (-not $script:deferUserDeletes -or (Test-WinMacOSKitPath -Path ([string]$approvedConfig.Target))) {
                Remove-ThemeObject -Path ([string]$approvedConfig.Target) -FileOnly
            } elseif (-not $script:limitedUserCleanupOk -and (Test-Path -LiteralPath ([string]$approvedConfig.Target))) {
                $extrasRestoreFailures++
                Write-WinMacOSLog -Message "Left $($approvedConfig.Target) in place because the non-elevated user cleanup step did not succeed." -Level 'ERROR' -LogName $logName
            }
        }
    }
}

# Remove extracted cursor files
if (-not $script:deferUserDeletes) {
    $cursorInstallDir = Join-Path $env:LOCALAPPDATA 'Win11MacOS\Cursors'
    Remove-ThemeObject -Path $cursorInstallDir
} elseif (-not $script:limitedUserCleanupOk) {
    Write-WinMacOSLog -Message 'Skipped removal of the cursor folder because the non-elevated user cleanup step did not succeed.' -Level 'WARN' -LogName $logName
}

# 6. Restart Explorer
try {
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-Process explorer.exe
} catch {}

# Restore kit directory ACLs captured before hardening. This does not change H3 restore logic.
try {
    Restore-WinMacOSAclSnapshot -LogName $logName
} catch {
    $extrasRestoreFailures++
    Write-WinMacOSLog -Message "Could not restore original kit ACLs: $_" -Level 'ERROR' -LogName $logName
}

# Keep the gap between purge and rewriting the uninstall marker invisible to FirstLogon.
$purgeLockHeld = $false
if ($Purge -and $extrasRestoreFailures -eq 0) {
    try {
        Enter-WinMacOSFirstLogonMutex -ErrorAction Stop
        $purgeLockHeld = $true
    } catch {
        $extrasRestoreFailures++
        Write-WinMacOSLog -Message "Purge skipped: $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
    }
}
if ($Purge -and $extrasRestoreFailures -gt 0) {
    Write-WinMacOSLog -Message 'Backup purge skipped because some additional features could not be restored.' -Level 'WARN' -LogName $logName
} elseif ($Purge) {
    foreach ($purgeTarget in @($backupDir, (Join-Path $kitRoot 'state'))) {
        try {
            Remove-WinMacOSSafeItem -Path $purgeTarget -Root @(Get-WinMacOSKitDeleteRoots) -LogName $logName -ErrorAction Stop | Out-Null
        } catch {
            Write-WinMacOSLog -Message "Could not purge $($purgeTarget): $_" -Level 'WARN' -LogName $logName
        }
    }
}

# -Purge removes the state directory; keep the marker that blocks automatic FirstLogon resume.
if ($Purge -and $extrasRestoreFailures -eq 0) {
    try {
        Write-WinMacOSUninstalledMarker -KitRoot $kitRoot -ErrorAction Stop
    } catch {
        $extrasRestoreFailures++
        Write-WinMacOSLog -Message "Could not restore the uninstall marker after purge: $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
    }
}
if ($purgeLockHeld) { Exit-WinMacOSFirstLogonMutex }
if ($script:deferUserDeletes -and -not $script:limitedUserCleanupOk) {
    $extrasRestoreFailures++
}

if ($extrasRestoreFailures -gt 0) {
    Write-WinMacOSLog -Message '=== Uninstall-MacOSTheme completed with restore errors; run it again to retry ===' -Level 'ERROR' -LogName $logName
    exit 1
}
try {
    Clear-WinMacOSStagingDirectory -RemoveDirectory
} catch {
    Write-WinMacOSLog -Message "Could not remove download staging directory: $_" -Level 'WARN' -LogName $logName
}

# Remove the primary Trust Report and recorded cursor check from the kit logs.
foreach ($reportName in @('trust-report.txt', 'cursor-verification.json')) {
    try {
        $reportLogDir = Join-Path $kitRoot 'logs'
        $reportLogFile = Join-Path $reportLogDir $reportName
        if (Test-Path -LiteralPath $reportLogFile) {
            Remove-WinMacOSSafeItem -Path $reportLogFile -Root $reportLogDir -FileOnly -LogName $logName -ErrorAction Stop | Out-Null
        }
    } catch {
        Write-WinMacOSLog -Message "Could not remove $reportName from kit logs: $_" -Level 'WARN' -LogName $logName
    }
}

Write-WinMacOSLog -Message '=== Uninstall-MacOSTheme completed (stock Windows 11 restored) ===' -LogName $logName
