"""Round 17: busy OpenSSH state, secured mutexes, and leftover winget tasks."""
from __future__ import annotations

import json
import os
import re
import subprocess
import time

import pytest
from ps_harness import SCRIPTS, run_ps
from test_round16_ssh_winget import PWSH, holder, ssh_block  # noqa: F401

COMMON = SCRIPTS / "lib" / "Common.psm1"


def save(expr):
    return "\n[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject " + expr + " -Depth 8))\n"


def run(tmp_path, names, body):
    names = list(dict.fromkeys(list(names) + ["Write-WinMacOSLog"]))
    return run_ps(tmp_path, [("lib/Common.psm1", n) for n in names], body)


STATE = r"""
Set-StrictMode -Version Latest
$script:logs = New-Object System.Collections.Generic.List[string]
$script:contained = 0
$script:critical = New-Object System.Collections.Generic.List[string]
function Write-WinMacOSLog { [CmdletBinding()] param($Message,$Level,$LogName) $script:logs.Add([string]$Message) }
function Test-WinMacOSOpenSshHardened { [CmdletBinding()] param($KitRoot) return ($env:QA_STATE -eq 'hardened') }
function Test-WinMacOSOpenSshExistingExposure {
 [CmdletBinding()] param()
 if ($env:QA_STATE -eq 'unknown') { throw 'query failed' }
 return ($env:QA_STATE -ne 'absent')
}
function Get-Service {
 [CmdletBinding()] param()
 if ($env:QA_STATE -eq 'exposed') {
   [pscustomobject]@{Name='sshd';Status='Running';StartType='Automatic'}
 } else {
   [pscustomobject]@{Name='sshd';Status='Stopped';StartType='Disabled'}
 }
}
function Get-NetFirewallRule {
 [CmdletBinding()] param()
 $enabled='False'
 if ($env:QA_STATE -eq 'firewall') { $enabled='True' }
 [pscustomobject]@{Name='OpenSSH-Server-In-TCP';Enabled=$enabled}
}
function Invoke-WinMacOSOpenSshFirewallQuery { [CmdletBinding()] param($Command) Get-NetFirewallRule }
function Get-WinMacOSOpenSshAdditionalFirewallRules { [CmdletBinding()] param() }
function Invoke-WinMacOSOpenSshContainment {
 [CmdletBinding()] param($KitRoot,$LogName)
 $script:contained++
 Write-Host 'TEST containment invoked'
}
function Add-WinMacOSCriticalFailure { param($Reason) $script:critical.Add([string]$Reason) }
"""


@pytest.mark.parametrize("value,expected", [
    ("hardened", "hardened"), ("absent", "absent"), ("disabled", "disabled"),
    ("exposed", "exposed"), ("firewall", "exposed"), ("unknown", "unknown"),
])
def test_observed_openssh_state(tmp_path, monkeypatch, value, expected):
    monkeypatch.setenv("QA_STATE", value)
    body = STATE + "\n$observed=Get-WinMacOSOpenSshObservedState -KitRoot 'test'\n"
    body += save("@{state=$observed; contained=$script:contained}")
    assert run(tmp_path, ["Get-WinMacOSOpenSshObservedState"], body) == {"state": expected, "contained": 0}


def busy_script(tmp_path, value, child=False, wait=True):
    block = ssh_block()
    assert "-WaitMilliseconds 5000" in block
    if wait:
        block = block.replace("-WaitMilliseconds 5000", "-WaitMilliseconds 50")
    prefix = STATE + "\n$kitRoot='test'\n$logName='openssh.log'\n"
    prefix += "$ReconcileInstanceChild=$env:QA_CHILD -eq '1'\n"
    script = tmp_path / "busy.ps1"
    env = dict(os.environ, QA_STATE=value, QA_CHILD="1" if child else "0")
    return script, prefix, block, env


@pytest.mark.parametrize("child", [False, True])
@pytest.mark.parametrize("value", ["hardened", "absent", "disabled", "exposed", "unknown"])
def test_busy_openssh_reports_actual_state(tmp_path, holder, value, child):
    script, prefix, block, env = busy_script(tmp_path, value, child)
    script.write_text(prefix + block + "\nWrite-Output 'UNEXPECTED CONTINUATION'\nexit 99\n")
    p = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                       env=env, capture_output=True, text=True, timeout=30)
    out = p.stdout + p.stderr
    assert "UNEXPECTED CONTINUATION" not in out, out
    assert "OpenSSH contained" not in out, out
    assert "TEST containment invoked" not in out, out
    if value in ("exposed", "unknown"):
        assert p.returncode == 1, out
        assert f"FAIL: OpenSSH state is {value}" in out, out
    else:
        assert p.returncode == (75 if child else 0), out
        assert f"Observed OpenSSH state: {value}" in out, out
    assert "No containment was performed by this instance" in out, out


@pytest.mark.parametrize("after", ["hardened", "exposed"])
def test_busy_openssh_rechecks_after_mutex_release(tmp_path, holder, after):
    script, prefix, block, env = busy_script(tmp_path, "exposed", wait=False)
    needle = "        # Give the active instance a bounded chance to finish, then contain under the mutex."
    assert needle in block
    block = block.replace(needle, needle + """
        [IO.File]::WriteAllText($env:QA_SIGNAL, 'waiting')
        while (-not [IO.File]::Exists($env:QA_SIGNAL + '.released')) { Start-Sleep -Milliseconds 20 }
        $env:QA_STATE=$env:QA_AFTER""")
    script.write_text(prefix + block + "\nexit 99\n")
    signal = tmp_path / "signal"
    env.update(QA_SIGNAL=str(signal), QA_AFTER=after)
    p = subprocess.Popen([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                         env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        deadline = time.time() + 20
        while not signal.exists() and p.poll() is None and time.time() < deadline:
            time.sleep(0.05)
        assert signal.exists()
        holder.stdin.write("\n")
        holder.stdin.flush()
        holder.wait(timeout=10)
        (tmp_path / "signal.released").write_text("yes")
        out, err = p.communicate(timeout=20)
    finally:
        if p.poll() is None:
            p.kill()
            p.communicate()
    assert p.returncode == 0, out + err
    if after == "hardened":
        assert "TEST containment invoked" not in out
        assert "observed OpenSSH state: hardened" in out
    else:
        assert "TEST containment invoked" in out
        assert "OpenSSH contained after waiting" in out


def test_openssh_secure_mutex_creation_failure_stops(tmp_path):
    script, prefix, block, env = busy_script(tmp_path, "disabled")
    block = block.replace("# BEGIN OpenSSH instance mutex", """function New-WinMacOSSecureMutex {
 [CmdletBinding()] param($Name)
 throw 'secure mutex creation failed'
}
# BEGIN OpenSSH instance mutex""")
    script.write_text(prefix + block + "\nWrite-Output 'UNEXPECTED CONTINUATION'\nexit 99\n")
    p = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                       env=env, capture_output=True, text=True, timeout=30)
    out = p.stdout + p.stderr
    assert p.returncode not in (0, 99), out
    assert "Could not acquire the OpenSSH mutex" in out
    assert "UNEXPECTED CONTINUATION" not in out


@pytest.mark.parametrize("mode,value", [
    ("acquired", "exposed"), ("busy", "hardened"), ("busy", "absent"),
    ("busy", "disabled"), ("busy", "exposed"), ("busy", "unknown"),
    ("check-error", "exposed"), ("create-error", "exposed"),
])
def test_firstlogon_records_only_actual_containment(tmp_path, monkeypatch, mode, value):
    monkeypatch.setenv("QA_STATE", value)
    monkeypatch.setenv("QA_MODE", mode)
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text()
    start = src.index("    if ((Test-Path variable:openSshProc) -and $null -ne $openSshProc) {")
    end = src.index("        if (Test-Path variable:trustEntries) {", start)
    block = src[start:end] + "    }\n"
    body = STATE + r"""
$kitRoot='test'
$openSshTimeoutSec=1
$openSshProc=[pscustomobject]@{ExitCode=1}
$openSshProc | Add-Member ScriptMethod WaitForExit { param($ms) return $true }
$openSshProc | Add-Member ScriptMethod Dispose { }
function New-WinMacOSSecureMutex {
 [CmdletBinding()] param($Name)
 if ($env:QA_MODE -eq 'create-error') { throw 'secure mutex creation failed' }
 $m=[pscustomobject]@{}
 $m | Add-Member ScriptMethod WaitOne { param($ms) return ($env:QA_MODE -eq 'acquired') }
 $m | Add-Member ScriptMethod ReleaseMutex { }
 $m | Add-Member ScriptMethod Dispose { }
 return $m
}
if ($env:QA_MODE -eq 'check-error') {
 function Get-WinMacOSOpenSshObservedState { [CmdletBinding()] param($KitRoot) throw 'inspection failed' }
}
function Assert-WinMacOSFirstLogonCanContinue { [CmdletBinding()] param($Step,[switch]$KeepLock) }
function Register-WinMacOSOpenSshReconcileTask { [CmdletBinding()] param($KitRoot,$TargetUser,$LogName) }
function Exit-WinMacOSFirstLogonMutex { [CmdletBinding()] param() }
""" + block + save("@{result=$sshResult; contained=$script:contained; logs=@($script:logs); critical=@($script:critical)}")
    r = run(tmp_path, ["Get-WinMacOSOpenSshObservedState"], body)
    if mode == "acquired":
        assert r["result"] == "pending (contained)"
        assert r["contained"] == 1
        assert any(x.startswith("OpenSSH contained") for x in r["logs"])
        assert r["critical"] == []
        return
    assert r["contained"] == 0
    assert r["result"] != "pending (contained)"
    assert not any(x.startswith("OpenSSH contained") for x in r["logs"])
    if mode == "create-error":
        assert r["result"].startswith("FAIL (containment failed:")
        assert r["critical"]
    elif mode == "check-error" or value in ("exposed", "unknown"):
        expected = "unknown" if mode == "check-error" else value
        assert r["result"] == f"FAIL (OpenSSH {expected}; containment not performed)"
        assert len(r["critical"]) == 1
    else:
        assert value in r["result"]
        assert "no containment" in r["result"]
        assert r["critical"] == []


# Simulate Windows-only ACL APIs to exercise both production branches on Linux.
FAKE_ACL = r"""
using System;
using System.Collections.Generic;
public enum QARights { FullControl }
public enum QAAccess { Allow, Deny }
public class QASid {
 public string Value;
 public QASid(string value) { Value=value; }
}
public class QARule {
 public QASid IdentityReference;
 public string AccessControlType;
 public QARule(QASid sid, QARights rights, QAAccess access) {
   IdentityReference=sid; AccessControlType=access.ToString();
 }
}
public class QASecurity {
 public List<QARule> Rules=new List<QARule>();
 public QASecurity() {
   if (QAEnv.Mode=="security-error") throw new Exception("security descriptor failed");
 }
 public QASid Owner;
 public void SetOwner(QASid owner) { Owner=owner; }
 public QASid GetOwner(Type t) {
   if (QAEnv.Mode=="owner-missing") return null;
   if (QAEnv.Mode=="owner-user") return new QASid("S-1-5-21-100-200-300-1001");
   if (QAEnv.Mode=="owner-error") throw new UnauthorizedAccessException("owner unavailable");
   return Owner;
 }
 public void AddAccessRule(QARule rule) { Rules.Add(rule); }
 public QARule[] GetAccessRules(bool a,bool b,Type t) { return Rules.ToArray(); }
}
public class QAIdentity {
 public QASid User;
 public QAIdentity() {
   User=new QASid(QAEnv.Mode=="system" ? "S-1-5-18" : "S-1-5-21-100-200-300-500");
 }
 public void Dispose() { }
 public static QAIdentity GetCurrent() { return new QAIdentity(); }
}
public class QAMutex {
 private QASecurity security;
 public QAMutex(QASecurity s) { security=s; }
 public QASecurity GetAccessControl() { return security; }
 public void Dispose() { QAEnv.Disposed++; }
}
public static class QAEnv {
 public static string Mode="";
 public static int Disposed=0;
 public static string CreatedBy="";
 public static QAMutex Make(string api,bool owned,string name,object security) {
   if (owned) throw new Exception("must not acquire initially");
   var s=(QASecurity)security;
   CreatedBy=api;
   if (Mode=="create-error") throw new UnauthorizedAccessException("creation denied");
   if (Mode=="null") return null;
   if (Mode=="broad") s.Rules[1]=new QARule(new QASid("S-1-5-1"),QARights.FullControl,QAAccess.Allow);
   return new QAMutex(s);
 }
}
public class QAConstructor {
 public QAMutex Invoke(object[] args) {
   return QAEnv.Make("framework",(bool)args[0],(string)args[1],args[3]);
 }
}
public static class QAFramework {
 public static QAConstructor GetConstructor(Type[] types) {
   if (QAEnv.Mode=="missing-constructor") return null;
   if (types.Length!=4 || types[0]!=typeof(bool) || types[1]!=typeof(string) ||
       types[2]!=typeof(bool).MakeByRefType() || types[3]!=typeof(QASecurity))
      throw new Exception("wrong constructor signature");
   return new QAConstructor();
 }
}
public static class QACore {
 public static QAMutex Create(bool owned,string name,ref bool created,QASecurity security) {
   created=true;
   return QAEnv.Make("core",owned,name,security);
 }
}
public static class QAExtensions {
 public static QASecurity GetAccessControl(QAMutex mutex) { return mutex.GetAccessControl(); }
}
"""


@pytest.mark.parametrize("edition", ["Desktop", "Core"])
@pytest.mark.parametrize("name", [r"Global\Win11MacOS-OpenSSH", r"Global\Win11MacOS-FirstLogon-Uninstall"])
@pytest.mark.parametrize("mode", ["ok", "security-error", "create-error", "null", "broad", "missing-constructor"])
def test_secure_mutex_windows_branches(tmp_path, monkeypatch, edition, name, mode):
    src = COMMON.read_text()
    start = src.index("function New-WinMacOSSecureMutex {")
    fn = src[start:src.index("\n}\n", start) + 3]
    replacements = [
        ("[System.Environment]::OSVersion.Platform", "[System.PlatformID]::Win32NT"),
        ("$PSVersionTable.PSEdition", "$env:QA_EDITION"),
        ("System.Security.AccessControl.MutexSecurity", "QASecurity"),
        ("System.Security.AccessControl.MutexAccessRule", "QARule"),
        ("System.Security.AccessControl.MutexRights", "QARights"),
        ("System.Security.AccessControl.AccessControlType", "QAAccess"),
        ("System.Security.Principal.SecurityIdentifier", "QASid"),
        ("[System.Security.Principal.WindowsIdentity]", "[QAIdentity]"),
        ("[System.Threading.Mutex].GetConstructor", "[QAFramework]::GetConstructor"),
        ("[System.Threading.MutexAcl]", "[QACore]"),
        ("[System.Threading.ThreadingAclExtensions]", "[QAExtensions]"),
    ]
    for a, b in replacements:
        assert a in fn, a
        fn = fn.replace(a, b)
    (tmp_path / "fake.cs").write_text(FAKE_ACL)
    (tmp_path / "function.ps1").write_text(fn)
    monkeypatch.setenv("QA_MODE", mode)
    monkeypatch.setenv("QA_EDITION", edition)
    monkeypatch.setenv("QA_NAME", name)
    body = r"""
Add-Type -Path ([IO.Path]::Combine($env:QA_TMP,'fake.cs'))
[QAEnv]::Mode=$env:QA_MODE
function Add-Type { [CmdletBinding()] param($AssemblyName) }
. ([scriptblock]::Create([IO.File]::ReadAllText([IO.Path]::Combine($env:QA_TMP,'function.ps1'))))
$failure=''
$mutex=$null
try { $mutex=New-WinMacOSSecureMutex -Name $env:QA_NAME -ErrorAction Stop } catch { $failure=$_.Exception.Message }
$sids=@()
$ownerValue=''
if ($null -ne $mutex) { $ownerValue=[string]$mutex.GetAccessControl().Owner.Value }
if ($null -ne $mutex) { $sids=@($mutex.GetAccessControl().Rules | ForEach-Object { $_.IdentityReference.Value }) }
""" + save("@{failure=$failure; created=($null -ne $mutex); api=[QAEnv]::CreatedBy; disposed=[QAEnv]::Disposed; sids=$sids; owner=$ownerValue}")
    r = run(tmp_path, ["New-WinMacOSSecureMutex"], body)
    success = mode in ("ok", "system") or (mode == "missing-constructor" and edition == "Core")
    if success:
        assert r["failure"] == ""
        assert r["created"]
        assert sorted(r["sids"]) == ["S-1-5-18", "S-1-5-32-544"]
        assert r["api"] == ("framework" if edition == "Desktop" else "core")
        assert r["owner"] == ("S-1-5-18" if mode == "system" else "S-1-5-32-544")
    else:
        assert "Could not create the secured mutex" in r["failure"]
        assert not r["created"]
        if mode == "broad":
            assert r["disposed"] == 1


def test_all_kit_mutexes_use_secure_creation():
    for f in SCRIPTS.rglob("*"):
        if f.suffix in (".ps1", ".psm1") and f.name != "Common.psm1":
            assert "New-Object System.Threading.Mutex" not in f.read_text(encoding="utf-8-sig"), f
    assert COMMON.read_text().count("New-Object System.Threading.Mutex") == 1
    calls = []
    for rel in ("Enable-OpenSSH.ps1", "FirstLogon-Setup.ps1", "lib/Common.psm1", "Start-OpenSSHCapabilityPrefetch.ps1"):
        calls += re.findall(r"New-WinMacOSSecureMutex -Name '([^']+)' -ErrorAction Stop",
                            (SCRIPTS / rel).read_text())
    assert sorted(calls) == sorted([
        r"Global\Win11MacOS-OpenSSH", r"Global\Win11MacOS-OpenSSH", r"Global\Win11MacOS-OpenSSH",
        r"Global\Win11MacOS-OpenSSH", r"Global\Win11MacOS-FirstLogon-Uninstall",
    ])


def test_firstlogon_mutex_creation_failure_is_fail_closed(tmp_path):
    body = r"""
function New-WinMacOSSecureMutex { [CmdletBinding()] param($Name) throw 'creation denied' }
$failed=$false
try { Enter-WinMacOSFirstLogonMutex -ErrorAction Stop } catch { $failed=$true }
$s=Get-WinMacOSFirstLogonMutexState
""" + save("@{failed=$failed; depth=[int]$s.Depth; mutex=($null -ne $s.Mutex)}")
    r = run(tmp_path, ["Get-WinMacOSFirstLogonMutexState", "Enter-WinMacOSFirstLogonMutex"], body)
    assert r == {"failed": True, "depth": 0, "mutex": False}


PREFIX = "Win11MacOS Limited Winget Install "
GOOD1 = PREFIX + "0123456789abcdef0123456789abcdef"
GOOD2 = PREFIX + "ffffffffffffffffffffffffffffffff"

TASK_MOCKS = r"""
Set-StrictMode -Version Latest
$script:events = New-Object System.Collections.Generic.List[string]
function Get-ScheduledTask {
 [CmdletBinding()] param($TaskPath)
 if ($TaskPath -ne '\') { throw 'unexpected task path' }
 if ($env:QA_FAIL -eq 'query') { throw 'query failed' }
 foreach ($t in @($env:QA_TASKS | ConvertFrom-Json)) { $t }
}
function Stop-ScheduledTask {
 [CmdletBinding()] param($TaskName,$TaskPath)
 if ($TaskPath -ne '\') { throw 'unexpected stop path' }
 $script:events.Add("stop:$TaskName")
}
function Unregister-ScheduledTask {
 [CmdletBinding(SupportsShouldProcess=$true)] param($TaskName,$TaskPath)
 if ($TaskPath -ne '\') { throw 'unexpected remove path' }
 if ($env:QA_FAIL -eq 'remove' -and $TaskName -like '*0123456789abcdef') { throw 'remove failed' }
 $script:events.Add("remove:$TaskName")
}
"""


def cleanup_block():
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text()
    start = src.index("# Remove temporary winget tasks left behind")
    end = src.index("# Do not reapply the kit after an uninstall.", start)
    assert src.index(r"Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force") < start
    assert start < src.index("$transcriptPath = Join-Path")
    return src[start:end]


def task(name, path="\\", state="Ready"):
    return {"TaskName": name, "TaskPath": path, "State": state}


def test_startup_removes_only_exact_leftover_winget_tasks(tmp_path, monkeypatch):
    guid = "0123456789abcdef0123456789abcdef"
    bad = [
        PREFIX.rstrip(), PREFIX, PREFIX + "not-a-guid",
        PREFIX + "01234567-89ab-cdef-0123-456789abcdef",
        PREFIX + guid.upper(), GOOD1 + " extra", GOOD1 + "0", GOOD1[:-1],
        "X" + GOOD1, PREFIX.lower() + guid, PREFIX + " " + guid,
        "Win11MacOS FirstLogon Resume", GOOD1 + "\n",
    ]
    tasks = [task(GOOD1), task(GOOD2, state="Running"), task(GOOD1, path="\\Other\\")]
    tasks += [task(n) for n in bad]
    monkeypatch.setenv("QA_TASKS", json.dumps(tasks))
    monkeypatch.setenv("QA_FAIL", "0")
    body = TASK_MOCKS + cleanup_block() + save("@{events=@($script:events)}")
    r = run(tmp_path, ["Remove-WinMacOSLeftoverWingetTasks"], body)
    assert r["events"] == [f"remove:{GOOD1}", f"stop:{GOOD2}", f"remove:{GOOD2}"]


@pytest.mark.parametrize("failure", ["query", "remove"])
def test_startup_cleanup_warns_and_continues(tmp_path, monkeypatch, failure):
    monkeypatch.setenv("QA_TASKS", json.dumps([task(GOOD1), task(GOOD2)]))
    monkeypatch.setenv("QA_FAIL", failure)
    body = TASK_MOCKS + "\n$warnings = & {\n" + cleanup_block() + "\n} *>&1\n"
    body += save("@{events=@($script:events); warnings=@($warnings | ForEach-Object { [string]$_ })}")
    r = run(tmp_path, ["Remove-WinMacOSLeftoverWingetTasks"], body)
    assert any("WARN: Could not remove leftover" in w for w in r["warnings"]), r
    assert r["events"] == ([] if failure == "query" else [f"remove:{GOOD2}"])
