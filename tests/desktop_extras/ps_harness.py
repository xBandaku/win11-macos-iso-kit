"""Run selected kit PowerShell functions in isolation with mocked Windows operations."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
EXTRAS = SCRIPTS / "lib" / "Extras.psm1"


def run_ps(tmp_path: Path, functions: list[tuple[str, str]], body: str) -> dict:
    """Load named (relative file, function) definitions and run body; print JSON via Result."""
    pwsh = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
    assert pwsh, "PowerShell is required for behavioral tests"
    harness = r'''
$ErrorActionPreference = 'Stop'
$PSDefaultParameterValues = @{}
$definitions = Get-Content -LiteralPath $env:QA_DEFS -Raw | ConvertFrom-Json
foreach ($d in @($definitions)) {
    $file = Join-Path $env:QA_SCRIPTS ([string]$d[0])
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "Parse error in $file" }
    $wanted = [string]$d[1]
    $found = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $wanted }, $true))
    if ($found.Count -ne 1) { throw "Expected one function $wanted in $file" }
    . ([scriptblock]::Create($found[0].Extent.Text))
}
$constants = @{}
$extraTokens = $null; $extraErrors = $null
$extraAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $env:QA_SCRIPTS 'lib/Extras.psm1'), [ref]$extraTokens, [ref]$extraErrors)
foreach ($a in $extraAst.EndBlock.Statements) {
    if ($a -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $a.Left.Extent.Text -match '^\$script:X\w+$') {
        . ([scriptblock]::Create($a.Extent.Text))
    }
}
function Check([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "CHECK FAILED: $Message" }
}
'''
    defs = tmp_path / "definitions.json"
    defs.write_text(json.dumps(functions), encoding="utf-8")
    script = tmp_path / "harness.ps1"
    guards = ""
    if any(token in body for token in ("FirstLogon-Setup.ps1", "Assert-WinMacOSFirstLogonCanContinue", "Enter-WinMacOSFirstLogonMutex")):
        import importlib.util
        helper_path = Path(__file__).resolve().with_name("firstlogon_guards.py")
        spec = importlib.util.spec_from_file_location("firstlogon_guards", helper_path)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        guard_loader = helper.guard_loader
        guards = guard_loader()
    script.write_text(chr(10).join([harness, guards, body, ""]), encoding="utf-8")
    output = tmp_path / "result.json"
    env = dict(os.environ, QA_DEFS=str(defs), QA_SCRIPTS=str(SCRIPTS),
               QA_TMP=str(tmp_path), QA_ROOT=str(ROOT), QA_RESULT=str(output),
               LOCALAPPDATA=str(tmp_path / "local"), APPDATA=str(tmp_path / "roaming"))
    p = subprocess.run([pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", str(script)],
                       capture_output=True, text=True, env=env, timeout=60)
    assert p.returncode == 0, f"PowerShell failed ({p.returncode}):\n{p.stdout}\n{p.stderr}"
    if output.exists():
        return json.loads(output.read_text(encoding="utf-8-sig"))
    return {}


def extra(*names: str) -> list[tuple[str, str]]:
    return [("lib/Extras.psm1", n) for n in names]


EXTRA_STATE = extra(
    "Get-XP", "Set-XP", "New-XState", "Get-XBackup", "Add-XEntry", "Ensure-XDir",
    "Read-XJson", "Write-XJson", "Convert-XRegPath", "Find-XEntry",
    "Get-XAllowedFiles", "Get-XImageGlassConfigRoots", "Test-XAllowedRestore",
    "Assert-XAllowedRestore", "Assert-XBackupFile", "Save-XRegistryTree",
    "Save-XValue", "Save-XFile", "Get-XFlag", "Set-XFlag", "Restore-XFile",
    "Remove-XGroupFiles", "Restore-XDesktopExtras",
) + [("lib/Common.psm1", "Write-WinMacOSAtomicText"), ("lib/Common.psm1", "Save-BackupState"),
     ("lib/Common.psm1", "Read-BackupState"),
     ("lib/Common.psm1", "Assert-WinMacOSNoReparsePoint"),
     ("lib/Common.psm1", "Assert-WinMacOSNotLink"),
     ("lib/Common.psm1", "Get-WinMacOSReparseTag")]

# Persist backup state through the kit's real serializer and atomic writer.
STATE_MOCKS = r'''
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    if ($Path.StartsWith($env:QA_TMP)) { $ChildPath = $ChildPath.Replace('\', '/') }
    if ($Path -match '^[A-Za-z]:\\') { return ($Path.TrimEnd('\') + '\' + $ChildPath.TrimStart('\')) }
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath
}
$script:Root = Join-Path $env:QA_TMP 'kit'
$script:BackupDir = Join-Path $script:Root 'backup'
$script:Bak = Join-Path $script:BackupDir 'extras'
$script:StateFile = Join-Path $script:BackupDir 'state.json'
[void][System.IO.Directory]::CreateDirectory($script:Bak)
[void][System.IO.Directory]::CreateDirectory($env:LOCALAPPDATA)
$script:Events = New-Object System.Collections.ArrayList
function Write-XLog { param($Message, $Level) }
function Initialize-WinMacOSDirectories { }
function Protect-WinMacOSBackupDirectory { }
function Save-XParents { param($Path, $Group) }
function Get-XPackageFamilies { param($App) return @() }
function Remove-XEmptyDirs { param($Group) }
function Stop-XDesktopExtras { }
function Get-XHotTask { return $null }
function Save-Result($Object) {
    [System.IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Object -Depth 40))
}
function Must-Throw([scriptblock]$Action, [string]$Message) {
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Check $threw $Message
}
Save-BackupState -State ([PSCustomObject]@{ schemaVersion = 1; extras = (New-XState) })
'''


KEYBOARD = EXTRA_STATE + extra(
    "Get-XKeyboardPath", "Get-XShortcutEntries", "Test-XSameShortcut",
    "New-XKeyboardDocument", "Enable-XCmdShortcuts", "Disable-XCmdShortcuts",
)

KEYBOARD_MOCKS = r'''
$kb = Get-XKeyboardPath
$ptFile = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
Ensure-XDir (Split-Path -Parent $kb)
function Get-XSource { param($Relative) return (Join-Path $env:QA_ROOT 'assets/configs/powertoys/keyboardmanager/cmd-shortcuts.json') }
function Stop-XPowerToys { [void]$script:Events.Add('stop'); return $null }
function Start-XPowerToys { param($Info) }
function Text([string]$File) { return [System.IO.File]::ReadAllText($File) }
function Put($Document) {
    [System.IO.File]::WriteAllText($kb, (ConvertTo-Json -InputObject $Document -Depth 40))
}
$initial = Read-XJson (Get-XSource 'unused')
$initialKit = @($initial.remapShortcuts.global)
Check ($initialKit.Count -eq 12) 'Expected 12 kit shortcuts'
$initial | Add-Member -NotePropertyName originalOnly -NotePropertyValue 'remove me later'
$initial.remapShortcuts.global = @([PSCustomObject]@{ originalKeys='17;112'; newRemapKeys='17;113'; operationType=0 })
Put $initial
Write-XJson -Path $ptFile -Data ([PSCustomObject]@{ enabled=[PSCustomObject]@{ 'Keyboard Manager'=$false; Other=$true } })
'''

FILE_PATH_ADAPTER = r'''# The kit runs on Windows and rejects forward slashes. Translate temporary Linux
# file paths to equivalent Windows paths before calling the real allowlist.
function To-QAWindows([string]$Value) {
    $base = $env:QA_TMP
    if ($Value.StartsWith($base)) { return ('C:\QA' + $Value.Substring($base.Length)).Replace('/', '\') }
    return $Value
}
$script:cmd1 = Get-Command Test-XAllowedRestore -CommandType Function
$script:QARealAllowedRestore = $script:cmd1.ScriptBlock
function Test-XAllowedRestore {
    param([ValidateSet('registry', 'values', 'files', 'dirs')][string]$Type, $Entry)
    if ($Type -in @('files', 'dirs') -and $null -ne $Entry) {
        $copy = $Entry | Select-Object *
        if ($copy.PSObject.Properties['Target']) {
            $copy.Target = To-QAWindows ([string]$copy.Target)
        }
        $Entry = $copy
    }
    & $script:QARealAllowedRestore -Type $Type -Entry $Entry
}
$script:QARealAllowedFiles = (Get-Command Get-XAllowedFiles -CommandType Function).ScriptBlock
function Get-XAllowedFiles {
    param([string]$Group)
    foreach ($f in @(& $script:QARealAllowedFiles -Group $Group)) {
        if ($f) { To-QAWindows ([string]$f) }
    }
}
$script:QARealImageRoots = (Get-Command Get-XImageGlassConfigRoots -CommandType Function).ScriptBlock
function Get-XImageGlassConfigRoots {
    foreach ($f in @(& $script:QARealImageRoots)) {
        if ($f) { To-QAWindows ([string]$f) }
    }
}
'''
