"""Round 16: non-elevated follow-up, shared FirstLogon/uninstall mutex, console-only exit."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_round15_security as r15

ROOT = r15.ROOT
SCRIPTS = r15.SCRIPTS
PWSH = r15.PWSH
FIRST = SCRIPTS / "FirstLogon-Setup.ps1"
MUTEX_FUNCS = [
    "New-WinMacOSSecureMutex", "Get-WinMacOSFirstLogonMutexState", "Enter-WinMacOSFirstLogonMutex",
    "Exit-WinMacOSFirstLogonMutex", "Write-WinMacOSUninstalledNotice",
    "Test-WinMacOSFirstLogonContinue", "Initialize-WinMacOSFirstLogonDirectories",
]

EXTRA = r"""
$extraTokens = $null; $extraErrors = $null
$extraAst = [System.Management.Automation.Language.Parser]::ParseFile($env:T_COMMON, [ref]$extraTokens, [ref]$extraErrors)
foreach ($fn in $extraAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  if ($fn.Name -in @(__NAMES__)) { . ([scriptblock]::Create($fn.Extent.Text)) }
}
$firstTokens = $null; $firstErrors = $null
$firstAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $env:T_SCRIPTS 'FirstLogon-Setup.ps1'), [ref]$firstTokens, [ref]$firstErrors)
foreach ($fn in $firstAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-WinMacOSFirstLogonCanContinue' }, $false)) {
  . ([scriptblock]::Create($fn.Extent.Text))
}
$doneMarker = Join-Path $stateDir 'first-logon.done'
$failedMarker = Join-Path $stateDir 'first-logon.failed'
$inProgressMarker = Join-Path $stateDir 'first-logon.in-progress'
$maxResumeAttempts = 3
$Force = $false
$env:USERNAME = 'User'
function Get-LockDepth {
  $s = [AppDomain]::CurrentDomain.GetData('Win11MacOS.FirstLogonMutex')
  if ($null -eq $s) { return 0 }
  return [int]$s.Depth
}
function Write-WinMacOSAtomicText {
  [CmdletBinding()] param($Path, $Content)
  [IO.File]::WriteAllText($Path, $Content)
}
function Register-WinMacOSFirstLogonResumeTask {
  [CmdletBinding()] param($KitRoot, $TargetUser, $LogName)
  [void]$global:events.Add("register:$(Get-LockDepth)")
  $global:task = $true
}
""".replace("__NAMES__", ", ".join("'%s'" % n for n in MUTEX_FUNCS))


def base(tmp_path: Path) -> str:
    return r15.setup(tmp_path) + EXTRA


def execute(tmp_path: Path, body: str, extra_env=None, timeout=60):
    assert PWSH
    p = tmp_path / "run16.ps1"
    p.write_text("$ErrorActionPreference = 'Continue'\nSet-StrictMode -Version Latest\n" + body, encoding="utf-8")
    env = dict(os.environ, T_ROOT=str(tmp_path), T_CASE="normal", T_COMMON=str(r15.COMMON),
               T_SCRIPTS=str(SCRIPTS), LOCALAPPDATA=str(tmp_path / "local"))
    if extra_env:
        env.update(extra_env)
    res = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(p)],
                         env=env, capture_output=True, text=True, timeout=timeout)
    return res


def result(res) -> dict:
    lines = [line for line in res.stdout.splitlines() if line.startswith("RESULT:")]
    assert lines, res.stdout + "\n" + res.stderr
    return json.loads(lines[-1][len("RESULT:"):])


REPORT = r"""
Write-Output ('RESULT:' + ([PSCustomObject]@{ events=@($global:events); depth=(Get-LockDepth); task=[bool]$global:task } | ConvertTo-Json -Compress))
"""


def holder(tmp_path: Path):
    assert PWSH
    ready = tmp_path / "ready"
    release = tmp_path / "release"
    p = tmp_path / "holder.ps1"
    p.write_text(r"""
$m = New-Object System.Threading.Mutex($false, 'Global\Win11MacOS-FirstLogon-Uninstall')
[void]$m.WaitOne()
[IO.File]::WriteAllText($env:H_READY, 'ready')
$deadline = (Get-Date).AddSeconds(50)
while (-not [IO.File]::Exists($env:H_RELEASE) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
$m.ReleaseMutex()
$m.Dispose()
""", encoding="utf-8")
    proc = subprocess.Popen([PWSH, "-NoProfile", "-NonInteractive", "-File", str(p)],
                            env=dict(os.environ, H_READY=str(ready), H_RELEASE=str(release)),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.time() + 20
    while not ready.exists():
        if proc.poll() is not None or time.time() > deadline:
            proc.kill()
            raise AssertionError("mutex holder did not start")
        time.sleep(0.05)

    def stop():
        release.write_text("release")
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    return stop


@pytest.mark.parametrize("elevated", [False, True])
def test_agent_uninstall_followup_skips_helper_only_when_not_elevated(tmp_path, elevated):
    body = base(tmp_path)
    src = (SCRIPTS / "Uninstall-AgentControl.ps1").read_text(encoding="utf-8")
    head = r15.uninstall_block("Uninstall-AgentControl.ps1")
    tail = src[src.index("if ($env:LOCALAPPDATA -and (Test-AgentUninstallElevated)) {"):]
    local = tmp_path / "local" / "WinMacOS-Agent"
    for child in ("audit", "hotcorners"):
        (local / child).mkdir(parents=True)
        (local / child / "data.txt").write_text("data")
    marker = tmp_path / "kit" / "state" / "first-logon.uninstalled"
    marker.write_text("original uninstall marker")

    # Replace only the elevation result; run the actual start and cleanup sections.
    begin = head.index("function Test-AgentUninstallElevated {")
    end = head.index("if (Test-AgentUninstallElevated) {")
    head = head[:begin] + "function Test-AgentUninstallElevated { return $" + ("true" if elevated else "false") + " }\n" + head[end:]
    body += "$PurgeLogs = $false\n$browserProfileLeft = $false\n"
    body += r"""
$global:actualStop = (Get-Command Stop-WinMacOSFirstLogonResumeForUninstall).ScriptBlock
function Stop-WinMacOSFirstLogonResumeForUninstall {
  [CmdletBinding()] param($KitRoot, $LogName)
  [void]$global:events.Add('helper')
  if (-not (Test-AgentUninstallElevated)) { throw 'access denied' }
  & $global:actualStop -KitRoot $KitRoot -LogName $LogName
}
"""
    body += head + "\n" + tail + "\n" + REPORT
    res = execute(tmp_path, body)
    assert res.returncode == 0, res.stdout + res.stderr
    data = result(res)
    if elevated:
        assert "helper" in data["events"]
        assert (local / "audit").exists()
    else:
        assert data["events"] == []
        assert marker.read_text() == "original uninstall marker"
        assert not local.exists()
        assert data["task"] is True
    assert data["depth"] == 0


@pytest.mark.parametrize("purge", [False, True])
@pytest.mark.parametrize("unregister_fails", [False, True])
def test_uninstalled_early_exit_is_console_only(tmp_path, purge, unregister_fails):
    body = base(tmp_path)
    kit = tmp_path / "kit"
    (kit / "state" / "first-logon.uninstalled").write_text("status=uninstalled\n")
    body += r"""
$realTokens = $null; $realErrors = $null
$realAst = [System.Management.Automation.Language.Parser]::ParseFile($env:T_COMMON, [ref]$realTokens, [ref]$realErrors)
foreach ($fn in $realAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
 if ($fn.Name -in @('Write-WinMacOSLog','Initialize-WinMacOSDirectories')) { . ([scriptblock]::Create($fn.Extent.Text)) }
}
$KitRoot = $kitRoot
$script:BackupDir = Join-Path $kitRoot 'backup'
$script:LogDir = Join-Path $kitRoot 'logs'
$script:StateDir = Join-Path $kitRoot 'state'
function Protect-WinMacOSBackupDirectory {}
"""
    if unregister_fails:
        body += "function Unregister-ScheduledTask { [CmdletBinding()] param($TaskName, $Confirm) throw 'cannot unregister' }\n"
    if purge:
        shutil.rmtree(kit / "state")
        (kit / "state").mkdir()
        (kit / "state" / "first-logon.uninstalled").write_text("status=uninstalled\n")

    src = FIRST.read_text(encoding="utf-8")
    block = r15.between(src, "# Do not reapply the kit after an uninstall.", "\ntry {\n")
    before = sorted(str(p.relative_to(kit)) for p in kit.rglob("*"))
    res = execute(tmp_path, body + "$Force=$false\n" + block + "\n[IO.File]::WriteAllText((Join-Path $env:T_ROOT 'continued'), 'yes')\n")
    assert res.returncode == 0, res.stdout + res.stderr
    assert "The kit was uninstalled" in res.stdout
    assert not (tmp_path / "continued").exists()
    after = sorted(str(p.relative_to(kit)) for p in kit.rglob("*"))
    assert after == before
    if unregister_fails:
        assert "Could not remove FirstLogon resume task" in res.stdout


@pytest.mark.parametrize("case", ["normal", "uninstalled-before", "uninstalled-before-register", "registration-error"])
def test_resume_registration_rechecks_uninstall_marker(tmp_path, case):
    body = base(tmp_path)
    marker = tmp_path / "kit" / "state" / "first-logon.uninstalled"
    src = FIRST.read_text(encoding="utf-8")
    block = r15.between(src, "    Assert-WinMacOSFirstLogonCanContinue -Step 'recording first-logon state' -KeepLock\n",
                        "    Write-WinMacOSLog -Message (\"=== Win11 macOS-Edition FirstLogon-Setup starting")
    if case == "uninstalled-before":
        marker.write_text("status=uninstalled\n")
        body += "$global:task=$false\n"
    elif case == "uninstalled-before-register":
        body += r"""
$global:task = $false
function Write-WinMacOSAtomicText {
 [CmdletBinding()] param($Path, $Content)
 [void]$global:events.Add("write:$(Get-LockDepth)")
 [IO.File]::WriteAllText((Join-Path $stateDir 'first-logon.uninstalled'), 'status=uninstalled')
}
"""
    elif case == "registration-error":
        body += r"""
function Register-WinMacOSFirstLogonResumeTask {
 [CmdletBinding()] param($KitRoot, $TargetUser, $LogName)
 [void]$global:events.Add("register:$(Get-LockDepth)")
 throw 'registration failed'
}
"""
    res = execute(tmp_path, body + block + "\n" + REPORT)
    assert res.returncode == 0, res.stdout + res.stderr
    if case.startswith("uninstalled-before"):
        assert "RESULT:" not in res.stdout
        assert "FirstLogon-Setup stopped before:" in res.stdout
        assert marker.exists()
        assert not (tmp_path / "kit" / "state" / "first-logon.in-progress").exists()
    else:
        data = result(res)
        assert "register:1" in data["events"], data
        assert data["depth"] == 0


def guard_lines():
    return [line.strip() for line in FIRST.read_text(encoding="utf-8").splitlines()
            if line.strip().startswith("Assert-WinMacOSFirstLogonCanContinue ")]


def test_every_major_step_has_an_uninstall_check():
    src = FIRST.read_text(encoding="utf-8")
    lines = src.splitlines()
    targets = [
        "# 1. OEM-key", "# 2. Wait for winget", "# Upgrade outdated inbox App Installer",
        "# Agent-ready runtimes first", "# Core macOS UX + final additions",
        "# 3. Install open-source AltAppSwitcher", "# 4. Enable Everything",
        "# 5. User-scope light debloat", "# 6. Apply macOS theme",
        "# 7. Agent OS Control + OpenSSH", "# 8. Desktop & Start Menu shortcuts",
        "# Record actual cursor verification results",
        "if ((Test-Path variable:criticalFailures) -and $criticalFailures.Count -gt 0) {",
        "Register-WinMacOSFirstLogonResumeTask -KitRoot",
    ]
    for target in targets:
        matches = [i for i, line in enumerate(lines) if line.strip().startswith(target)]
        assert len(matches) == 1, target
        i = matches[0]
        previous = [line.strip() for line in lines[max(0, i - 2):i]]
        assert any(line.startswith("Assert-WinMacOSFirstLogonCanContinue") for line in previous), target
    assert "'Global\\Win11MacOS-FirstLogon-Uninstall'" in r15.COMMON.read_text(encoding="utf-8")
    for name in ("Uninstall-AgentControl.ps1", "Uninstall-MacOSTheme.ps1"):
        assert "Stop-WinMacOSFirstLogonResumeForUninstall" in (SCRIPTS / name).read_text(encoding="utf-8")
    helper = r15.between(r15.COMMON.read_text(encoding="utf-8"),
                         "function Stop-WinMacOSFirstLogonResumeForUninstall {",
                         "function Test-WinMacOSFirstLogonUninstalled {")
    assert "Enter-WinMacOSFirstLogonMutex" in helper


@pytest.mark.parametrize("uninstall", [False, True])
def test_later_step_checks_stop_after_uninstall(tmp_path, uninstall):
    body = base(tmp_path)
    guards = guard_lines()
    assert len(guards) >= 20
    body += "$count = 0\n"
    if uninstall:
        body += r"""
Assert-WinMacOSFirstLogonCanContinue -Step 'before uninstall'
[void](Stop-WinMacOSFirstLogonResumeForUninstall -KitRoot $kitRoot)
Remove-Item -LiteralPath (Join-Path $kitRoot 'state') -Recurse -Force
[void][IO.Directory]::CreateDirectory((Join-Path $kitRoot 'state'))
[IO.File]::WriteAllText((Join-Path $stateDir 'first-logon.uninstalled'), 'status=uninstalled')
Assert-WinMacOSFirstLogonCanContinue -Step 'applying the theme'
[IO.File]::WriteAllText((Join-Path $env:T_ROOT 'continued'), 'yes')
"""
    else:
        for line in guards:
            body += line + "\n$count++\n"
        body += "Exit-WinMacOSFirstLogonMutex -All\n" + REPORT
    res = execute(tmp_path, body)
    assert res.returncode == 0, res.stdout + res.stderr
    if uninstall:
        assert "stopped before: applying the theme" in res.stdout
        assert not (tmp_path / "continued").exists()
        assert sorted(p.name for p in (tmp_path / "kit").iterdir()) == ["state"]
    else:
        assert result(res)["depth"] == 0


def test_mutex_is_cross_process_reentrant_and_times_out(tmp_path):
    body = base(tmp_path)
    stop = holder(tmp_path)
    try:
        res = execute(tmp_path, body + r"""
$failed = $false
try { Enter-WinMacOSFirstLogonMutex -TimeoutSeconds 1 -ErrorAction Stop } catch { $failed = $true }
Write-Output ('RESULT:' + (@{failed=$failed; depth=(Get-LockDepth)} | ConvertTo-Json -Compress))
""")
    finally:
        stop()
    assert res.returncode == 0, res.stdout + res.stderr
    assert result(res) == {"failed": True, "depth": 0}

    res = execute(tmp_path, body + r"""
Enter-WinMacOSFirstLogonMutex
Enter-WinMacOSFirstLogonMutex
$two = Get-LockDepth
[void](Stop-WinMacOSFirstLogonResumeForUninstall -KitRoot $kitRoot)
$afterNested = Get-LockDepth
Exit-WinMacOSFirstLogonMutex -All
Write-Output ('RESULT:' + (@{two=$two; afterNested=$afterNested; depth=(Get-LockDepth)} | ConvertTo-Json -Compress))
""")
    assert res.returncode == 0, res.stdout + res.stderr
    assert result(res) == {"two": 2, "afterNested": 2, "depth": 0}


@pytest.mark.parametrize("action", ["Uninstall-AgentControl.ps1", "Uninstall-MacOSTheme.ps1", "firstlogon", "force", "purge"])
def test_mutex_failure_stops_without_changes(tmp_path, action):
    body = base(tmp_path)
    kit = tmp_path / "kit"
    if action in ("firstlogon", "force"):
        (kit / "state" / "first-logon.uninstalled").write_text("status=uninstalled\n")
    (kit / "state" / "keep.txt").write_text("keep")
    body += r"""
function Enter-WinMacOSFirstLogonMutex {
 [CmdletBinding()] param([int]$TimeoutSeconds=30)
 throw 'Timed out waiting for the FirstLogon/uninstall mutex.'
}
"""
    src = FIRST.read_text(encoding="utf-8")
    if action.startswith("Uninstall-"):
        block = r15.uninstall_block(action)
        block = re.sub(r"function Test-AgentUninstallElevated \{.*?\n\}\n",
                       "function Test-AgentUninstallElevated { return $true }\n", block, flags=re.S)
    elif action == "purge":
        theme = (SCRIPTS / "Uninstall-MacOSTheme.ps1").read_text(encoding="utf-8")
        block = r15.between(theme, "# Keep the gap between purge",
                            "if ($script:deferUserDeletes -and -not $script:limitedUserCleanupOk) {")
        block = "$Purge=$true\n$extrasRestoreFailures=0\n$backupDir=Join-Path $kitRoot 'backup'\n" + block
    else:
        block = r15.between(src, "# Do not reapply the kit after an uninstall.", "\ntry {\n")
        if action == "force":
            block = "$Force=$true\n" + block
    before = {str(p.relative_to(kit)): p.read_bytes() for p in kit.rglob("*") if p.is_file()}
    res = execute(tmp_path, body + block + "\n[IO.File]::WriteAllText((Join-Path $env:T_ROOT 'continued'), 'yes')\nexit 3\n")
    after = {str(p.relative_to(kit)): p.read_bytes() for p in kit.rglob("*") if p.is_file()}
    assert after == before, res.stdout + res.stderr
    if action == "purge":
        assert res.returncode == 3, res.stdout + res.stderr
    else:
        assert res.returncode != 3, res.stdout + res.stderr
        assert res.returncode != 0, res.stdout + res.stderr
        assert not (tmp_path / "continued").exists()


@pytest.mark.parametrize("uninstalled", [False, True])
def test_completion_and_error_paths_respect_uninstall(tmp_path, uninstalled):
    for path in ("completion", "error"):
        root = tmp_path / path
        root.mkdir()
        body = base(root)
        kit = root / "kit"
        src = FIRST.read_text(encoding="utf-8")
        final = src[src.index("    Assert-WinMacOSFirstLogonCanContinue -Step 'recording completion'"):]
        if uninstalled:
            shutil.rmtree(kit / "state")
            (kit / "state").mkdir()
            (kit / "state" / "first-logon.uninstalled").write_text("status=uninstalled\n")
        if path == "error":
            final = "    throw 'simulated setup failure'\n" + final[final.index("} catch {\n"):]
        script = "try {\n" + final + "\n"
        res = execute(root, body + "$criticalFailures = @()\nfunction Stop-Transcript {}\n" + script)
        names = sorted(p.name for p in (kit / "state").iterdir())
        if uninstalled:
            assert names == ["first-logon.uninstalled"], (path, res.stdout, res.stderr)
            assert not (kit / "logs").exists()
        elif path == "completion":
            assert res.returncode == 0, res.stdout + res.stderr
            assert "first-logon.done" in names
        else:
            assert res.returncode != 0
            assert "first-logon.failed" in names


def test_readme_documents_admin_force_reapply():
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    section = readme[readme.index("## 6. Revert to stock Windows"):]
    section = section[:section.index("Both are idempotent.")]
    assert "To reapply the kit on the same machine after an uninstall, an administrator" in section
    assert "FirstLogon-Setup.ps1 -Force" in section
    assert "elevated PowerShell" in section
