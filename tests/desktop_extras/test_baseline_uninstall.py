"""Security requirements for restoring the baseline configuration during uninstall."""

from __future__ import annotations

import json
import re

import pytest

from ps_harness import EXTRA_STATE, SCRIPTS, STATE_MOCKS, run_ps
from test_desktop_extras import code_of, read, rel

UNINSTALL = SCRIPTS / "Uninstall-MacOSTheme.ps1"

MUTATION = re.compile(
    r"(?i)\b(?:Copy-Item|Move-Item|Remove-Item|Remove-ThemeObject|Clear-Item|"
    r"Set-Content|Add-Content|Out-File|New-Item|Write-WinMacOSAtomicText|Write-XJson|"
    r"Copy-XFile|Restore-XFile)\b"
    r"|\[(?:System\.)?IO\.(?:File|Directory)\]::(?:Copy|Move|Delete|Write\w*|Replace|Create\w*)\s*\("
)


def location(code: str, offset: int) -> str:
    line = code.count("\n", 0, offset) + 1
    return f"{rel(UNINSTALL)}:{line}"


def restore_section() -> tuple[str, int, str]:
    """Extract the baseline config restore, excluding the enclosing block's last brace."""
    text = read(UNINSTALL).replace("\r\n", "\n")
    start = text.find("# Restore config files")
    assert start >= 0, f"{rel(UNINSTALL)}: baseline configuration restore section not found"
    end = text.find("# Remove extracted cursor files", start)
    assert end > start, f"{rel(UNINSTALL)}: end of baseline configuration restore section not found"
    region = text[start:end].rstrip()
    assert region.endswith("}"), f"{rel(UNINSTALL)}: unexpected end of baseline restore block"
    region = region[:region.rfind("}")].rstrip()
    code = code_of(UNINSTALL).replace("\r\n", "\n")
    return region, start, code[start:start + len(region)]


def function_body(path, name: str) -> str:
    code = code_of(path)
    m = re.search(r"(?im)^function\s+" + re.escape(name) + r"\b[^\n]*\{", code)
    assert m, f"{rel(path)}: missing function {name}"
    end = re.search(r"(?m)^\}[ \t]*$", code[m.end():])
    assert end, f"{rel(path)}: cannot find end of {name}"
    return code[m.start():m.end() + end.end()]


def test_baseline_uninstall_restore_checks_allowlist_before_mutation():
    _, start, code = restore_section()
    text = read(UNINSTALL)
    common = SCRIPTS / "lib" / "Common.psm1"
    apply = code_of(SCRIPTS / "Apply-MacOSTheme.ps1")

    assert re.search(r"\$configTargets\s*=\s*Get-WinMacOSThemeConfigTargets\b", apply), \
        "Apply-MacOSTheme.ps1 does not use the shared baseline configuration allowlist"
    resolver = function_body(common, "Resolve-WinMacOSThemeConfigRestore")
    assert re.search(r"\$allowed\s*=\s*Get-WinMacOSThemeConfigTargets\b", resolver), \
        "Baseline resolver does not consult the shared configuration allowlist"
    assert re.search(r"if\s*\(-not\s+\$isAllowed\)\s*\{\s*throw\b", resolver), \
        "Baseline resolver does not reject targets outside the allowlist"

    call = re.search(r"\bResolve-WinMacOSThemeConfigRestore\s+-Name\s+\(?\[string\]\$prop\.Name\)?\s+-Entry\s+\$entry\b", code)
    if not call:
        mutations = list(MUTATION.finditer(code))
        details = [
            f"{location(text, start + m.start())}: {m.group(0)}"
            for m in mutations
        ]
        raise AssertionError(
            "Baseline uninstall restore does not consult the shared allowlist before copying or deleting:\n"
            + "\n".join(details)
        )

    reject = re.search(
        r"if\s*\(\$null\s+-eq\s+\$approvedConfig\)\s*\{\s*continue\s*\}",
        code[call.end():],
    )
    assert reject, f"{location(text, start + call.start())}: rejected baseline entry does not skip restoration"
    gate_end = call.end() + reject.end()

    mutations = list(MUTATION.finditer(code))
    assert any(m.group(0).lower() == "copy-item" for m in mutations), "Baseline restore copy not found"
    assert any(m.group(0).lower() in {"remove-themeobject", "remove-item"} for m in mutations), \
        "Baseline restore deletion not found"
    problems = [
        f"{location(text, start + m.start())}: {m.group(0)} occurs before the baseline allowlist rejects unsafe entries"
        for m in mutations if m.start() < gate_end
    ]
    assert not problems, "\n".join(problems)

    after = code[gate_end:]
    assert re.search(r"Copy-Item\s+-LiteralPath\s+\$approvedConfig\.Backup\s+-Destination\s+\$approvedConfig\.Target\b", after)
    assert re.search(r"Remove-ThemeObject\s+-Path\s+\(\[string\]\$approvedConfig\.Target\)", after)
    assert not re.search(r"\$entry\.(?:Target|Backup)\b", after), \
        "Baseline restore uses the original snapshot paths after validation"


LOAD_FUNCTIONS = r'''
# Load helper functions as well, so a shared allowlist helper added by the kit is available.
foreach ($relative in @('lib/Common.psm1', 'lib/Extras.psm1', 'Uninstall-MacOSTheme.ps1')) {
    $file = Join-Path $env:QA_SCRIPTS $relative
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "Parse error in $file" }
    foreach ($f in @($ast.EndBlock.Statements)) {
        if ($f -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
            . ([scriptblock]::Create($f.Extent.Text))
        }
    }
}
'''


def final_uninstall_section() -> str:
    text = read(UNINSTALL).replace("\r\n", "\n")
    start = text.index("if ($Purge -and $extrasRestoreFailures -gt 0)")
    final = text[start:]
    return re.sub(r"(?m)^(\s*)exit\s+(\d+)\s*$", r"\1$script:ExitCode = \2", final)



def run_baseline(tmp_path, case: str) -> dict:
    region, start, _ = restore_section()
    script = LOAD_FUNCTIONS + STATE_MOCKS + r'''
$ErrorActionPreference = 'Stop'
$script:Logs = New-Object System.Collections.ArrayList
$script:Mutations = New-Object System.Collections.ArrayList
function Record-Log([string]$Message) { [void]$script:Logs.Add($Message) }
function Write-WinMacOSLog {
 param([string]$Message, [string]$Level, [string]$LogName)
 Record-Log $Message
}
function Write-XLog { param($Message, $Level) Record-Log ([string]$Message) }
function Write-Warning { param($Message) Record-Log ([string]$Message) }
function Write-Host { param([Parameter(Position=0)]$Object) Record-Log ([string]$Object) }

function Copy-Item {
 [CmdletBinding()]
 param(
  [Parameter(Position=0)][string]$Path,
  [string]$LiteralPath,
  [Parameter(Position=1)][string]$Destination,
  [switch]$Force, [switch]$Recurse, [switch]$Container
 )
 $source = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
 [void]$script:Mutations.Add("copy: $source -> $Destination")
 Microsoft.PowerShell.Management\Copy-Item -LiteralPath $source -Destination $Destination -Force:$Force -Recurse:$Recurse -ErrorAction Stop
}
function Move-Item {
 [CmdletBinding()]
 param(
  [Parameter(Position=0)][string]$Path,
  [string]$LiteralPath,
  [Parameter(Position=1)][string]$Destination,
  [switch]$Force
 )
 $source = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
 [void]$script:Mutations.Add("move: $source -> $Destination")
 Microsoft.PowerShell.Management\Move-Item -LiteralPath $source -Destination $Destination -Force:$Force -ErrorAction Stop
}
function Remove-Item {
 [CmdletBinding()]
 param(
  [Parameter(Position=0)][string[]]$Path,
  [string[]]$LiteralPath,
  [switch]$Force, [switch]$Recurse
 )
 $targets = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
 foreach ($t in $targets) {
   [void]$script:Mutations.Add("delete: $t")
   Microsoft.PowerShell.Management\Remove-Item -LiteralPath $t -Force:$Force -Recurse:$Recurse -ErrorAction SilentlyContinue
 }
}

$kitRoot = $script:Root
$scriptsDir = $env:QA_SCRIPTS
$backupDir = $script:BackupDir
$logName = 'uninstall.log'
$cmdDisableFailures = 0
$hasExtras = $true
$extrasRestoreFailures = 0
$script:ExitCode = 0
$Purge = __PURGE__
$PROFILE = Join-Path $env:QA_TMP 'profile.ps1'

$case = '__CASE__'
$allowedPath = Join-Path $env:APPDATA 'FlowLauncher\Settings\Settings.json'
Ensure-XDir (Split-Path -Parent $allowedPath)
[System.IO.File]::WriteAllText($allowedPath, 'current allowed content')
$allowedBackup = Join-Path $script:BackupDir 'flowLauncher.bak'
[System.IO.File]::WriteAllText($allowedBackup, 'original allowed content')

$outsideDir = Join-Path $env:QA_TMP 'outside'
Ensure-XDir $outsideDir
$target = Join-Path $outsideDir 'private-settings.json'
if ($case -like 'traversal-*') {
 $seelenDir = Join-Path $env:APPDATA 'com.seelen.seelen-ui'
 Ensure-XDir $seelenDir
 $target = $seelenDir + '/../../outside/private-settings.json'
}
[System.IO.File]::WriteAllText((Join-Path $outsideDir 'private-settings.json'), 'protected user content')
$backup = Join-Path $script:BackupDir 'seelen.bak'
$existed = -not ($case -like '*-delete')
if ($existed) { [System.IO.File]::WriteAllText($backup, 'original snapshot content') }

$key = if ($case -like 'unknown-*') { 'unmanagedConfig' } else { 'seelen' }
if ($case -eq 'allowed-copy') {
 $key = 'seelen'
 $target = Join-Path $env:APPDATA 'com.seelen.seelen-ui\settings.json'
 Ensure-XDir (Split-Path -Parent $target)
 [System.IO.File]::WriteAllText($target, 'current allowed content')
} elseif ($case -eq 'allowed-delete') {
 $key = 'seelen'
 $target = Join-Path $env:APPDATA 'com.seelen.seelen-ui\settings.json'
 Ensure-XDir (Split-Path -Parent $target)
 [System.IO.File]::WriteAllText($target, 'current allowed content')
}

if ($case -like 'unmatched-package-*') {
 $key = 'modernFlyoutsPkg0'
 $target = Join-Path $env:LOCALAPPDATA 'Packages\Unrelated.Package_123\LocalState\config.json'
 Ensure-XDir (Split-Path -Parent $target)
 [System.IO.File]::WriteAllText($target, 'protected user content')
} elseif ($case -eq 'outside-backup-copy' -or $case -eq 'backup-prefix-copy' -or $case -eq 'backup-traversal-copy') {
 $key = 'seelen'
 $target = Join-Path $env:APPDATA 'com.seelen.seelen-ui\settings.json'
 Ensure-XDir (Split-Path -Parent $target)
 [System.IO.File]::WriteAllText($target, 'protected user content')
 if ($case -eq 'outside-backup-copy') {
   $backup = Join-Path $outsideDir 'external.bak'
 } elseif ($case -eq 'backup-prefix-copy') {
   $sibling = $script:BackupDir + '-other'
   Ensure-XDir $sibling
   $backup = Join-Path $sibling 'external.bak'
 } else {
   $backup = $script:BackupDir + '/../../outside-backup.bak'
 }
 [System.IO.File]::WriteAllText($backup, 'original snapshot content')
}

$entry = [PSCustomObject]@{
 Existed = $existed
 Target = $target
 Backup = $(if ($existed) { $backup } else { $null })
}
$configs = [ordered]@{}
$configs[$key] = $entry
$configs['flowLauncher'] = [PSCustomObject]@{Existed=$true; Target=$allowedPath; Backup=$allowedBackup}
$state = [PSCustomObject]@{
 schemaVersion = 1
 extras = (New-XState)
 configs = [PSCustomObject]$configs
}
Save-BackupState -State $state
$originalEntry = ConvertTo-Json -InputObject (Read-BackupState).configs.$key -Depth 20 -Compress
$state = Read-BackupState


$restoreError = $null
try {
 . ([scriptblock]::Create([System.IO.File]::ReadAllText((Join-Path $env:QA_TMP 'restore-section.ps1'))))
} catch {
 $restoreError = [string]$_
}
$memoryEntry = $null
if ($null -ne $state -and $state.PSObject.Properties['configs'] -and $null -ne $state.configs -and
    $state.configs.PSObject.Properties[$key]) {
 $memoryEntry = ConvertTo-Json -InputObject $state.configs.$key -Depth 20 -Compress
}
$persisted = Read-BackupState
$savedEntry = $null
if ($null -ne $persisted -and $persisted.PSObject.Properties['configs'] -and $null -ne $persisted.configs -and
    $persisted.configs.PSObject.Properties[$key]) {
 $savedEntry = ConvertTo-Json -InputObject $persisted.configs.$key -Depth 20 -Compress
}

$targetExists = [System.IO.File]::Exists($target)
$targetContent = if ($targetExists) { [System.IO.File]::ReadAllText($target) } else { $null }
$loopMutations = @($script:Mutations.ToArray())
$loopError = $restoreError
$failures = $extrasRestoreFailures

if ($Purge) {
 try {
   . ([scriptblock]::Create([System.IO.File]::ReadAllText((Join-Path $env:QA_TMP 'final-section.ps1'))))
 } catch {
   $restoreError = "$restoreError final: $_"
 }
}

Save-Result ([ordered]@{
 key = $key
 target = $target
 backup = $backup
 originalEntry = $originalEntry
 memoryEntry = $memoryEntry
 savedEntry = $savedEntry
 persistedAfterFinal = [System.IO.File]::Exists($script:StateFile)
 finalEntry = $(
   $finalState = Read-BackupState
   if ($null -ne $finalState -and $finalState.PSObject.Properties['configs'] -and
       $null -ne $finalState.configs -and $finalState.configs.PSObject.Properties[$key]) {
     ConvertTo-Json -InputObject $finalState.configs.$key -Depth 20 -Compress
   } else { $null }
 )
 backupExists = [System.IO.File]::Exists($backup)
 backupContent = $(if ([System.IO.File]::Exists($backup)) { [System.IO.File]::ReadAllText($backup) } else { $null })
 targetExists = $targetExists
 targetContent = $targetContent
 allowedContent = [System.IO.File]::ReadAllText($allowedPath)
 logs = @($script:Logs.ToArray())
 mutations = $loopMutations
 error = $loopError
 finalError = $restoreError
 failures = $failures
 exitCode = $script:ExitCode
})
'''
    purge = not case.startswith("allowed-")
    (tmp_path / "restore-section.ps1").write_text(region, encoding="utf-8")
    (tmp_path / "final-section.ps1").write_text(final_uninstall_section(), encoding="utf-8")
    script = (
        script.replace("__CASE__", case)
        .replace("__PURGE__", "$true" if purge else "$false")
    )
    return run_ps(tmp_path, list(EXTRA_STATE), script)


@pytest.mark.parametrize("case", ["allowed-copy", "allowed-delete"])
def test_baseline_uninstall_restores_allowed_targets(tmp_path, case):
    result = run_baseline(tmp_path, case)
    assert not result["error"], result
    if case == "allowed-copy":
        assert result["targetExists"] and result["targetContent"] == "original snapshot content", result
    else:
        assert not result["targetExists"], result
    assert result["allowedContent"] == "original allowed content", result


@pytest.mark.parametrize(
    "case",
    [
        "known-key-copy",
        "known-key-delete",
        "unknown-key-copy",
        "unknown-key-delete",
        "traversal-copy",
        "traversal-delete",
        "unmatched-package-copy",
        "unmatched-package-delete",
        "outside-backup-copy",
        "backup-prefix-copy",
        "backup-traversal-copy",
    ],
)
def test_baseline_uninstall_restore_enforces_allowlist(tmp_path, case):
    result = run_baseline(tmp_path, case)
    _, start, code = restore_section()
    text = read(UNINSTALL)
    problems = []

    untouched = result["targetExists"] and result["targetContent"] == "protected user content"
    target_mutations = [
        mutation for mutation in result["mutations"]
        if result["target"] in mutation or "/outside/private-settings.json" in mutation
    ]
    if not untouched or target_mutations:
        deleting = case.endswith("-delete")
        pattern = r"Remove-ThemeObject|Remove-Item|::Delete\s*\(" if deleting else r"Copy-Item|Move-Item|::Copy\s*\("
        matches = list(re.finditer(pattern, code))
        where = location(text, start + matches[0].start()) if matches else location(text, start)
        problems.append(
            f"{where}: off-allowlist target {result['target']} was modified; "
            f"mutations={target_mutations!r}, content={result['targetContent']!r}"
        )

    target = result["target"]
    relevant_logs = [
        log for log in result["logs"]
        if target in log
        or re.search(r"(?<![\w])" + re.escape(result["key"]) + r"(?![\w])", log, re.I)
    ]
    rejection_logs = [
        log for log in relevant_logs
        if re.search(r"(?i)reject|refus|den(?:y|ied)|not\s+(?:an?\s+)?allow|disallow|unallow|unmanaged|"
                     r"skip|invalid|unauthori[sz]ed|unsupported|unsafe|unexpected|blocked|outside|"
                     r"allow\s*-?\s*list|not\s+(?:in|on)", log)
    ]
    if not rejection_logs:
        problems.append(f"{location(text, start)}: no log recorded rejection of off-allowlist target; logs={result['logs']!r}")

    original = json.loads(result["originalEntry"])
    for label, value in (("in-memory", result["memoryEntry"]), ("persisted", result["savedEntry"]),
                              ("final persisted", result["finalEntry"])):
        if value is None:
            problems.append(f"{location(text, start)}: rejected {label} snapshot entry was deleted")
        elif json.loads(value) != original:
            problems.append(
                f"{location(text, start)}: rejected {label} snapshot entry was changed or marked restored: "
                f"before={original!r}, after={json.loads(value)!r}"
            )

    if case.endswith("-copy"):
        if not result["backupExists"] or result["backupContent"] != "original snapshot content":
            problems.append(f"{location(text, start)}: rejected backup file {result['backup']} was deleted or changed")
    if not result["persistedAfterFinal"]:
        problems.append(f"{location(text, start)}: final uninstall deleted the backup state containing the rejected snapshot")

    if result["failures"] < 1 or result["exitCode"] != 1:
        problems.append(
            f"{location(text, start)}: rejected restore was not reported as a failure: "
            f"failures={result['failures']}, exit={result['exitCode']}"
        )
    if result["finalError"]:
        problems.append(f"{location(text, start)}: final uninstall failed unexpectedly: {result['finalError']}")
    if result["error"]:
        problems.append(f"{location(text, start)}: rejected restore aborted unexpectedly: {result['error']}")
    if result["allowedContent"] != "original allowed content":
        problems.append(f"{location(text, start)}: rejection prevented restoration of a separate allowed target")

    assert not problems, "\n".join(problems)
