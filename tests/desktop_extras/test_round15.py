"""Round 15 tests: OpenSSH reconcile & fail-closed config, resumable FirstLogon,
PS 5.1 progress bar suppression, live NBD direct/offset connect, early stop on
terminal failure, and ISO Security round 14 follow-ups (a)-(c)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
from firstlogon_guards import guard_loader

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
COMMON = SCRIPTS / "lib" / "Common.psm1"
ENABLE_SSH = SCRIPTS / "Enable-OpenSSH.ps1"
FIRST_LOGON = SCRIPTS / "FirstLogon-Setup.ps1"
BUILDER = ROOT / "scripts" / "Build-Win11MacOSIso.ps1"
RUN_VM = ROOT / "tests" / "ci" / "run-vm-install.sh"
README = ROOT / "README.md"
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)


def _extract_ps_func(path: Path, name: str) -> str:
    src = path.read_text(encoding="utf-8")
    m = re.search(r"(?ms)^function " + re.escape(name) + r" \{\n.*?^\}", src)
    assert m, f"function {name} not found in {path}"
    return m.group(0)


def _run_pwsh(tmp_path: Path, script_body: str, env_extra: dict | None = None) -> dict:
    assert PWSH, "pwsh is required"
    ps = tmp_path / "test.ps1"
    ps.write_text("$ErrorActionPreference = 'Stop'\nSet-StrictMode -Version Latest\n" + script_body, encoding="utf-8")
    env = dict(os.environ)
    if env_extra:
        env.update(env_extra)
    res = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(ps)],
                         env=env, capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stderr + "\n" + res.stdout
    return json.loads(res.stdout.strip().splitlines()[-1])


# --- Item 1: OpenSSH delayed SYSTEM retry trigger ---

def test_openssh_reconcile_task_registers_delayed_system_retry(tmp_path: Path):
    fn = _extract_ps_func(COMMON, "Register-WinMacOSOpenSshReconcileTask")
    body = fn + r"""
$script:Triggers = New-Object System.Collections.Generic.List[object]
$script:Registered = $null
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName='') }
function New-ScheduledTaskAction { param($Execute, $Argument) [PSCustomObject]@{Execute=$Execute; Argument=$Argument} }
function New-ScheduledTaskTrigger {
    param([switch]$AtStartup, [switch]$AtLogOn, [switch]$Once, $At, $RepetitionInterval, $RepetitionDuration)
    $t = [PSCustomObject]@{
        AtStartup=[bool]$AtStartup; AtLogOn=[bool]$AtLogOn; Once=[bool]$Once;
        HasAt=($null -ne $At); HasRepInterval=($null -ne $RepetitionInterval); HasRepDuration=($null -ne $RepetitionDuration)
    }
    $script:Triggers.Add($t)
    return $t
}
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [PSCustomObject]@{UserId=$UserId; LogonType=$LogonType; RunLevel=$RunLevel} }
function New-ScheduledTaskSettingsSet { param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, $ExecutionTimeLimit) [PSCustomObject]@{Ok=$true} }
function Register-ScheduledTask {
    param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch]$Force)
    $script:Registered = [PSCustomObject]@{TaskName=$TaskName; Action=$Action; Triggers=@($Trigger); Principal=$Principal}
}
$env:SystemRoot = $env:T_ROOT
Register-WinMacOSOpenSshReconcileTask -KitRoot $env:T_ROOT -TargetUser 'User'
[PSCustomObject]@{
    user = $script:Registered.Principal.UserId
    runLevel = $script:Registered.Principal.RunLevel
    arg = $script:Registered.Action.Argument
    triggerCount = $script:Registered.Triggers.Count
    hasStartup = (@($script:Registered.Triggers | Where-Object { $_.AtStartup }).Count -eq 1)
    hasLogon = (@($script:Registered.Triggers | Where-Object { $_.AtLogOn }).Count -eq 1)
    hasDelayedOnce = (@($script:Registered.Triggers | Where-Object { $_.Once -and $_.HasAt -and $_.HasRepInterval -and $_.HasRepDuration }).Count -eq 1)
} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_ROOT": str(tmp_path)})
    assert data["user"] == "SYSTEM"
    assert data["runLevel"] == "Highest"
    assert "-Reconcile" in data["arg"] and '-TargetUser "User"' in data["arg"]
    assert data["triggerCount"] == 3
    assert data["hasStartup"] is True
    assert data["hasLogon"] is True
    assert data["hasDelayedOnce"] is True


def test_openssh_logs_wuauserv_state_before_capability_install():
    text = ENABLE_SSH.read_text(encoding="utf-8")
    assert "Get-Service -Name 'wuauserv'" in text
    assert text.index("Get-Service -Name 'wuauserv'") < text.index("Add-WindowsCapability -Online -Name $capName")


# --- Item 2: PS 5.1 progress bar suppression & resumable FirstLogon ---

def test_invoke_safe_https_download_suppresses_progress_bar(tmp_path: Path):
    funcs = "\n".join(_extract_ps_func(COMMON, n) for n in (
        "Get-WinMacOSTrustRecords", "Test-FileSha256",
        "New-WinMacOSVerificationException", "Invoke-SafeHttpsDownload",
    ))
    content = b"payload-bytes"
    digest = hashlib.sha256(content).hexdigest()
    body = funcs + r"""
$root = $env:T_ROOT
$staged = Join-Path $root 'staging'
$dest = Join-Path $root 'out/file.bin'
New-Item -ItemType Directory -Path $staged -Force | Out-Null
$env:TEMP = Join-Path $root 'forbidden'
$env:TMP = $env:TEMP; $env:LOCALAPPDATA = ''; $env:USERPROFILE = ''
$script:SeenPref = ''
function Initialize-WinMacOSStagingDirectory { return $staged }
function Invoke-WebRequest {
    [CmdletBinding()] param([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile, [string]$UserAgent)
    $script:SeenPref = [string]$ProgressPreference
    [IO.File]::WriteAllText($OutFile, 'payload-bytes')
}
$ProgressPreference = 'Continue'
Invoke-SafeHttpsDownload -Url 'https://example.invalid/a.bin' -Destination $dest -ExpectedSha256 $env:T_HASH
[PSCustomObject]@{inside=$script:SeenPref; outside=[string]$ProgressPreference; exists=(Test-Path -LiteralPath $dest)} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_ROOT": str(tmp_path), "T_HASH": digest})
    assert data == {"inside": "SilentlyContinue", "outside": "Continue", "exists": True}


def test_first_logon_resume_task_register_and_unregister(tmp_path: Path):
    funcs = "\n".join(_extract_ps_func(COMMON, n) for n in (
        "Register-WinMacOSFirstLogonResumeTask", "Unregister-WinMacOSFirstLogonResumeTask",
    ))
    body = funcs + r"""
$script:Tasks = @{}
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName='') }
function New-ScheduledTaskAction { param($Execute, $Argument) [PSCustomObject]@{Execute=$Execute; Argument=$Argument} }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User) [PSCustomObject]@{AtLogOn=[bool]$AtLogOn; User=$User} }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [PSCustomObject]@{UserId=$UserId; LogonType=$LogonType; RunLevel=$RunLevel} }
function New-ScheduledTaskSettingsSet { param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, $ExecutionTimeLimit) [PSCustomObject]@{Ok=$true} }
function Register-ScheduledTask { param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch]$Force) $script:Tasks[$TaskName] = $Principal }
function Get-ScheduledTask { param($TaskName) if ($script:Tasks.ContainsKey($TaskName)) { $script:Tasks[$TaskName] } }
function Unregister-ScheduledTask { param($TaskName, [switch]$Confirm) $script:Tasks.Remove($TaskName) }

$refusedSystem = $false
try { Register-WinMacOSFirstLogonResumeTask -TargetUser 'SYSTEM' } catch { $refusedSystem = $true }
$env:SystemRoot = $env:T_ROOT
Register-WinMacOSFirstLogonResumeTask -KitRoot $env:T_ROOT -TargetUser 'User'
$presentBefore = $script:Tasks.ContainsKey('Win11MacOS FirstLogon Resume')
Unregister-WinMacOSFirstLogonResumeTask
$presentAfter = $script:Tasks.ContainsKey('Win11MacOS FirstLogon Resume')
[PSCustomObject]@{refusedSystem=$refusedSystem; presentBefore=$presentBefore; presentAfter=$presentAfter} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_ROOT": str(tmp_path)})
    assert data == {"refusedSystem": True, "presentBefore": True, "presentAfter": False}


def test_first_logon_resume_marker_and_max_attempts_fail_closed(tmp_path: Path):
    src = FIRST_LOGON.read_text(encoding="utf-8")
    start = src.index("    Assert-WinMacOSFirstLogonCanContinue -Step 'recording first-logon state' -KeepLock")
    end = src.index("    $kitConfig = Get-KitConfig", start)
    resume_block = src[start:end]

    body = r"""
$stateDir = Join-Path $env:T_ROOT 'state'
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$kitRoot = $env:T_ROOT
$doneMarker = Join-Path $stateDir 'first-logon.done'
$failedMarker = Join-Path $stateDir 'first-logon.failed'
$inProgressMarker = Join-Path $stateDir 'first-logon.in-progress'
$maxResumeAttempts = 3
$Force = $false
$env:USERNAME = 'User'
$script:RegCalls = 0
$script:UnregCalls = 0
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName='') }
function Write-WinMacOSAtomicText { param($Path, $Content) [IO.File]::WriteAllText($Path, $Content) }
function Register-WinMacOSFirstLogonResumeTask { param($KitRoot, $TargetUser, $LogName) $script:RegCalls++ }
function Unregister-WinMacOSFirstLogonResumeTask { param($LogName) $script:UnregCalls++ }

""" + guard_loader() + "\nfunction Invoke-ResumeBlock {\n" + resume_block + r"""
    return 'proceeded'
}

$r1 = Invoke-ResumeBlock
$a1 = (Get-Content -LiteralPath $inProgressMarker -Raw | ConvertFrom-Json).attempts
$r2 = Invoke-ResumeBlock
$a2 = (Get-Content -LiteralPath $inProgressMarker -Raw | ConvertFrom-Json).attempts
$r3 = Invoke-ResumeBlock
$a3 = (Get-Content -LiteralPath $inProgressMarker -Raw | ConvertFrom-Json).attempts
$r4Failed = $false
try { $null = Invoke-ResumeBlock } catch { $r4Failed = $true }
$failedExists = Test-Path -LiteralPath $failedMarker
$inProgAfterFail = Test-Path -LiteralPath $inProgressMarker

[IO.File]::WriteAllText($doneMarker, 'status=ok')
[IO.File]::WriteAllText($inProgressMarker, '{"attempts":1}')
$regBeforeDone = $script:RegCalls
$unregBeforeDone = $script:UnregCalls
$rDone = Invoke-ResumeBlock
[PSCustomObject]@{
    attempts = @($a1, $a2, $a3)
    r4Failed = $r4Failed
    failedExists = $failedExists
    inProgAfterFail = $inProgAfterFail
    regCalls = $script:RegCalls
    regDeltaOnDone = ($script:RegCalls - $regBeforeDone)
    unregDeltaOnDone = ($script:UnregCalls - $unregBeforeDone)
    inProgAfterDone = (Test-Path -LiteralPath $inProgressMarker)
    doneRet = [string]$rDone
} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_ROOT": str(tmp_path)})
    assert data["attempts"] == [1, 2, 3]
    assert data["r4Failed"] is True
    assert data["failedExists"] is True
    assert data["inProgAfterFail"] is False
    assert data["regCalls"] == 3
    assert data["regDeltaOnDone"] == 0
    assert data["unregDeltaOnDone"] == 1
    assert data["inProgAfterDone"] is False
    assert not data["doneRet"]


# --- Item 4 & 5: Live NBD direct connect, offset attach, readable filter, early stop on terminal failed ---

def _extract_vm_funcs(tmp_path: Path) -> Path:
    src = RUN_VM.read_text(encoding="utf-8")
    a = src.index("live_nbd_free_kb()")
    b = src.index('\nMNT_DIR="${WORK}/mnt"', a)
    out = tmp_path / "nbd_funcs.sh"
    ga = src.index("# NBD and the associated mounts operate on host block devices.")
    gb = src.index('OWNED_WORK=""', ga)
    ua = src.index("nbd_attached_loops()")
    ub = src.index("# Look for completion evidence on the disk while the VM runs", ua)
    prefix = "export WIN11_VM_ALLOW_LOCAL_NBD=1\n"
    out.write_text(prefix + src[ga:gb] + src[ua:ub] + src[a:b] + "\n", encoding="utf-8")
    return out


def test_live_nbd_connect_prefers_nbd_client_and_falls_back_to_cache_none(tmp_path: Path):
    funcs = _extract_vm_funcs(tmp_path)
    script = tmp_path / "run.sh"
    script.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
source "{funcs}"
WORK="{tmp_path}"
LIVE_NBD_PORT=10999
ACTION_LOG="{tmp_path}/actions.log"
log_action() {{ echo "$*" >> "$ACTION_LOG"; }}
CALLS="{tmp_path}/calls.log"
: > "$CALLS"
command() {{
  if [[ "$1" == "-v" && "$2" == "nbd-client" ]]; then return 0; fi
  builtin command "$@"
}}
sudo() {{
  echo "$*" >> "$CALLS"
  case "$1" in
    nbd-client)
      if [[ "$2" == "-d" ]]; then return 0; fi
      [[ "${{NBD_CLIENT_FAIL:-0}}" == "0" ]]
      ;;
    qemu-nbd)
      return 0
      ;;
    blockdev)
      echo "512"
      return 0
      ;;
    *) return 0 ;;
  esac
}}
live_nbd_dev_readable() {{
  [[ "${{DEV_READABLE:-1}}" == "1" ]]
}}
NBD_CLIENT_FAIL=0 DEV_READABLE=1 connect_live_nbd /dev/nbd1 1
echo "CASE1_END" >> "$CALLS"
NBD_CLIENT_FAIL=0 DEV_READABLE=0 connect_live_nbd /dev/nbd1 1
echo "CASE2_END" >> "$CALLS"
""", encoding="utf-8")
    res = subprocess.run(["bash", str(script)], capture_output=True, text=True)
    assert res.returncode == 0, res.stderr + res.stdout
    calls = (tmp_path / "calls.log").read_text(encoding="utf-8")
    c1, c2 = calls.split("CASE1_END", 1)
    assert "nbd-client -N disk0 -r -b 512 127.0.0.1 10999 /dev/nbd1" in c1
    assert "--connect=/dev/nbd1" not in c1
    assert "qemu-nbd --read-only --format=raw --cache=none --aio=threads --connect=/dev/nbd1 nbd://127.0.0.1:10999/disk0" in c2


def test_live_nbd_offset_parts_uses_direct_qemu_nbd_when_dev_unreadable(tmp_path: Path):
    funcs = _extract_vm_funcs(tmp_path)
    script = tmp_path / "run.sh"
    script.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
source "{funcs}"
WORK="{tmp_path}"
LIVE_NBD_PORT=10999
ACTION_LOG="{tmp_path}/actions.log"
log_action() {{ echo "$*" >> "$ACTION_LOG"; }}
CALLS="{tmp_path}/calls.log"
: > "$CALLS"
live_nbd_dev_readable() {{ return 1; }}
live_nbd_gpt_offsets() {{
  printf "1048576 209715200\\n227540992 84734377984\\n"
}}
sudo() {{
  echo "$*" >> "$CALLS"
  return 0
}}
parts="$(live_nbd_offset_parts /dev/nbd1)"
echo "PARTS=$parts"
live_nbd_userspace_cleanup
""", encoding="utf-8")
    res = subprocess.run(["bash", str(script)], capture_output=True, text=True)
    assert res.returncode == 0, res.stderr + res.stdout
    calls = (tmp_path / "calls.log").read_text(encoding="utf-8")
    assert "losetup" not in calls
    assert "--offset=1048576 --connect=/dev/nbd2" in calls
    assert "--offset=227540992 --connect=/dev/nbd3" in calls


def test_evidence_on_disk_stops_on_terminal_failed_but_not_while_in_progress(tmp_path: Path):
    mnt = tmp_path / "mnt"
    (mnt / "Win11MacOS" / "state").mkdir(parents=True)
    src = RUN_VM.read_text(encoding="utf-8")
    m = re.search(r'(?ms)(if \[\[ "\$\{LABEL\}" == "baseline" \]\]; then.*?)(?=\n      fi\n      umount_ntfs_ro)', src)
    assert m
    block = m.group(1)

    def eval_markers(has_done: bool, has_failed: bool, has_inprog: bool) -> int:
        for fn in ("first-logon.done", "first-logon.failed", "first-logon.in-progress"):
            p = mnt / "Win11MacOS" / "state" / fn
            if p.exists():
                p.unlink()
        if has_done:
            (mnt / "Win11MacOS" / "state" / "first-logon.done").write_text("ok")
        if has_failed:
            (mnt / "Win11MacOS" / "state" / "first-logon.failed").write_text("fail")
        if has_inprog:
            (mnt / "Win11MacOS" / "state" / "first-logon.in-progress").write_text("{}")
        s = tmp_path / "m.sh"
        s.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
LABEL="kit"
MNT_DIR="{mnt}"
found=1
log_action() {{ :; }}
copy_live_state_from_mnt() {{ :; }}
sudo() {{ "$@"; }}
for _ in 1; do
{block}
done
exit "$found"
""", encoding="utf-8")
        return subprocess.run(["bash", str(s)], capture_output=True, text=True).returncode

    assert eval_markers(False, False, False) == 1
    assert eval_markers(True, False, False) == 0
    assert eval_markers(False, True, False) == 0
    assert eval_markers(False, True, True) == 1


# --- Item 6: Fail-closed Enable-OpenSSH.ps1 & FirstLogon-Setup.ps1 ---

@pytest.mark.parametrize("cfg_mode", ["throws", "null", "missing-key", "non-bool"])
def test_enable_openssh_fails_closed_when_kit_config_unreadable(tmp_path: Path, cfg_mode: str):
    src = ENABLE_SSH.read_text(encoding="utf-8")
    start = src.index("$openSshEnabled = $false")
    end = src.index("function Resolve-OpenSshTargetUser", start)
    guard = src[start:end]

    child = tmp_path / "child.ps1"
    out_file = tmp_path / "out.json"
    child.write_text(r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$logName = 'openssh.log'
$kitRoot = $env:T_ROOT
$Reconcile = $false
$script:Logs = New-Object System.Collections.Generic.List[string]
$script:Contained = $false
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName='') $script:Logs.Add("$Level|$Message") }
function Test-WinMacOSOpenSshExistingExposure { return $true }
function Invoke-WinMacOSOpenSshContainment {
    param($KitRoot, $LogName)
    $script:Contained = $true
    [IO.File]::WriteAllText($env:T_OUT, (@{contained=$true; logs=@($script:Logs)} | ConvertTo-Json -Compress))
}
function Unregister-WinMacOSOpenSshReconcileTask { param($LogName) }
function Get-KitConfig {
    if ($env:CFG_MODE -eq 'throws') { throw 'disk read error' }
    if ($env:CFG_MODE -eq 'null') { return $null }
    if ($env:CFG_MODE -eq 'missing-key') { return [PSCustomObject]@{ theme = 'dark' } }
    if ($env:CFG_MODE -eq 'non-bool') { return [PSCustomObject]@{ openSsh = [PSCustomObject]@{ enabled = 'yes' } } }
}
""" + guard + "\n[IO.File]::WriteAllText($env:T_OUT, 'REACHED_INSTALL')\n", encoding="utf-8")

    env = dict(os.environ, T_ROOT=str(tmp_path), CFG_MODE=cfg_mode, T_OUT=str(out_file))
    res = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(child)],
                         env=env, capture_output=True, text=True, timeout=60)
    assert res.returncode == 1, res.stdout + res.stderr
    assert out_file.is_file()
    raw = out_file.read_text(encoding="utf-8")
    assert raw != "REACHED_INSTALL"
    data = json.loads(raw)
    assert data["contained"] is True
    assert any("FAIL:" in line and "failing closed" in line for line in data["logs"])


# --- ISO Security (a): Test-WinMacOSOpenSshHardened requires administrators_authorized_keys ---

def test_openssh_hardened_fails_when_authorized_keys_missing(tmp_path: Path):
    fn = _extract_ps_func(COMMON, "Test-WinMacOSOpenSshHardened")
    body = fn + r"""
$kit = Join-Path $env:T_ROOT 'kit'
$pd = Join-Path $env:T_ROOT 'programdata'
$env:ProgramData = $pd
New-Item -ItemType Directory -Path (Join-Path $kit 'state'), (Join-Path $pd 'ssh') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $kit 'state/openssh-hardened.marker'), 'ok')
[IO.File]::WriteAllText((Join-Path $pd 'ssh/sshd_config'), "PasswordAuthentication no`nPubkeyAuthentication yes`n")
function Assert-WinMacOSNoReparsePoint { param($Path) }
function Get-NetFirewallRule { param($Name) [PSCustomObject]@{Enabled='True'; Profile='Private'} }
function Get-Service { param($Name) [PSCustomObject]@{StartType='Automatic'} }
function Get-WinMacOSOpenSshAdditionalFirewallRules { return @() }
function Get-WinMacOSOpenSshKeysAcl {
    param($Path)
    [PSCustomObject]@{
        Protected = $true
        Entries = @(
            [PSCustomObject]@{Inherited=$false; Sid='S-1-5-32-544'},
            [PSCustomObject]@{Inherited=$false; Sid='S-1-5-18'}
        )
    }
}
$withoutFile = Test-WinMacOSOpenSshHardened -KitRoot $kit
[IO.File]::WriteAllText((Join-Path $pd 'ssh/administrators_authorized_keys'), '')
$withFile = Test-WinMacOSOpenSshHardened -KitRoot $kit
[PSCustomObject]@{withoutFile=$withoutFile; withFile=$withFile} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_ROOT": str(tmp_path)})
    assert data == {"withoutFile": False, "withFile": True}


# --- ISO Security (b): README registration failure sentence ---

def test_readme_reconcile_registration_failure_mentions_sshd_and_extra_rules():
    text = README.read_text(encoding="utf-8")
    assert "sshd service" in text
    assert "OpenSSH-Server-In-TCP" in text
    assert "additional OpenSSH firewall rule" in text


# --- ISO Security (c): Test-MountCleanupSafe fails closed if Get-WindowsImage is absent ---

def test_mount_cleanup_fails_closed_when_get_windows_image_missing(tmp_path: Path):
    fn = _extract_ps_func(BUILDER, "Test-MountCleanupSafe")
    mount_dir = tmp_path / "win11macos-mnt-test"
    mount_dir.mkdir()
    body = fn + r"""
if (Get-Command 'Get-WindowsImage' -ErrorAction SilentlyContinue) {
    Remove-Item Function:\Get-WindowsImage -ErrorAction SilentlyContinue
}
$safe = Test-MountCleanupSafe -MountDir $env:T_MNT
[PSCustomObject]@{safe=$safe; stillExists=(Test-Path -LiteralPath $env:T_MNT)} | ConvertTo-Json -Compress
"""
    data = _run_pwsh(tmp_path, body, {"T_MNT": str(mount_dir)})
    assert data == {"safe": False, "stillExists": True}
