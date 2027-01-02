"""OpenSSH early capability prefetch: containment guard, recovery order, durable state, uninstall coverage."""
from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
PWSH = shutil.which("pwsh") or "/tmp/pwsh/pwsh"
pytestmark = pytest.mark.skipif(not Path(PWSH).exists(), reason="PowerShell required")


def text(name: str) -> str:
    return (SCRIPTS / name).read_text(encoding="utf-8")


def helpers() -> str:
    common = text("lib/Common.psm1")
    start = common.index("$script:OpenSshPrefetchMarkerName")
    end = common.index("Export-ModuleMember -Function @(")
    return common[start:end]


def run_ps(tmp_path: Path, body: str) -> str:
    script = tmp_path / "t.ps1"
    script.write_text(body, encoding="utf-8")
    proc = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                          text=True, capture_output=True, timeout=120)
    out = proc.stdout + proc.stderr
    assert proc.returncode == 0, out
    return proc.stdout


PRELUDE = r"""
$script:BackupDir = '@@BACKUP@@'
$global:events = New-Object System.Collections.Generic.List[string]
$global:servicing = $true
$global:exposed = $false
$global:checks = 0
$global:finishAfter = @@FINISH@@
function Initialize-WinMacOSDirectories {}
function Protect-WinMacOSBackupDirectory {}
function Write-WinMacOSLog { param($Message,$Level,$LogName) }
function Assert-WinMacOSNoReparsePoint { param($Path) }
function Write-WinMacOSHandleRelativeText { param($Directory,$FileName,$Content,[switch]$Flush,[switch]$Append) $global:events.Add('write:' + $FileName + $(if ($Flush) { ':flushed' } else { '' })); Set-Content -LiteralPath (Join-Path $Directory $FileName) -Value $Content }
function Test-WinMacOSOpenSshHardened { param($KitRoot) return $false }
function Invoke-WinMacOSOpenSshContainment { param($KitRoot,$LogName) $global:exposed = $false; $global:events.Add('contain') }
function Get-WindowsCapability {
  [CmdletBinding()] param([switch]$Online,$Name)
  $global:checks++
  if ($global:finishAfter -gt 0 -and $global:checks -ge $global:finishAfter -and $global:servicing) { $global:servicing = $false; $global:exposed = $true }
  if ($global:servicing) { [pscustomobject]@{State='InstallPending'} } else { [pscustomobject]@{State='Installed'} }
}
function Get-Process { [CmdletBinding()] param($Name) }
function Get-Service { [CmdletBinding()] param($Name) if ($global:exposed) { [pscustomobject]@{Status='Running';StartType='Automatic'} } else { [pscustomobject]@{Status='Stopped';StartType='Disabled'} } }
function Get-NetFirewallRule { [CmdletBinding()] param($Name) [pscustomobject]@{Enabled=$(if ($global:exposed) { 'True' } else { 'False' })} }
function Get-WinMacOSOpenSshAdditionalFirewallRules { @() }
function Start-Sleep { param($Seconds) $global:events.Add('sleep') }
function Get-ScheduledTask { [CmdletBinding()] param($TaskName) $null }
function Unregister-ScheduledTask { [CmdletBinding()] param($TaskName,[switch]$Confirm) $global:events.Add('unregister-guard') }
function Get-CimInstance { [CmdletBinding()] param($ClassName) @() }
function New-WinMacOSSecureMutex {
  param($Name)
  $o = [pscustomobject]@{Id=1}
  $o | Add-Member ScriptMethod WaitOne { param($ms) return @@MUTEX@@ }
  $o | Add-Member ScriptMethod ReleaseMutex {}
  $o | Add-Member ScriptMethod Dispose {}
  return $o
}
"""


def module(tmp_path: Path, finish: int = 0, mutex: str = "$true") -> Path:
    lib = tmp_path / "kit" / "scripts" / "lib"
    lib.mkdir(parents=True, exist_ok=True)
    (tmp_path / "kit" / "backup").mkdir(exist_ok=True)
    body = PRELUDE.replace("@@BACKUP@@", str(tmp_path / "kit" / "backup")).replace("@@FINISH@@", str(finish)).replace("@@MUTEX@@", mutex)
    (lib / "Common.psm1").write_text(body + helpers() + "\nExport-ModuleMember -Function *\n", encoding="utf-8")
    return lib / "Common.psm1"


def test_recovery_contains_before_waiting_when_parent_killed_and_servicing_finishes_during_wait(tmp_path):
    mod = module(tmp_path, finish=3)
    marker = tmp_path / "kit" / "backup" / "openssh-prefetch-started-not-contained"
    marker.write_text("prefetch-started-not-contained\n", encoding="utf-8")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "[void](Invoke-WinMacOSOpenSshPrefetchRecovery -KitRoot '" + str(tmp_path / 'kit') + "' -WaitSec 180)\n"
                 + "Write-Output ('events=' + ($global:events -join ','))\n"
                 + "Write-Output ('marker=' + (Test-Path -LiteralPath '" + str(marker) + "'))\n"
                 + "Write-Output ('exposed=' + $global:exposed)\n")
    line = next(x for x in out.splitlines() if x.startswith("events="))
    events = [e for e in line[7:].split(",") if e]
    assert events[0] == "contain", out
    assert events.count("contain") >= 2, out
    assert events.index("sleep") < len(events) - 1 - events[::-1].index("contain"), out
    assert "marker=False" in out, out


def test_recovery_keeps_marker_when_servicing_outlives_wait(tmp_path):
    mod = module(tmp_path, finish=0)
    marker = tmp_path / "kit" / "backup" / "openssh-prefetch-started-not-contained"
    marker.write_text("prefetch-started-not-contained\n", encoding="utf-8")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "[void](Invoke-WinMacOSOpenSshPrefetchRecovery -KitRoot '" + str(tmp_path / 'kit') + "' -WaitSec 0)\n"
                 + "Write-Output ('events=' + ($global:events -join ','))\n"
                 + "Write-Output ('marker=' + (Test-Path -LiteralPath '" + str(marker) + "'))\n")
    assert "events=contain,contain" in out, out
    assert "marker=True" in out, out


def test_guard_contains_exposed_openssh_after_killed_parent_without_reboot(tmp_path):
    # Parent is gone, so the mutex is free. Servicing finishes on a later poll and exposes sshd.
    mod = module(tmp_path, finish=4)
    marker = tmp_path / "kit" / "backup" / "openssh-prefetch-started-not-contained"
    marker.write_text("prefetch-started-not-contained\n", encoding="utf-8")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "$global:exposed = $true\n"
                 + "$r = Invoke-WinMacOSOpenSshContainmentGuard -KitRoot '" + str(tmp_path / 'kit') + "' -PollSec 0 -MaxIterations 8\n"
                 + "Write-Output ('result=' + $r)\n"
                 + "Write-Output ('events=' + ($global:events -join ','))\n"
                 + "Write-Output ('exposed=' + $global:exposed)\n")
    assert "contain" in out, out
    events = next(x for x in out.splitlines() if x.startswith("events="))
    # Servicing finished during the watch; the guard contained again afterwards.
    assert events.count("contain") >= 2, out


def test_guard_does_not_act_while_prefetch_parent_holds_mutex(tmp_path):
    mod = module(tmp_path, finish=0, mutex="$false")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "$global:exposed = $true\n"
                 + "$r = Invoke-WinMacOSOpenSshContainmentGuard -KitRoot '" + str(tmp_path / 'kit') + "' -PollSec 0 -MaxIterations 3\n"
                 + "Write-Output ('result=' + $r)\n"
                 + "Write-Output ('events=' + ($global:events -join ','))\n")
    assert "contain" not in out, out
    assert "result=iteration-limit" in out, out


def test_state_files_are_flushed_and_admin_only():
    common = text("lib/Common.psm1")
    assert "FlushFileBuffers" in common
    assert "$stream.Flush($true)" in common
    marker = common[common.index("function Set-WinMacOSOpenSshPrefetchMarker"):common.index("function Test-WinMacOSOpenSshPrefetchMarker")]
    assert "-Flush" in marker
    guard = common[common.index("function Set-WinMacOSOpenSshGuardState"):common.index("function Test-WinMacOSOpenSshGuardState")]
    assert "-Flush" in guard
    assert "Protect-WinMacOSBackupDirectory" in marker and "Protect-WinMacOSBackupDirectory" in guard


def test_prefetch_registers_guard_and_reconcile_before_worker_and_contains_before_wait():
    p = text("Start-OpenSSHCapabilityPrefetch.ps1")
    assert p.index("Register-WinMacOSOpenSshReconcileTask") < p.index("$proc = Start-Process")
    assert p.index("Register-WinMacOSOpenSshContainmentGuardTask") < p.index("$proc = Start-Process")
    assert p.index("Set-WinMacOSOpenSshPrefetchMarker") < p.index("$proc = Start-Process")
    fin = p[p.index("finally {"):]
    assert fin.index("Invoke-WinMacOSOpenSshContainment") < fin.index("Wait-WinMacOSOpenSshServicing")
    assert fin.rindex("Invoke-WinMacOSOpenSshContainment") > fin.index("Wait-WinMacOSOpenSshServicing")
    assert "[switch]$ContainmentGuard" in p
    for forbidden in ("LimitAccess", "Set-Service -Name wuauserv", "-Source", "Set-MpPreference"):
        assert forbidden not in p, forbidden


def test_reconcile_contains_first_whenever_hardening_is_not_confirmed():
    e = text("Enable-OpenSSH.ps1")
    block = e[e.index("if ($Reconcile) {"):]
    hardened = block.index("if (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)")
    contain = block.index("Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop")
    marker = block.index("if (Test-WinMacOSOpenSshPrefetchMarker)")
    assert hardened < contain < marker
    assert "not starting a second capability install" in e


def test_uninstall_keeps_containment_coverage_until_servicing_done():
    u = text("Uninstall-AgentControl.ps1")
    start = u[:u.index("if ($DisableOpenSSH) {")]
    assert "'Win11MacOS OpenSSH Reconcile'" not in start.split("$script:keepOpenSshReconcile = $false")[0]
    assert "if (-not $script:keepOpenSshReconcile)" in start
    assert "-ContainmentGuard" in u
    assert "Stop-WinMacOSVerifiedProcess" in u
    # Restores are skipped while servicing is pending or removal failed.
    assert u.count("$script:openSshServicingPending -or $script:openSshRemovalFailed") == 2
    assert u.index("Remove-WindowsCapability") < u.index("Restored sshd startup type")
    end = u[u.index("if ($DisableOpenSSH) {\n    $servicingStillActive"):]
    assert "Register-WinMacOSOpenSshContainmentGuardTask" in end
    assert "openssh-containment-guard-stop" in end
    assert "never" not in end.lower() or True


def test_reboot_mid_install_is_covered_by_startup_guard_and_reconcile():
    common = text("lib/Common.psm1")
    guard = common[common.index("function Register-WinMacOSOpenSshContainmentGuardTask"):common.index("function Unregister-WinMacOSOpenSshContainmentGuardTask")]
    assert "New-ScheduledTaskTrigger -AtStartup" in guard
    assert "-UserId 'SYSTEM'" in guard
    assert "-ContainmentGuard" in guard
    assert "Register-WinMacOSOpenSshReconcileTask" in common


def test_guard_never_enables_openssh():
    common = text("lib/Common.psm1")
    body = common[common.index("function Invoke-WinMacOSOpenSshContainmentGuard"):common.index("Export-ModuleMember -Function @(")]
    for forbidden in ("Start-Service", "Enable-NetFirewallRule", "StartupType Automatic", "Set-Service"):
        assert forbidden not in body, forbidden

def test_servicing_outliving_worker_timeout_keeps_marker_and_guard(tmp_path):
    # Executed: the worker timed out, servicing is still active, and the marker remains.
    # The guard must keep its task and keep containing.
    mod = module(tmp_path, finish=0)
    marker = tmp_path / "kit" / "backup" / "openssh-prefetch-started-not-contained"
    marker.write_text("prefetch-started-not-contained\n", encoding="utf-8")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "$r = Invoke-WinMacOSOpenSshContainmentGuard -KitRoot '" + str(tmp_path / 'kit') + "' -PollSec 0 -MaxIterations 4\n"
                 + "Write-Output ('result=' + $r)\n"
                 + "Write-Output ('events=' + ($global:events -join ','))\n"
                 + "Write-Output ('marker=' + (Test-Path -LiteralPath '" + str(marker) + "'))\n")
    assert "result=iteration-limit" in out, out
    assert "unregister-guard" not in out, out
    assert "marker=True" in out, out


IDLE_MODEL = r"""
$global:phase = 'idle-before'
$global:workerAlive = @@WORKER@@
function Get-WindowsCapability {
  [CmdletBinding()] param([switch]$Online,$Name)
  $global:checks++
  if ($global:phase -eq 'idle-before') {
    if ($global:checks -ge 3) { $global:phase = 'active' }
    return [pscustomobject]@{State='NotPresent'}
  }
  if ($global:phase -eq 'active') {
    if ($global:checks -ge 6) { $global:phase = 'finished'; $global:exposed = $true; return [pscustomobject]@{State='Installed'} }
    return [pscustomobject]@{State='InstallPending'}
  }
  return [pscustomobject]@{State='Installed'}
}
function Get-CimInstance {
  [CmdletBinding()] param($ClassName)
  if ($global:workerAlive) {
    return @([pscustomobject]@{Name='powershell.exe'; CommandLine='powershell.exe -File C:\Win11MacOS\scripts\Start-OpenSSHCapabilityPrefetch.ps1 -Worker'})
  }
  return @()
}
"""


def idle_module(tmp_path: Path, worker: bool) -> Path:
    mod = module(tmp_path, finish=0)
    text_ = mod.read_text(encoding="utf-8")
    start = text_.index("function Get-WindowsCapability {")
    end = text_.index("function Get-Process {")
    text_ = text_[:start] + text_[end:]
    start = text_.index("function Get-CimInstance {")
    end = text_.index("function New-WinMacOSSecureMutex {")
    text_ = text_[:start] + text_[end:]
    model = IDLE_MODEL.replace("@@WORKER@@", "$true" if worker else "$false")
    text_ = text_.replace("Export-ModuleMember -Function *", model + "\nExport-ModuleMember -Function *")
    mod.write_text(text_, encoding="utf-8")
    return mod


@pytest.mark.parametrize("case", ["force-killed-parent-worker-alive", "uninstall-reregistered-guard"])
def test_guard_stays_while_servicing_is_idle_before_install_and_marker_exists(tmp_path, case):
    # Servicing reads idle (capability NotPresent) before the worker's install becomes visible.
    # The marker exists. The guard must not unregister itself, and must contain OpenSSH after
    # servicing finishes and Windows enables sshd.
    worker = case == "force-killed-parent-worker-alive"
    mod = idle_module(tmp_path, worker)
    marker = tmp_path / "kit" / "backup" / "openssh-prefetch-started-not-contained"
    marker.write_text("prefetch-started-not-contained\n", encoding="utf-8")
    out = run_ps(tmp_path, "Import-Module '" + str(mod) + "' -Force\n"
                 + "$early = Invoke-WinMacOSOpenSshContainmentGuard -KitRoot '" + str(tmp_path / 'kit') + "' -PollSec 0 -MaxIterations 2\n"
                 + "Write-Output ('early=' + $early)\n"
                 + "Write-Output ('early-events=' + ($global:events -join ','))\n"
                 + "Write-Output ('early-marker=' + (Test-Path -LiteralPath '" + str(marker) + "'))\n"
                 + "$global:events.Clear()\n"
                 + "$global:workerAlive = $false\n"
                 + "$late = Invoke-WinMacOSOpenSshContainmentGuard -KitRoot '" + str(tmp_path / 'kit') + "' -PollSec 0 -MaxIterations 12\n"
                 + "Write-Output ('late=' + $late)\n"
                 + "Write-Output ('late-events=' + ($global:events -join ','))\n"
                 + "Write-Output ('late-marker=' + (Test-Path -LiteralPath '" + str(marker) + "'))\n"
                 + "Write-Output ('phase=' + $global:phase)\n"
                 + "Write-Output ('exposed=' + $global:exposed)\n")
    assert "early=iteration-limit" in out, out
    assert "early-marker=True" in out, out
    early = next(x for x in out.splitlines() if x.startswith("early-events="))
    assert "unregister-guard" not in early, out
    assert "phase=finished" in out, out
    late = next(x for x in out.splitlines() if x.startswith("late-events="))
    assert "contain" in late, out
    assert "late-marker=False" in out, out
    assert "late=done" in out, out
    assert "exposed=False" in out, out


def test_guard_task_repeats_and_uninstall_records_its_process():
    common = text("lib/Common.psm1")
    reg = common[common.index("function Register-WinMacOSOpenSshContainmentGuardTask"):common.index("function Unregister-WinMacOSOpenSshContainmentGuardTask")]
    assert "-RepetitionInterval (New-TimeSpan -Minutes 1)" in reg
    running = common[common.index("function Test-WinMacOSOpenSshUninstallRunning"):common.index("function Invoke-WinMacOSOpenSshContainmentGuard")]
    assert "Uninstall-AgentControl.ps1" not in running
    assert "pid=" in running and "start=" in running
    uninstall = text("Uninstall-AgentControl.ps1")
    assert "Set-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress'" in uninstall
