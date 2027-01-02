"""Round 21 and later checks for baseline guard, verified process stops, disk-page clicks, and diagnostics."""
from __future__ import annotations

import os
import pytest
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
GUARD = ROOT / "scripts" / "check-baseline-release.py"


def run_guard(root: Path) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(GUARD), "--root", str(root)], text=True, capture_output=True)


def test_release_tree_passes_baseline_guard():
    proc = run_guard(ROOT)
    assert proc.returncode == 0, proc.stderr


def test_guard_detects_case_utf16_and_quoted_shutdown(tmp_path: Path):
    overlay = tmp_path / "iso-overlay"
    overlay.mkdir()
    (overlay / "autounattend.xml").write_bytes("shutdown.exe  \"/s\"".encode("utf-16"))
    proc = run_guard(tmp_path)
    assert proc.returncode == 1
    assert "shutdown command" in proc.stderr

    (overlay / "autounattend.xml").write_text("<unattend/>", encoding="utf-8")
    docs = tmp_path / "docs"
    docs.mkdir()
    (docs / "notes.md").write_text("Do not run shutdown /s from the overlay docs.\n", encoding="utf-8")
    proc = run_guard(tmp_path)
    assert proc.returncode == 0, proc.stderr


def test_guard_detects_case_insensitive_marker_and_symlink(tmp_path: Path):
    marker = "QA-TEST-ONLY-" + "BASELINE"
    (tmp_path / "leak.txt").write_text(marker, encoding="utf-8")
    proc = run_guard(tmp_path)
    assert proc.returncode == 1

    (tmp_path / "leak.txt").unlink()
    target = tmp_path / "real.xml"
    target.write_text("<unattend/>", encoding="utf-8")
    link = tmp_path / "iso-overlay"
    link.mkdir()
    os.symlink(target, link / "autounattend.xml")
    proc = run_guard(tmp_path)
    assert proc.returncode == 1
    assert "symlinked answer file" in proc.stderr


def test_builders_run_baseline_guard():
    package = (ROOT / "scripts" / "package-kit.sh").read_text(encoding="utf-8")
    linux = (ROOT / "scripts" / "build-iso.sh").read_text(encoding="utf-8")
    windows = (ROOT / "scripts" / "Build-Win11MacOSIso.ps1").read_text(encoding="utf-8")
    assert "check-baseline-release.py" in package
    assert "check-baseline-release.py" in linux
    assert "baseline answer file guard" in windows
    assert "symbolic link" in linux
    assert "ReparsePoint" in windows


def test_legacy_kills_use_verified_helper():
    files = [
        SCRIPTS / "Apply-MacOSTheme.ps1",
        SCRIPTS / "Uninstall-MacOSTheme.ps1",
        SCRIPTS / "lib" / "Extras.psm1",
        SCRIPTS / "Uninstall-AgentControl.ps1",
        SCRIPTS / "Toggle-AgentControl.ps1",
        SCRIPTS / "Reset-AgentBrowserProfile.ps1",
        SCRIPTS / "Install-AgentControl.ps1",
    ]
    for path in files:
        text = path.read_text(encoding="utf-8")
        assert "Stop-Process -Name" not in text, path.name
        assert "Stop-Process -Id" not in text, path.name
        if path.name == "Install-AgentControl.ps1":
            assert "$running.Kill()" in text
        else:
            assert "Stop-WinMacOS" in text, path.name
    common = (SCRIPTS / "lib" / "Common.psm1").read_text(encoding="utf-8")
    assert "$proc.Kill()" in common
    assert "$proc.Handle" in common
    state = (SCRIPTS.parent / "agent-control" / "agent_control" / "state.py").read_text(encoding="utf-8")
    assert "taskkill" not in state
    assert "create_time" in state


def test_disk_page_uses_mouse_and_confirms_change():
    harness = (ROOT / "tests" / "ci" / "run-vm-install.sh").read_text(encoding="utf-8")
    detector = (ROOT / "tests" / "ci" / "detect-setup-screen.py").read_text(encoding="utf-8")
    assert "disk_targets" in detector
    assert "mouse-click Disk 0" in harness
    assert "Disk page no longer showing after attempt" in harness
    assert "TIMEOUT_SEC=4200" in harness


def test_hang_diagnostics_and_nbd_cleanup():
    harness = (ROOT / "tests" / "ci" / "run-vm-install.sh").read_text(encoding="utf-8")
    assert "host-samples.log" in harness
    assert "nbd-client -d" in harness
    assert "blockdev --flushbufs" in harness
    assert "Ignoring stale partition node" in harness
    assert "qemu-io -r -f qcow2" in harness
    assert "iflag=direct" not in harness
    assert "winpe-setupact.log" in harness
    assert "windows-panther-setupact.log" in harness


def test_openssh_installed_at_setup_follows_default_hardening():
    import json
    import re
    setup = (ROOT / "iso-overlay" / "sources" / "$OEM$" / "$$" / "Setup" / "Scripts" / "SetupComplete.cmd").read_text(encoding="utf-8")
    enable = (SCRIPTS / "Enable-OpenSSH.ps1").read_text(encoding="utf-8")
    common = (SCRIPTS / "lib" / "Common.psm1").read_text(encoding="utf-8")
    uninstall = (SCRIPTS / "Uninstall-AgentControl.ps1").read_text(encoding="utf-8")
    prefetch = (SCRIPTS / "Start-OpenSSHCapabilityPrefetch.ps1").read_text(encoding="utf-8")
    assert "Start-OpenSSHCapabilityPrefetch.ps1" in setup
    assert "Add-WindowsCapability" in prefetch
    assert "prefetch from SetupComplete" in enable
    assert "Start-OpenSSHCapabilityPrefetch.ps1" in uninstall
    install = enable.index("Add-WindowsCapability -Online -Name $capName | Out-Null")
    contain = enable.index("# Step 3: IMMEDIATELY disable OpenSSH-Server-In-TCP")
    assert install < contain
    assert re.search(r"PasswordAuthentication\s+no", enable)
    assert "PubkeyAuthentication yes" in enable
    assert "Profile Private" in enable
    kit = json.loads((SCRIPTS.parent / "kit.json").read_text(encoding="utf-8"))
    assert kit["openSsh"]["enabled"] is True


def test_trust_report_pip_evidence_still_present():
    first = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    assert "AgentPipHashVerification" in first


def test_verified_process_helper_refuses_mismatched_identity(tmp_path: Path):
    import shutil
    pwsh = shutil.which("pwsh") or "/tmp/pwsh/pwsh"
    child_pid = int(subprocess.check_output(["bash", "-c", "sleep 60 >/dev/null 2>&1 & echo $!"], text=True).strip())
    class Detached:
        pid = child_pid
    child = Detached()
    try:
        ps = tmp_path / "kill.ps1"
        common = str(SCRIPTS / "lib" / "Common.psm1").replace("'", "''")
        ps.write_text(r"""
$ErrorActionPreference='Stop'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile('@@COMMON@@',[ref]$t,[ref]$e)
$fn=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stop-WinMacOSVerifiedProcess'},$true)
Invoke-Expression $fn.Extent.Text
$p=Get-Process -Id @@PID@@
$null=$p.Handle
Write-Output ('path=' + [string]$p.Path)
$a=Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -ExpectedPath '/not/the/program' -ExpectedStartTime $p.StartTime -Process $p
$b=Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -ExpectedPath ([string]$p.Path) -ExpectedStartTime ($p.StartTime.AddMinutes(-5)) -Process $p
$c=Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -Process $p
Write-Output "mismatch=$a,$b,$c alive=$(-not $p.HasExited)"
$d=Stop-WinMacOSVerifiedProcess -ProcessId $p.Id -ExpectedPath ([string]$p.Path) -ExpectedStartTime $p.StartTime -Process $p
Write-Output "matched=$d exited=$($p.HasExited)"
""".replace("@@COMMON@@", common).replace("@@PID@@", str(child.pid)))
        proc = subprocess.run([pwsh, "-NoProfile", "-NonInteractive", "-File", str(ps)], text=True, capture_output=True, timeout=60)
        out = proc.stdout + proc.stderr
        assert proc.returncode == 0, out
        assert "mismatch=False,False,False alive=True" in out, out
        assert "matched=True exited=True" in out, out
    finally:
        try:
            os.kill(child.pid, 9)
        except ProcessLookupError:
            pass


def test_guard_rejects_every_symlink_and_overlay_doc_shutdown(tmp_path: Path):
    target = tmp_path / "real.txt"
    target.write_text("ok\n", encoding="utf-8")
    link_dir = tmp_path / "iso-overlay" / "notes"
    link_dir.mkdir(parents=True)
    os.symlink(target, link_dir / "readme.txt")
    proc = run_guard(tmp_path)
    assert proc.returncode == 1
    assert "symlink or reparse point" in proc.stderr

    (link_dir / "readme.txt").unlink()
    (link_dir / "readme.txt").write_text("Do not run shutdown /s here.\n", encoding="utf-8")
    proc = run_guard(tmp_path)
    assert proc.returncode == 1
    assert "shutdown command" in proc.stderr

    windows = (ROOT / "scripts" / "Build-Win11MacOSIso.ps1").read_text(encoding="utf-8")
    assert "symlink or reparse point" in windows
    assert "-not $doc -and $shutdownCmd" not in windows


def test_state_refuses_kill_when_executable_path_unreadable():
    state = (SCRIPTS.parent / "agent-control" / "agent_control" / "state.py").read_text(encoding="utf-8")
    assert "if not exe or not current:" in state
    assert "if exe and current and" not in state
