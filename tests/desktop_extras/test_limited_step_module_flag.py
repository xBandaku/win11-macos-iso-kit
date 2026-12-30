"""H3: only the module-scoped Extras flag may mark the non-elevated cleanup step."""

from __future__ import annotations

import re

import pytest

from ps_harness import SCRIPTS, run_ps
from test_phase_a_limited_cleanup import SAFE, EXTRAS_SETUP, CMD_SETUP

EXTRAS = SCRIPTS / "lib" / "Extras.psm1"
UNINSTALL = SCRIPTS / "Uninstall-MacOSTheme.ps1"

SPOOF = r'''
$env:WINMACOS_LIMITED_USER_STEP = '1'
$script:Admin = $true
$script:Deletes = New-Object System.Collections.ArrayList
function Remove-WinMacOSSafeItem { [CmdletBinding()] param($Path, $Root, [switch]$FileOnly, $LogName) [void]$script:Deletes.Add([string]$Path) }

$dir = Join-Path $qa 'local/App/EmptyKitDir'
[void][System.IO.Directory]::CreateDirectory($dir)
'''


def ex(*names):
    return [("lib/Extras.psm1", n) for n in names]


def test_old_environment_variable_is_not_used():
    for path in (EXTRAS, UNINSTALL):
        text = path.read_text(encoding="utf-8-sig")
        # The variable may appear neither as a read nor as a write.
        assert "WINMACOS_LIMITED_USER_STEP" not in text.upper(), path.name
        assert not re.search(r"(?i)\$\{?env:\w+\}?\s*(-eq|-ne|-match|-like)", text), path.name

    extras = EXTRAS.read_text(encoding="utf-8-sig")
    uninstall = UNINSTALL.read_text(encoding="utf-8-sig")
    assignments = [m.group(0) for m in re.finditer(r"(?m)^\s*\$script:XLimitedStepActive\s*=\s*\$\w+", extras)]
    assert sum(a.endswith("$true") for a in assignments) == 1
    start = extras.index("function Enable-XLimitedStep")
    end = extras.index("function Test-XDeferUserDelete")
    assert "$script:XLimitedStepActive = $true" in extras[start:end]
    assert "'Enable-XLimitedStep'" in extras[extras.index("Export-ModuleMember"):]

    calls = [m.start() for m in re.finditer(r"(?m)^\s*Enable-XLimitedStep\b", uninstall)]
    assert len(calls) == 1
    begin = uninstall.index("if ($UserFileCleanup) {")
    finish = uninstall.index("$script:deferUserDeletes = $false")
    assert begin < calls[0] < finish
    assert uninstall.index("if (Test-WinMacOSElevated) {", begin) < calls[0]
    assert "$script:XLimitedStepActive =" not in uninstall


def test_spoofed_environment_does_not_let_elevated_restore_delete_user_file(tmp_path):
    run_ps(tmp_path, SAFE + ex("Restore-XFile", "Test-XPathUnderKitRoot", "Enable-XLimitedStep", "Test-XDeferUserDelete", "Test-XElevatedProcess"), EXTRAS_SETUP + SPOOF + r'''
# Keep the real safe-delete helper so a regression would actually remove the file.
$err = ''
try { Restore-XFile -Entry $entry } catch { $err = [string]$_.Exception.Message }
Check ($err -like 'Deferred deletion*') "Spoofed environment changed Restore-XFile: $err"
Check ($script:Deletes.Count -eq 0) "Elevated restore attempted deletes: $($script:Deletes -join ', ')"
Check ([System.IO.File]::Exists($userFile)) 'Elevated restore deleted the user file'
Check (-not [bool]$script:XLimitedStepActive) 'Environment variable activated the Limited step'
Check (Test-XDeferUserDelete) 'Test-XDeferUserDelete trusted the environment variable'
''')


def test_spoofed_environment_does_not_let_elevated_restore_delete_empty_dir(tmp_path):
    run_ps(tmp_path, SAFE + ex("Remove-XEmptyDirs", "Test-XPathUnderKitRoot"), EXTRAS_SETUP + SPOOF + r'''
$d = [PSCustomObject]@{ Target = $dir; Group = 'app' }
$script:State = [PSCustomObject]@{ extras = [PSCustomObject]@{ dirs = @($d) } }
function Get-XBackup { return $script:State }
function Get-XFlag { param($Name, $Default) return $Default }
function Save-BackupState { param($State) }
Remove-XEmptyDirs
Check ($script:Deletes.Count -eq 0) "Elevated restore attempted deletes: $($script:Deletes -join ', ')"
Check ([System.IO.Directory]::Exists($dir)) 'Elevated restore removed the user directory'
Check (@($script:State.extras.dirs).Count -eq 1) 'Deferred directory was not retained'
Check (-not [bool]$script:XLimitedStepActive) 'Environment variable activated the Limited step'
''')


@pytest.mark.parametrize("step_result", [0, 1])
def test_spoofed_environment_keeps_cmd_shortcuts_in_limited_step(tmp_path, step_result):
    run_ps(tmp_path, SAFE + ex("Disable-XCmdShortcuts"), CMD_SETUP + SPOOF + f"$script:StepResult = {step_result}\n" + r'''
$err = ''
try { Disable-XCmdShortcuts } catch { $err = [string]$_.Exception.Message }
Check ($script:Launched.Count -eq 1 -and $script:Launched[0] -eq 'CmdShortcuts') "Elevated disable did not hand off to the Limited step: $err"
Check ($err -notlike '*REACHED-ELEVATED-KEYBOARD-DELETE*') 'Elevated process entered keyboard cleanup'
if ($script:StepResult -eq 0) {
    Check ($err -eq '') "Unexpected error: $err"
} else {
    Check ($err -like '*non-elevated user step*') "Failed Limited step was not reported: $err"
}
Check ($script:Deletes.Count -eq 0) 'Elevated keyboard cleanup attempted deletes'
''')


@pytest.mark.parametrize("user_scope_only", [False, True])
def test_spoofed_environment_restore_keeps_keyboard_and_user_files(tmp_path, user_scope_only):
    body = EXTRAS_SETUP + SPOOF + r'''
$script:Launched = New-Object System.Collections.ArrayList
$kb = Join-Path $qa 'local/App/keyboard.json'
[System.IO.File]::WriteAllText($kb, 'keyboard')
$d = [PSCustomObject]@{ Target = $dir; Group = 'app' }
$script:State = [PSCustomObject]@{ extras = [PSCustomObject]@{
    firewall = @(); values = @(); registry = @(); flags = [PSCustomObject]@{}
    files = @($entry, [PSCustomObject]@{ Target = $kb; Group = 'keyboard'; Existed = $false; Backup = $null })
    dirs = @($d)
} }
function Get-XBackup { return $script:State }
function Save-BackupState { param($State) }
function Get-XFlag { param($Name, $Default) if ($Name -eq 'CmdEnabled') { return $true } return $Default }
function Get-XP { param($Object, $Name, $Default) if ($Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name } return $Default }
function Stop-XDesktopExtras { }
function Get-XHotTask { return $null }
function Invoke-XLimitedUserStep { param($Scope) [void]$script:Launched.Add([string]$Scope); return 1 }
function Get-XKeyboardPath { throw 'REACHED-ELEVATED-KEYBOARD-DELETE' }
'''
    call = "Restore-XDesktopExtras -UserScopeOnly" if user_scope_only else "Restore-XDesktopExtras"
    run_ps(tmp_path, SAFE + ex("Restore-XDesktopExtras", "Restore-XFile", "Remove-XEmptyDirs", "Disable-XCmdShortcuts", "Test-XPathUnderKitRoot"),
           body + "\n$failed = " + call + " | Select-Object -Last 1\n" + r'''
Check ($script:Launched.Count -eq 1 -and $script:Launched[0] -eq 'CmdShortcuts') 'Restore did not hand keyboard cleanup to the Limited step'
Check (-not (@($script:Logs | Where-Object { $_ -like '*REACHED-ELEVATED-KEYBOARD-DELETE*' }).Count)) 'Elevated restore entered keyboard cleanup'
Check ($script:Deletes.Count -eq 0) "Elevated restore attempted deletes: $($script:Deletes -join ', ')"
Check ([System.IO.File]::Exists($kb)) 'Keyboard file was deleted'
Check ([System.IO.File]::Exists($userFile)) 'User file was deleted'
Check ([System.IO.Directory]::Exists($dir)) 'User directory was deleted'
Check ([int]$failed -gt 0) 'Restore did not report the deferred cleanup'
''')


def test_enable_limited_step_refuses_when_elevated(tmp_path):
    run_ps(tmp_path, SAFE + ex("Enable-XLimitedStep", "Restore-XFile", "Test-XPathUnderKitRoot"), EXTRAS_SETUP + SPOOF + r'''
$refused = $false
try { Enable-XLimitedStep } catch { $refused = $true }
Check $refused 'Enable-XLimitedStep did not refuse an elevated token'
Check (-not [bool]$script:XLimitedStepActive) 'Flag was set for an elevated token'

# A stale true value is cleared when the current token is elevated.
$script:XLimitedStepActive = $true
$refused = $false
try { Enable-XLimitedStep } catch { $refused = $true }
Check $refused 'Enable-XLimitedStep did not refuse again'
Check (-not [bool]$script:XLimitedStepActive) 'Stale flag was not cleared'

$script:Admin = $false
Enable-XLimitedStep
Check ([bool]$script:XLimitedStepActive) 'Non-elevated token could not enable the Limited step'
Restore-XFile -Entry $entry
Check ($script:Deletes.Count -eq 1) 'Enabled Limited step did not delete the kit-created user file'
''')


@pytest.mark.parametrize("mode", ["elevated", "enable-refuses", "non-elevated"])
def test_uninstall_enables_limited_step_only_after_checking_elevation(tmp_path, mode):
    body = r'''
$qa = $env:QA_TMP
$script:Logs = New-Object System.Collections.ArrayList
$script:Events = New-Object System.Collections.ArrayList
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) }
$tokens = $null; $errors = $null
$file = Join-Path $env:QA_SCRIPTS 'Uninstall-MacOSTheme.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
$branch = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and
    $_.Clauses[0].Item1.Extent.Text -eq '$UserFileCleanup'
})
Check ($branch.Count -eq 1) 'User cleanup branch not found'

$kit = Join-Path $qa 'kit'
$scriptsDir = $kit
[void][System.IO.Directory]::CreateDirectory((Join-Path $kit 'lib'))
[System.IO.File]::WriteAllText((Join-Path $kit 'lib/Extras.psm1'), '')
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath ($ChildPath.Replace('\', '/'))
}
function Import-Module { [CmdletBinding()] param([Parameter(Position=0)]$Name, [switch]$Force) [void]$script:Events.Add('import') }
function Enable-XLimitedStep { [CmdletBinding()] param() [void]$script:Events.Add('enable'); if ($script:Mode -eq 'enable-refuses') { throw 'refused' } }
function Disable-XCmdShortcuts { [CmdletBinding()] param() [void]$script:Events.Add('disable') }
function Get-XFlag { param($Name, $Default) return $false }
function Remove-WinMacOSUserFiles { [void]$script:Events.Add('delete'); return 0 }
function Stop-XDesktopExtras { }
function Restore-XDesktopExtras { param([switch]$UserScopeOnly, [switch]$SkipCmdRetry) return 0 }
function Restore-WinMacOSLimitedBaselineConfigDeletes { return 0 }
function Test-WinMacOSElevated { return ($script:Mode -eq 'elevated') }
$UserFileCleanup = $true
$UserCleanupScope = 'All'
$logName = 'uninstall.log'
$env:WINMACOS_LIMITED_USER_STEP = '1'
'''
    run_ps(tmp_path, ex("Test-XElevatedProcess", "Test-XDeferUserDelete"), body + f"\n$script:Mode = '{mode}'\n" + r'''
# Run the branch in a child PowerShell-independent way: replace exit with a recorded code.
$code = $branch[0].Extent.Text -replace '(?m)^(\s*)exit (\d)\s*$', '$1throw "QA-EXIT-$2"'
$exit = ''
try { . ([scriptblock]::Create($code)) } catch { $exit = [string]$_.Exception.Message }
$events = $script:Events -join ','
switch ($script:Mode) {
    'elevated' {
        Check ($exit -eq 'QA-EXIT-1') "Elevated cleanup was not refused: $exit"
        Check ($events -eq '') "Elevated cleanup ran actions: $events"
    }
    'enable-refuses' {
        Check ($exit -eq 'QA-EXIT-1') "Refused enable did not stop cleanup: $exit"
        Check ($events -eq 'import,enable') "Cleanup continued after Enable-XLimitedStep refused: $events"
    }
    'non-elevated' {
        Check ($exit -eq 'QA-EXIT-0') "Non-elevated cleanup failed: $exit"
        Check ($events -eq 'import,enable,disable,delete') "Unexpected cleanup order: $events"
    }
}
''')


def test_delete_and_elevation_functions_read_no_environment_variables(tmp_path):
    run_ps(tmp_path, ex("Test-XElevatedProcess", "Test-XDeferUserDelete"), r"""
$wanted = @('Enable-XLimitedStep', 'Test-XElevatedProcess', 'Test-XDeferUserDelete',
            'Restore-XFile', 'Remove-XEmptyDirs', 'Disable-XCmdShortcuts', 'Test-XAdmin',
            'Test-WinMacOSElevated', 'Invoke-WinMacOSLimitedUserCleanup')
foreach ($rel in @('lib/Extras.psm1', 'Uninstall-MacOSTheme.ps1')) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $env:QA_SCRIPTS $rel), [ref]$tokens, [ref]$errors)
    Check ($errors.Count -eq 0) "Parse error in $rel"
    $functions = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($f in $functions) {
        if ($f.Name -notin $wanted) { continue }
        $vars = @($f.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))
        foreach ($v in $vars) {
            $path = $v.VariablePath.UserPath
            if ($path -like 'env:*') {
                # The only permitted environment read builds the location of PowerToys settings.
                Check ($f.Name -eq 'Disable-XCmdShortcuts' -and $path -ieq 'env:LOCALAPPDATA') "$($f.Name) reads $path"
            }
        }
        $withoutPath = $f.Extent.Text -replace '\$env:LOCALAPPDATA', ''
        Check ($withoutPath -notmatch '(?i)GetEnvironmentVariable|Env:') "$($f.Name) reads the environment indirectly"
    }
}
""")


# The injection point is honored only by the non-Windows harness.
linux_injection = pytest.mark.skipif(
    __import__("sys").platform == "win32",
    reason="The integrity test injection point is ignored on Windows; Windows VM tests use the real token",
)

INTEGRITY_FNS = ex("Get-XLimitedStepIntegritySource", "Get-XLimitedStepIntegrityRid", "Enable-XLimitedStep")


@linux_injection
@pytest.mark.parametrize(
    "query,allowed",
    [
        ("return [uint32]0x3000", False),
        ("return [uint32]0x4000", False),
        ("return [uint32]0x2000", True),
        ("throw 'integrity query failed'", False),
        ("return $null", False),
        ("return $false", False),
        ("return [int]-1", False),
    ],
    ids=["high", "system", "medium", "throws", "null", "false", "negative"],
)
def test_enable_limited_step_uses_token_integrity(tmp_path, query, allowed):
    expected = "$true" if allowed else "$false"
    run_ps(tmp_path, INTEGRITY_FNS, EXTRAS_SETUP + r'''
$script:Admin = $false
$script:Queries = 0
''' + "\n$script:XLimitedStepIntegrityTestQuery = { $script:Queries++; " + (
        query if query.startswith("throw") else query
    ) + " }\n$expected = " + expected + "\n" + r'''
$script:XLimitedStepActive = $true
$refused = $false
try { Enable-XLimitedStep -ErrorAction Stop } catch { $refused = $true }
Check ($script:Queries -eq 1) "Integrity query ran $($script:Queries) times"
if ($expected) {
    Check (-not $refused) 'Medium integrity token was refused'
    Check ([bool]$script:XLimitedStepActive) 'Medium integrity token did not enable the Limited step'
    # Medium integrity must not override an administrator token.
    $script:Admin = $true
    $refused = $false
    try { Enable-XLimitedStep -ErrorAction Stop } catch { $refused = $true }
    Check $refused 'Administrator token was allowed despite medium integrity'
    Check (-not [bool]$script:XLimitedStepActive) 'Administrator token left the flag set'
} else {
    Check $refused 'Integrity result did not cause a refusal'
    Check (-not [bool]$script:XLimitedStepActive) 'Refused integrity result left the flag set'
}
''')


def test_integrity_check_uses_token_query_and_not_claims(tmp_path):
    text = EXTRAS.read_text(encoding="utf-8-sig")
    section = text[text.index("$script:XLimitedStepIntegrityTestQuery = $null"):text.index("function Test-XDeferUserDelete")]
    assert ".Claims" not in section
    for name in ("OpenProcessToken", "GetTokenInformation", "TokenIntegrityLevel = 25",
                 "TOKEN_MANDATORY_LABEL", "GetSidSubAuthorityCount", "GetSidSubAuthority", "0x3000"):
        assert name in section, name
    run_ps(tmp_path, INTEGRITY_FNS, r'''
Add-Type -TypeDefinition (Get-XLimitedStepIntegritySource) -ErrorAction Stop
$method = [WinMacOSExtrasTokenIntegrity].GetMethod('GetIntegrityRid')
Check ($null -ne $method -and $method.ReturnType -eq [uint32]) 'Native integrity query did not compile'
if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
    $failed = $false
    try { Get-XLimitedStepIntegrityRid | Out-Null } catch { $failed = $true }
    Check $failed 'Integrity query without a native token or test query did not fail'
}
''')
