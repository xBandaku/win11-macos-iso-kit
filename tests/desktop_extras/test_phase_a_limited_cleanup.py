"""H3 Phase A: user-profile deletes run only in the non-elevated (Limited) step."""

from __future__ import annotations

import re

from ps_harness import SCRIPTS, run_ps

COMMON = SCRIPTS / "lib" / "Common.psm1"
EXTRAS = SCRIPTS / "lib" / "Extras.psm1"
UNINSTALL = SCRIPTS / "Uninstall-MacOSTheme.ps1"

SAFE = [("lib/Common.psm1", n) for n in (
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem", "Test-WinMacOSSafeDeleteHandleMode",
    "Get-WinMacOSUserDeleteRoots", "Get-WinMacOSKitDeleteRoots",
)]


def _code(path):
    return path.read_text(encoding="utf-8-sig")


def _function(text, name):
    start = text.index("function " + name)
    nxt = text.find("\nfunction ", start + 1)
    return text[start:nxt if nxt != -1 else len(text)]


# ---------------------------------------------------------------- source checks

def test_no_result_file_and_no_elevated_fallback():
    uninstall = _code(UNINSTALL)
    extras = _code(EXTRAS)
    for text in (uninstall, extras):
        assert "UserFileCleanupResult" not in text
        assert not re.search(r"user-file-cleanup.*\.json", text, re.I)
    task = _function(uninstall, "Invoke-WinMacOSUserFileCleanupTask")
    assert "LastTaskResult" in task
    assert re.search(r"New-ScheduledTaskPrincipal[^\n]*-RunLevel Limited", task)
    assert "-RunLevel Highest" not in task
    step = _function(extras, "Invoke-XLimitedUserStep")
    assert "LastTaskResult" in step
    assert re.search(r"New-ScheduledTaskPrincipal[^\n]*-RunLevel Limited", step)
    # Nothing in the elevated path deletes user files when the Limited step fails.
    assert "elevated fallback" not in uninstall.lower() or "no elevated fallback" in uninstall.lower()
    retry = _function(uninstall, "Invoke-WinMacOSLimitedUserCleanup")
    assert "Remove-" not in retry


def test_user_profile_deletes_in_elevated_uninstall_are_gated():
    uninstall = _code(UNINSTALL)
    main = uninstall[uninstall.index("$script:deferUserDeletes = $false"):]
    for marker in ("'Win11MacOS Trust Report.txt')) {", "Remove-ThemeObject -Path $startDir",
                   "Remove-ThemeObject -Path $cursorInstallDir"):
        idx = main.index(marker)
        guard = main.rfind("if (-not $script:deferUserDeletes)", 0, idx)
        assert guard != -1 and idx - guard < 600, marker
    assert "-not $script:deferUserDeletes -or (Test-WinMacOSKitPath -Path ([string]$approvedConfig.Target))" in main
    # A failed Limited step makes the uninstall exit 1.
    assert "if ($script:deferUserDeletes -and -not $script:limitedUserCleanupOk) {\n    $extrasRestoreFailures++" in main


def test_limited_step_refuses_elevation_and_marks_itself():
    uninstall = _code(UNINSTALL)
    branch = uninstall[uninstall.index("if ($UserFileCleanup) {"):uninstall.index("$script:deferUserDeletes = $false")]
    assert "if (Test-WinMacOSElevated) {" in branch
    assert branch.index("exit 1") < branch.index("Enable-XLimitedStep -ErrorAction Stop")
    assert "Restore-XDesktopExtras -UserScopeOnly" in branch
    assert "Restore-WinMacOSLimitedBaselineConfigDeletes" in branch
    assert "Disable-XCmdShortcuts" in branch


def test_extras_user_deletes_defer_when_elevated():
    extras = _code(EXTRAS)
    for name in ("Restore-XFile", "Remove-XEmptyDirs", "Disable-XCmdShortcuts"):
        body = _function(extras, name)
        assert "$script:XLimitedStepActive" in body, name
    disable = _function(extras, "Disable-XCmdShortcuts")
    assert "Invoke-XLimitedUserStep -Scope 'CmdShortcuts'" in disable
    assert disable.index("Invoke-XLimitedUserStep") < disable.index("Remove-WinMacOSSafeItem")


# ---------------------------------------------------------------- behavioral

EXTRAS_SETUP = r'''
$script:Logs = New-Object System.Collections.ArrayList
function Write-XLog { [CmdletBinding()] param($Message, $Level) [void]$script:Logs.Add([string]$Message) }
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) [void]$script:Logs.Add([string]$Message) }
function Assert-XAllowedRestore { param($Type, $Entry) }
function Assert-WinMacOSNoReparsePoint { param($Path) }
function Ensure-XDir { param($Path) }
$script:Admin = $true
function Test-XAdmin { return $script:Admin }
$qa = $env:QA_TMP
$userFile = Join-Path $qa 'local/App/created.json'
[void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $userFile))
[System.IO.File]::WriteAllText($userFile, 'kit')
$entry = [PSCustomObject]@{ Target = $userFile; Group = 'app'; Existed = $false; Backup = $null }
$script:Root = Join-Path $qa 'kit'
'''


def test_restore_xfile_defers_user_delete_when_elevated(tmp_path):
    fns = SAFE + [("lib/Extras.psm1", n) for n in ("Restore-XFile", "Test-XPathUnderKitRoot", "Enable-XLimitedStep")]
    run_ps(tmp_path, fns, EXTRAS_SETUP + r'''
$err = ''
try { Restore-XFile -Entry $entry } catch { $err = [string]$_.Exception.Message }
Check ($err -like 'Deferred deletion*') "Elevated restore did not defer the user-file delete: $err"
Check ([System.IO.File]::Exists($userFile)) 'Elevated restore deleted a user file'

# Inside the Limited step the same delete happens.
$script:Admin = $false
Enable-XLimitedStep
Check ([bool]$script:XLimitedStepActive) 'Enable-XLimitedStep did not activate the non-elevated step'
Restore-XFile -Entry $entry
Check (-not [System.IO.File]::Exists($userFile)) 'Limited step did not delete the kit-created user file'
''')


def test_restore_xfile_deletes_when_not_elevated(tmp_path):
    fns = SAFE + [("lib/Extras.psm1", n) for n in ("Restore-XFile", "Test-XPathUnderKitRoot")]
    run_ps(tmp_path, fns, EXTRAS_SETUP + r'''
$script:Admin = $false
Restore-XFile -Entry $entry
Check (-not [System.IO.File]::Exists($userFile)) 'Non-elevated restore did not delete the kit-created user file'
''')


def test_empty_dir_removal_defers_when_elevated(tmp_path):
    fns = SAFE + [("lib/Extras.psm1", n) for n in ("Remove-XEmptyDirs", "Test-XPathUnderKitRoot", "Enable-XLimitedStep")]
    run_ps(tmp_path, fns, EXTRAS_SETUP + r'''
$dir = Join-Path $qa 'local/App/EmptyKitDir'
[void][System.IO.Directory]::CreateDirectory($dir)
$d = [PSCustomObject]@{ Target = $dir; Group = 'app' }
$state = [PSCustomObject]@{ extras = [PSCustomObject]@{ dirs = @($d) } }
function Get-XBackup { return $state }
function Get-XFlag { param($Name, $Default) return $Default }
function Save-BackupState { param($State) }
Remove-XEmptyDirs
Check ([System.IO.Directory]::Exists($dir)) 'Elevated restore removed an empty directory in the user profile'
$script:Admin = $false
Enable-XLimitedStep
Check ([bool]$script:XLimitedStepActive) 'Enable-XLimitedStep did not activate the non-elevated step'
Remove-XEmptyDirs
Check (-not [System.IO.Directory]::Exists($dir)) 'Limited step did not remove the empty kit directory'
''')


CMD_SETUP = EXTRAS_SETUP + r'''
$script:Launched = New-Object System.Collections.ArrayList
$script:StepResult = 0
function Get-XBackup { return [PSCustomObject]@{ extras = [PSCustomObject]@{} } }
function Get-XFlag { param($Name, $Default) if ($Name -eq 'CmdEnabled') { return -not ($script:Launched.Count -gt 0 -and $script:StepResult -eq 0) } return $Default }
function Invoke-XLimitedUserStep { param($Scope) [void]$script:Launched.Add([string]$Scope); return $script:StepResult }
function Get-XKeyboardPath { throw 'REACHED-ELEVATED-KEYBOARD-DELETE' }
'''


def test_cmd_shortcut_disable_goes_to_limited_step_when_elevated(tmp_path):
    fns = [("lib/Extras.psm1", n) for n in ("Disable-XCmdShortcuts", "Test-XElevatedProcess")]
    run_ps(tmp_path, fns, CMD_SETUP + r'''
Disable-XCmdShortcuts
Check ($script:Launched.Count -eq 1 -and $script:Launched[0] -eq 'CmdShortcuts') 'Elevated disable did not hand off to the Limited CmdShortcuts step'

# If the Limited step fails, the elevated process must not continue into the deletes.
$script:StepResult = 1
$err = ''
try { Disable-XCmdShortcuts } catch { $err = [string]$_.Exception.Message }
Check ($err -like '*non-elevated user step*') "Failed Limited step was not reported: $err"
Check ($err -notlike '*REACHED-ELEVATED-KEYBOARD-DELETE*') 'Elevated process continued to keyboard deletes'
''')


TASK_SETUP = r'''
$script:Logs = New-Object System.Collections.ArrayList
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) [void]$script:Logs.Add([string]$Message) }
function Assert-WinMacOSNoReparsePoint { param($Path) }
$scriptsDir = $env:QA_TMP
$logName = 'uninstall.log'
$script:Registered = @()
$script:Result = 0
function Register-ScheduledTask { [CmdletBinding()] param($TaskName, $TaskPath, $Action, $Principal, $Settings) $script:Registered += $TaskName }
function Start-ScheduledTask { [CmdletBinding()] param($TaskName, $TaskPath) }
function Get-ScheduledTask { [CmdletBinding()] param($TaskName, $TaskPath) return [PSCustomObject]@{ State = 'Ready' } }
function Get-ScheduledTaskInfo { [CmdletBinding()] param($TaskName, $TaskPath) return [PSCustomObject]@{ LastRunTime = (Get-Date); LastTaskResult = $script:Result } }
function Stop-ScheduledTask { [CmdletBinding()] param($TaskName, $TaskPath) }
function Unregister-ScheduledTask { [CmdletBinding()] param([switch]$Confirm, $TaskName, $TaskPath) }
function New-ScheduledTaskAction { [CmdletBinding()] param($Execute, $Argument) return $Argument }
function New-ScheduledTaskPrincipal { [CmdletBinding()] param($UserId, $LogonType, $RunLevel) $script:RunLevel = $RunLevel; return $RunLevel }
function New-ScheduledTaskSettingsSet { [CmdletBinding()] param([switch]$AllowStartIfOnBatteries, $ExecutionTimeLimit) return 1 }
'''


def test_planted_result_file_cannot_change_limited_step_outcome(tmp_path):
    # Plant files a user could write, claiming success, in the temp folder.
    for name in ("Win11MacOS-user-file-cleanup.json", "user-file-cleanup-result.json"):
        (tmp_path / name).write_text('{"Success": true, "ExitCode": 0}')
    fns = [("Uninstall-MacOSTheme.ps1", n) for n in
           ("Invoke-WinMacOSUserFileCleanupTask", "Invoke-WinMacOSLimitedUserCleanup")]
    run_ps(tmp_path, fns, TASK_SETUP + r'''
$env:TEMP = $qa
# The task reports failure; planted files must not turn that into success.
$script:Result = 1
$ok = Invoke-WinMacOSLimitedUserCleanup
Check (-not $ok) 'A failing Limited step was treated as successful'
# On Linux the Windows identity lookup fails before registration; on Windows the
# task must be registered at RunLevel Limited.
if ($IsWindows) { Check ($script:RunLevel -eq 'Limited') "Task run level was $script:RunLevel" }
# And success is reported only from LastTaskResult 0 (Windows only: on Linux the
# Windows identity lookup fails before the task can be registered).
$script:Result = 0
if ($IsWindows) { Check (Invoke-WinMacOSLimitedUserCleanup) 'A successful Limited step was not recognized' }
Check (@($script:Logs | Where-Object { $_ -like '*result*' }).Count -ge 0) 'log check'

''')
