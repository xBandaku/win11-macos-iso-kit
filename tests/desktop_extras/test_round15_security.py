"""Security follow-ups: cancel FirstLogon resume on uninstall, safe guest copies,
and disabled additional OpenSSH firewall rules."""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
COMMON = SCRIPTS / "lib" / "Common.psm1"
RUN_VM = ROOT / "tests" / "ci" / "run-vm-install.sh"
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)

FUNCS = [
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem", "Test-WinMacOSSafeDeleteHandleMode",
    "Assert-WinMacOSNotLink", "Assert-WinMacOSNoReparsePoint", "Get-WinMacOSReparseTag",
    "Write-WinMacOSHandleRelativeText", "Unregister-WinMacOSFirstLogonResumeTask",
    "Write-WinMacOSUninstalledMarker", "Stop-WinMacOSFirstLogonResumeForUninstall", "Test-WinMacOSFirstLogonUninstalled",
    "New-WinMacOSSecureMutex", "Get-WinMacOSFirstLogonMutexState", "Enter-WinMacOSFirstLogonMutex", "Exit-WinMacOSFirstLogonMutex",
    "Write-WinMacOSUninstalledNotice", "Test-WinMacOSFirstLogonContinue", "Initialize-WinMacOSFirstLogonDirectories",
]


COMMON_LOADER = r"""
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($env:T_COMMON, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Common.psm1 parse error' }
$wanted = @(%s)
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  if ($fn.Name -in $wanted) { . ([scriptblock]::Create($fn.Extent.Text)) }
}
""" % ", ".join("'%s'" % n for n in FUNCS)


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a)
    return src[a:b]


def uninstall_block(name: str) -> str:
    src = (SCRIPTS / name).read_text(encoding="utf-8")
    if name == "Uninstall-AgentControl.ps1":
        return between(src, "# Cancel a pending FirstLogon resume", "foreach ($tn in @('Win11MacOS Agent HUD'")
    return between(src, "# Cancel a pending FirstLogon resume", "# Run every delete in the user's profile in a non-elevated step")


def firstlogon_block() -> str:
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    block = between(src, "# Do not reapply the kit after an uninstall.", "\nif (-not (Initialize-WinMacOSFirstLogonDirectories")
    assert src.index("Import-Module (Join-Path $scriptsDir") < src.index(block)
    return block


def setup(tmp_path: Path) -> str:
    kit = tmp_path / "kit"
    (kit / "state").mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("keep")
    (outside / "first-logon.in-progress").write_text("outside pending")
    defs = COMMON_LOADER
    return defs + r"""
$kitRoot = Join-Path $env:T_ROOT 'kit'
$stateDir = Join-Path $kitRoot 'state'
$logName = 'uninstall.log'
$script:agentRestoreFailures = 0
$global:events = New-Object System.Collections.ArrayList
$global:task = $true
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level='INFO', $LogName='') }
function Get-ScheduledTask {
  [CmdletBinding()] param($TaskName)
  if ($TaskName -eq 'Win11MacOS FirstLogon Resume' -and $global:task) { [PSCustomObject]@{TaskName=$TaskName} }
}
function Stop-ScheduledTask {
  [CmdletBinding()] param($TaskName)
  [void]$global:events.Add("stop:$TaskName")
  if ($env:T_CASE -eq 'stop-fails') { throw 'stop failed' }
}
function Unregister-ScheduledTask {
  [CmdletBinding()] param($TaskName, $Confirm)
  [void]$global:events.Add("unregister:$TaskName")
  if ($env:T_CASE -eq 'unregister-fails') { throw 'unregister failed' }
  $global:task = $false
}
"""


def run(tmp_path: Path, body: str, case: str = "normal", name: str = "run.ps1") -> dict:
    assert PWSH
    p = tmp_path / name
    p.write_text("$ErrorActionPreference = 'Stop'\nSet-StrictMode -Version Latest\n" + body, encoding="utf-8")
    env = dict(os.environ, T_ROOT=str(tmp_path), T_CASE=case, T_COMMON=str(COMMON))
    res = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(p)],
                         env=env, capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stderr + "\n" + res.stdout
    return json.loads(res.stdout.strip().splitlines()[-1])


@pytest.mark.parametrize("name", ["Uninstall-AgentControl.ps1", "Uninstall-MacOSTheme.ps1"])
@pytest.mark.parametrize("case", ["normal", "no-task", "file-link", "dir-link", "stop-fails", "unregister-fails"])
def test_uninstall_cancels_pending_firstlogon_resume(tmp_path, name, case):
    body = setup(tmp_path)
    kit = tmp_path / "kit"
    state = kit / "state"
    outside = tmp_path / "outside"
    pending = state / "first-logon.in-progress"
    if case == "file-link":
        pending.symlink_to(outside / "keep.txt")
    elif case == "dir-link":
        state.rmdir()
        state.symlink_to(outside, target_is_directory=True)
    else:
        pending.write_text('{"attempts":1}')

    src = (SCRIPTS / name).read_text(encoding="utf-8")
    if name == "Uninstall-MacOSTheme.ps1":
        assert src.index("Write-WinMacOSLog -Message 'Non-elevated user cleanup finished.") < src.index("# Cancel a pending FirstLogon resume")
        assert src.index("# Cancel a pending FirstLogon resume") < src.index("# 1. Remove Agent Control unless")
    else:
        assert src.index("# Cancel a pending FirstLogon resume") < src.index("Get-CimInstance Win32_Process")

    failure = "$script:agentRestoreFailures" if name == "Uninstall-AgentControl.ps1" else "$script:firstLogonUninstallFailures"
    body += ("$global:task = $false\n" if case == "no-task" else "")
    body += r"""
$originalDelete = (Get-Command Remove-WinMacOSSafeItem).ScriptBlock
function Remove-WinMacOSSafeItem {
 [CmdletBinding()]
 param([string]$Path, [string[]]$Root, [switch]$FileOnly, [string]$LogName='uninstall.log')
 [void]$global:events.Add("delete:$([IO.Path]::GetFileName($Path)):$([bool]$FileOnly)")
 & $originalDelete -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName
}
"""
    block = uninstall_block(name)
    body += block + "\n$firstFailures = " + failure + "\n$firstEvents = @($global:events)\n"
    body += block + "\n"
    body += "[PSCustomObject]@{ firstFailures=$firstFailures; failures=" + failure + r"""; task=[bool]$global:task; firstEvents=$firstEvents } | ConvertTo-Json -Compress
"""
    data = run(tmp_path, body, case)
    assert (outside / "keep.txt").read_text() == "keep"
    assert (outside / "first-logon.in-progress").read_text() == "outside pending"

    expected = []
    if case != "no-task":
        expected += ["stop:Win11MacOS FirstLogon Resume", "unregister:Win11MacOS FirstLogon Resume"]
    expected += ["delete:first-logon.in-progress:True"]
    assert data["firstEvents"] == expected

    if case in ("normal", "no-task", "file-link"):
        assert data["firstFailures"] == 0, data
        assert data["failures"] == 0, data
        assert data["task"] is False
    else:
        assert data["firstFailures"] > 0, data

    if case == "dir-link":
        assert not (outside / "first-logon.uninstalled").exists()
    else:
        assert not pending.exists() and not pending.is_symlink()
        assert (state / "first-logon.uninstalled").is_file()
    if case == "unregister-fails":
        assert data["task"] is True


@pytest.mark.parametrize("case", ["absent", "uninstalled", "dangling-link", "force"])
def test_firstlogon_refuses_to_reapply_uninstalled_kit(tmp_path, case):
    body = setup(tmp_path)
    marker = tmp_path / "kit" / "state" / "first-logon.uninstalled"
    if case == "dangling-link":
        marker.symlink_to(tmp_path / "outside" / "missing")
    elif case in ("uninstalled", "force"):
        marker.write_text("status=uninstalled\n")
    force = "$true" if case == "force" else "$false"
    body += r"""
function Save-TestResult {
 [PSCustomObject]@{ task=[bool]$global:task; events=@($global:events) } | ConvertTo-Json -Compress
}
"""
    body += "$Force = " + force + "\n"
    body += firstlogon_block().replace("exit 0", "Save-TestResult\n        exit 0")
    body += r"""
[void]$global:events.Add('continued')
[IO.File]::WriteAllText((Join-Path $env:T_ROOT 'continued'), 'yes')
Save-TestResult
"""
    data = run(tmp_path, body)
    if case == "absent":
        assert data["events"] == ["continued"]
    elif case == "force":
        assert data["events"] == ["continued"]
        assert not marker.exists()
    else:
        assert data["events"] == ["unregister:Win11MacOS FirstLogon Resume"]
        assert data["task"] is False
        assert not (tmp_path / "continued").exists()
        assert marker.exists() or marker.is_symlink()


def test_purge_restores_uninstall_marker(tmp_path):
    body = setup(tmp_path)
    theme = (SCRIPTS / "Uninstall-MacOSTheme.ps1").read_text(encoding="utf-8")
    start = theme.index("# Keep the gap between purge")
    end = theme.index("if ($script:deferUserDeletes -and -not $script:limitedUserCleanupOk) {", start)
    body += r"""
$Purge = $true
$extrasRestoreFailures = 0
$backupDir = Join-Path $kitRoot 'backup'
function Get-WinMacOSKitDeleteRoots { return @(Join-Path $env:T_ROOT 'kit') }
"""
    body += theme[start:end]
    body += r"""
[PSCustomObject]@{
 failures=$extrasRestoreFailures
 marker=(Test-Path -LiteralPath (Join-Path $stateDir 'first-logon.uninstalled'))
} | ConvertTo-Json -Compress
"""
    assert run(tmp_path, body) == {"failures": 0, "marker": True}


def test_firstlogon_completion_does_not_stop_its_own_task(tmp_path):
    body = setup(tmp_path)
    body += r"""
Unregister-WinMacOSFirstLogonResumeTask
[PSCustomObject]@{ task=[bool]$global:task; events=@($global:events) } | ConvertTo-Json -Compress
"""
    assert run(tmp_path, body) == {
        "task": False,
        "events": ["unregister:Win11MacOS FirstLogon Resume"],
    }


@pytest.mark.parametrize("enabled,profile,expected", [
    ("False", "Private", True),
    ("False", "Any", True),
    ("True", "Private", False),
    ("True", "Any", False),
    ("True", "Public", False),
    ("", "Private", False),
])
def test_hardened_check_requires_all_additional_openssh_rules_disabled(tmp_path, enabled, profile, expected):
    from test_round14 import HARDENED, run as run14
    body = HARDENED + r"""
$extra = $global:rules | Where-Object { $_.Name -eq 'by-program' }
$extra.Enabled = ENV_ENABLED
$extra.Profile = ENV_PROFILE
[PSCustomObject]@{ hardened=[bool](Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) } | ConvertTo-Json -Compress
"""
    body = body.replace("ENV_ENABLED", "'" + enabled + "'").replace("ENV_PROFILE", "'" + profile + "'")
    assert run14(tmp_path, body)["hardened"] is expected


def sh_func(src: str, name: str) -> str:
    m = re.search(r"(?ms)^" + re.escape(name) + r"\(\) \{.*?\n^\}\n", src)
    if not m:
        m = re.search(r"(?ms)^      " + re.escape(name) + r"\(\) \{.*?\n^      \}\n", src)
    assert m, name
    return m.group(0)


def test_all_guest_copies_use_no_dereference():
    src = RUN_VM.read_text(encoding="utf-8")
    allowed_host_copies = {
        'cp -- "${OVMF_SB_VARS}" "${WORK}/OVMF_VARS.fd"',
        'cp -f -- "${png}" "${OUT_DIR}/screenshots/reboot-into-media.png" || true',
        'cp -f -- "${png}" "${OUT_DIR}/screenshots/no-bootable-device.png" || true',
        'cp -f -- "${SHOT_FILE}" "${OUT_DIR}/screenshots/guest-crash.png" || true',
    }
    copies = []
    for line in src.splitlines():
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        if re.search(r"(?:^|[\s;&|(])(?:/bin/|/usr/bin/)?cp\s", stripped):
            copies.append(stripped)
    guest = [c for c in copies if c not in allowed_host_copies]
    assert len(guest) == 1, copies
    assert guest[0].startswith("sudo cp -P --remove-destination -- ")
    assert not re.search(r"\s-(?:[A-Za-z]*[LH][A-Za-z]*)(?:\s|$)|--dereference", guest[0])

    live = sh_func(src, "evidence_on_disk")
    assert 'copy_guest_file "${MNT_DIR}/${rel}" "${OUT_DIR}/logs/live-' in live
    assert "copy_guest_file" in sh_func(src, "copy_if")
    assert "copy_guest_file" in sh_func(src, "copy_tree")


@pytest.mark.skipif(os.name != "posix", reason="requires POSIX symbolic links")
@pytest.mark.parametrize("route", ["live", "copy_if", "copy_tree"])
@pytest.mark.parametrize("kind", ["regular", "file-link", "parent-link", "race"])
def test_guest_file_copy_does_not_follow_symlinks(tmp_path, route, kind):
    src = RUN_VM.read_text(encoding="utf-8")
    mnt = tmp_path / "mnt"
    logs = mnt / "Win11MacOS" / "logs"
    logs.mkdir(parents=True)
    out = tmp_path / "out"
    (out / "logs").mkdir(parents=True)
    host = tmp_path / "host"
    host.mkdir()
    secret = host / "first-logon.log"
    secret.write_text("host private data")
    secret.chmod(0o600)
    guest = logs / "first-logon.log"
    if kind == "file-link":
        guest.symlink_to(secret)
    elif kind == "parent-link":
        logs.rmdir()
        logs.symlink_to(host, target_is_directory=True)
    else:
        guest.write_text("guest data")

    funcs = sh_func(src, "copy_guest_file")
    if route == "live":
        block = between(src, '        if [[ "${DESKTOP_SEEN:-0}" -eq 1 ]]; then', "        # SetupComplete runs before OOBE")
        action = "live_copy() {\n" + block + "\n}\nlive_copy\n"
        dest = out / "logs" / "live-first-logon.log"
    elif route == "copy_if":
        funcs += sh_func(src, "copy_if")
        action = 'copy_if "${MNT_DIR}/Win11MacOS/logs/first-logon.log" "first-logon.log" || true\n'
        dest = out / "logs" / "first-logon.log"
    else:
        funcs += sh_func(src, "copy_tree")
        action = 'copy_tree "${MNT_DIR}/Win11MacOS/logs" "kit-logs-" || true\n'
        dest = out / "logs" / "kit-logs-first-logon.log"

    script = tmp_path / "copy.sh"
    script.write_text(r"""#!/usr/bin/env bash
set -euo pipefail
DESKTOP_SEEN=1
sudo() {
  if [[ "$T_KIND" == race && "$1" == cp ]]; then
    rm -f -- "${MNT_DIR}/Win11MacOS/logs/first-logon.log"
    ln -s "$T_SECRET" "${MNT_DIR}/Win11MacOS/logs/first-logon.log"
  fi
  "$@"
}
""" + funcs + action, encoding="utf-8")
    env = dict(os.environ, MNT_DIR=str(mnt), OUT_DIR=str(out), T_KIND=kind, T_SECRET=str(secret))
    res = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, timeout=30)
    assert res.returncode == 0, res.stderr + res.stdout

    if kind == "regular":
        assert dest.is_file() and not dest.is_symlink()
        assert dest.read_text() == "guest data"
    else:
        assert not dest.exists() and not dest.is_symlink()
    assert secret.read_text() == "host private data"
    assert stat.S_IMODE(secret.stat().st_mode) == 0o600
