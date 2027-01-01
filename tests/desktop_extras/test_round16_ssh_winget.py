"""OpenSSH serialization and non-elevated WinGet dependency recovery."""
from __future__ import annotations

import json
import os
import queue
import shutil
import subprocess
import threading

import pytest
from ps_harness import SCRIPTS, run_ps

PWSH = shutil.which("pwsh") or "/tmp/pwsh/pwsh"


def shared_loader():
    common = str(SCRIPTS / "lib" / "Common.psm1").replace("'", "''")
    return r"""
$sharedTokens=$null; $sharedErrors=$null
$sharedAst=[System.Management.Automation.Language.Parser]::ParseFile('__COMMON__',[ref]$sharedTokens,[ref]$sharedErrors)
foreach ($sharedFn in $sharedAst.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]}, $false)) {
 if ($sharedFn.Name -in @('New-WinMacOSSecureMutex','Get-WinMacOSOpenSshObservedState')) {
   . ([scriptblock]::Create($sharedFn.Extent.Text))
 }
}
""".replace("__COMMON__", common)


def ssh_block():
    src = (SCRIPTS / "Enable-OpenSSH.ps1").read_text()
    return shared_loader() + src[src.index("# BEGIN OpenSSH instance mutex"):src.index("# END OpenSSH instance mutex")]


@pytest.fixture
def holder(tmp_path):
    script = tmp_path / "holder.ps1"
    script.write_text(r"""
$m = New-Object System.Threading.Mutex($false, 'Global\Win11MacOS-OpenSSH')
[void]$m.WaitOne()
[Console]::Out.WriteLine('ready')
[Console]::Out.Flush()
[void][Console]::In.ReadLine()
$m.ReleaseMutex()
$m.Dispose()
""")
    p = subprocess.Popen([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    q = queue.Queue()
    threading.Thread(target=lambda: q.put(p.stdout.readline()), daemon=True).start()
    try:
        assert q.get(timeout=20).strip() == "ready"
        yield p
    finally:
        if p.poll() is None:
            try:
                p.stdin.write("\n")
                p.stdin.flush()
                p.wait(timeout=10)
            except (OSError, subprocess.TimeoutExpired):
                p.kill()
                p.wait()
        for f in (p.stdin, p.stdout, p.stderr):
            f.close()


@pytest.mark.parametrize("mode", ["normal", "reconcile", "child"])
def test_openssh_busy_instance_exits_without_changing_state(tmp_path, holder, mode):
    result = tmp_path / "probe.json"
    script = tmp_path / "probe.ps1"
    script.write_text(r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$kitRoot = 'test'
$logName = 'openssh.log'
$Reconcile = $env:SSH_MODE -eq 'reconcile'
$ReconcileInstanceChild = $env:SSH_MODE -eq 'child'
function Write-WinMacOSLog { param($Message,$Level,$LogName) }
function Test-WinMacOSOpenSshHardened { param($KitRoot) $false }
function Test-WinMacOSOpenSshExistingExposure { $true }
function Get-Service { [pscustomobject]@{Name='sshd';Status='Stopped';StartType='Disabled'} }
function Invoke-WinMacOSOpenSshContainment {
 param($KitRoot,$LogName)
 [IO.File]::WriteAllText(($env:SSH_RESULT + '.contained'), 'yes')
}
""" + ssh_block() + r"""
[IO.File]::WriteAllText($env:SSH_RESULT, 'acquired')
Exit-OpenSshInstanceMutex
exit 0
""")
    env = dict(os.environ, SSH_MODE=mode, SSH_RESULT=str(result))
    p = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                       env=env, capture_output=True, text=True, timeout=30)
    assert p.returncode == (75 if mode == "child" else 0), p.stdout + p.stderr
    assert not result.exists()
    assert "Another Enable-OpenSSH or reconcile instance is running" in p.stdout
    assert not (tmp_path / "probe.json.contained").exists()

    holder.stdin.write("\n")
    holder.stdin.flush()
    holder.wait(timeout=10)
    p = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                       env=env, capture_output=True, text=True, timeout=30)
    assert p.returncode == 0, p.stdout + p.stderr
    assert result.read_text() == "acquired"


def test_openssh_abandoned_mutex_contains_before_recovery(tmp_path):
    body = r"""
$kitRoot='test'
$logName='openssh.log'
$script:holder = New-Object System.Threading.Mutex($false, 'Global\Win11MacOS-OpenSSH')
$script:events = New-Object System.Collections.Generic.List[string]
$child = [IO.Path]::Combine($env:QA_TMP, 'abandon.ps1')
[IO.File]::WriteAllText($child, '$m=[System.Threading.Mutex]::OpenExisting(''Global\Win11MacOS-OpenSSH''); [void]$m.WaitOne(); [Environment]::Exit(0)')
& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $child
function Write-WinMacOSLog { param($Message,$Level,$LogName) }
function Test-WinMacOSOpenSshHardened { param($KitRoot) $false }
function Test-WinMacOSOpenSshExistingExposure { $true }
function Invoke-WinMacOSOpenSshContainment { [CmdletBinding()] param($KitRoot,$LogName) $script:events.Add('contain') }
""" + ssh_block() + r"""
$script:events.Add('continue')
Exit-OpenSshInstanceMutex
$script:holder.Dispose()
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json @{events=@($script:events)}))
"""
    assert run_ps(tmp_path, [], body)["events"] == ["contain", "continue"]


def test_reconcile_transfers_mutex_to_child():
    src = (SCRIPTS / "Enable-OpenSSH.ps1").read_text()
    launch = src.index("$reconcileProc = Start-Process")
    release = src.rfind("Exit-OpenSshInstanceMutex", 0, launch)
    assert release >= 0
    assert "$childArgs += '-ReconcileInstanceChild'" in src[release-150:launch]
    assert src.index("$openSshMutexAcquired = [bool](Enter-OpenSshInstanceMutex)", launch) < src.index(
        "Reconcile run timed out", launch)
    assert src.rstrip().endswith("finally {\n    Exit-OpenSshInstanceMutex\n}")


@pytest.mark.parametrize("package", ["FilesCommunity.Files", "MicaForEveryone.MicaForEveryone"])
@pytest.mark.parametrize("initial,limited,found,retry,success", [
    (-1978334960, 0, True, True, True),
    (-1978335107, 0, True, True, True),
    (-1978334960, -1978335215, True, True, False),
    (-1978334960, 0, False, True, False),
    (-1978335215, 0, True, False, False),
    (0, 0, True, False, True),
])
def test_winget_dependency_scope_retry(tmp_path, package, initial, limited, found, retry, success):
    body = r"""
Set-StrictMode -Version Latest
$script:calls = 0
$script:retries = 0
function Write-WinMacOSLog { [CmdletBinding()] param($Message,$Level,$LogName) }
function Test-WingetPackageInstalled {
 param($PackageId)
 if ($script:calls -eq 0) { return $false }
 return __FOUND__
}
function winget { $script:calls++; $global:LASTEXITCODE = __INITIAL__ }
function Invoke-WinMacOSLimitedWingetInstall {
 param($PackageId,$LogName)
 $script:retries++
 return __LIMITED__
}
$r = Install-PinnedWingetPackage -PackageId '__PACKAGE__'
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json @{
 success=[bool]$r.Success; retries=$script:retries; calls=$script:calls
}))
"""
    body = (body.replace("__FOUND__", "$true" if found else "$false")
            .replace("__INITIAL__", str(initial)).replace("__LIMITED__", str(limited))
            .replace("__PACKAGE__", package))
    r = run_ps(tmp_path, [("lib/Common.psm1", "Install-PinnedWingetPackage"), ("lib/Common.psm1", "Invoke-WinMacOSLimitedWingetInstall")], body)
    assert r == {"success": success, "retries": int(retry), "calls": 1}
