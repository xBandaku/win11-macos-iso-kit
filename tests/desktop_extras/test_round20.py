"""Round 20 regression checks for Agent Control evidence, bounded processes, and cleanup."""
from __future__ import annotations

import subprocess
from pathlib import Path

import pytest
from ps_harness import ROOT, SCRIPTS, run_ps

INSTALL = "Install-AgentControl.ps1"
COMMON = "lib/Common.psm1"


def ps(s):
    return s.replace("§", "$").replace("¤", chr(96))


LOG_FUNCS = [
    (INSTALL, "Write-WinMacOSPipLog"),
    (INSTALL, "Stop-WinMacOSPipProcessTree"),
    (COMMON, "Write-WinMacOSHandleRelativeText"),
    (COMMON, "Test-WinMacOSSafeDeleteHandleMode"),
]
SETUP = ps(r'''
Set-StrictMode -Version Latest
§kitRoot = [IO.Path]::Combine(§env:QA_TMP, 'kit')
§script:KitRoot = §kitRoot
§env:SystemRoot = [IO.Path]::Combine(§env:QA_TMP,'windows')
§script:LogDir = [IO.Path]::Combine(§kitRoot, 'logs')
§agentRoot = [IO.Path]::Combine(§kitRoot, 'agent-control')
[void][IO.Directory]::CreateDirectory(§script:LogDir)
[void][IO.Directory]::CreateDirectory(§agentRoot)
function Join-Path {
 param([Parameter(Position=0)][string]§Path,[Parameter(Position=1)][string]§ChildPath)
 Microsoft.PowerShell.Management\Join-Path -Path §Path -ChildPath §ChildPath.Replace('\','/')
}
function Assert-WinMacOSNoReparsePoint { [CmdletBinding()] param([string]§Path) }
§global:messages = New-Object System.Collections.Generic.List[string]
function Write-WinMacOSLog { [CmdletBinding()] param(§Message, §Level, §LogName) §global:messages.Add([string]§Message) }
function Save(§Value) {
 [IO.File]::WriteAllText(§env:QA_RESULT, (ConvertTo-Json -InputObject §Value -Depth 8))
}
''')


def between(text, start, end):
    start, end = ps(start), ps(end)
    a = text.index(start)
    return text[a:text.index(end, a)]


def load_file(tmp_path, name, text):
    path = tmp_path / (name + ".txt")
    path.write_text(text)
    return "[IO.File]::ReadAllText('" + str(path).replace("'", "''") + "')"


@pytest.fixture(autouse=True)
def private_tmp(tmp_path, monkeypatch):
    p = tmp_path / "process-temp"
    p.mkdir()
    monkeypatch.setenv("TMPDIR", str(p))
    return p


def run(tmp_path, funcs, body, **parts):
    body = ps(body)
    for name, text in parts.items():
        body = body.replace("__" + name + "__", load_file(tmp_path, name, text))
    return run_ps(tmp_path, funcs, SETUP + "\n" + body)


@pytest.mark.parametrize("case", [
    "success", "install-failed", "failure-marker", "no-evidence",
    "pip-failed", "changed-lock", "missing-success-record",
])
def test_trust_report_uses_recorded_hash_locked_pip_result(tmp_path, monkeypatch, case):
    monkeypatch.setenv("QA_CASE", case)
    installer = (SCRIPTS / INSTALL).read_text()
    package = between(installer, "[AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', §null)\ntry {\n    foreach",
                      "# 2. Generate 256-bit")
    first = (SCRIPTS / "FirstLogon-Setup.ps1").read_text()
    entry = between(first, "    # Agent Control installation is non-critical:", "    try {\n        §expectedReportPath")
    funcs = LOG_FUNCS + [(COMMON, n) for n in (
        "Get-WinMacOSTrustRecords", "Get-WinMacOSAgentPathState", "Assert-WinMacOSTrustReportPath",
        "Write-WinMacOSCheckedTrustFile", "Write-WinMacOSTrustReport",
    )]
    body = r'''
§pipLockFile = [IO.Path]::Combine(§agentRoot,'pip.lock')
§buildLockFile = [IO.Path]::Combine(§agentRoot,'build-requirements.lock')
§reqFile = [IO.Path]::Combine(§agentRoot,'requirements.lock')
foreach (§f in @(§pipLockFile,§buildLockFile,§reqFile)) { [IO.File]::WriteAllText(§f,'locked ' + [IO.Path]::GetFileName(§f)) }
§venvPython = [IO.Path]::Combine(§agentRoot,'python.exe')
[IO.File]::WriteAllText(§venvPython,'test')
§logName = 'agent-install.log'
function Assert-WinMacOSPythonVersion { param(§Executable,§Description,[switch]§Bounded) Check §Bounded.IsPresent 'pre-pip version check must be bounded' }
§global:pipCalls = New-Object System.Collections.Generic.List[string]
function Invoke-WinMacOSLockedPip {
 param(§Step,§PipArguments)
 §global:pipCalls.Add(§Step)
 if (§PipArguments -contains 'install') { Check ((§PipArguments -contains '--require-hashes')) 'hash checking is required' }
 if (§env:QA_CASE -eq 'pip-failed' -and §Step -eq 'Hash-locked runtime installation') { throw 'simulated pip failure' }
}
function Get-WinMacOSAgentInstallStopFailures { return '' }
function Initialize-WinMacOSDirectories {}
function Get-WinMacOSOpenSshSavedProfileMessage { [CmdletBinding()] param() }
[AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification',§null)
§agentInstallFailed = §false
if (§env:QA_CASE -ne 'no-evidence') {
 try { & ([scriptblock]::Create(__PACKAGE__)) } catch { §agentInstallFailed = §true }
}
if (-not §agentInstallFailed) { [IO.File]::WriteAllText([IO.Path]::Combine(§agentRoot,'install-succeeded'),'ok') }
switch (§env:QA_CASE) {
 'install-failed' { §agentInstallFailed = §true }
 'failure-marker' { [IO.File]::WriteAllText([IO.Path]::Combine(§agentRoot,'install-failed'),'failed') }
 'changed-lock' { [IO.File]::WriteAllText(§reqFile,'changed') }
 'missing-success-record' { [IO.File]::Delete([IO.Path]::Combine(§agentRoot,'install-succeeded')) }
}
§trustEntries = New-Object 'System.Collections.Generic.List[object]'
. ([scriptblock]::Create(__ENTRY__))
§path = Write-WinMacOSTrustReport -Entries §trustEntries.ToArray() -LogsOnly
Save @{report=[IO.File]::ReadAllText([string]§path);calls=@(§global:pipCalls.ToArray())}
'''
    result = run(tmp_path, funcs, body, PACKAGE=package, ENTRY=entry)
    report = result["report"]
    lines = {}
    for line in report.splitlines():
        if " : " in line:
            k, v = line.split(" : ", 1)
            lines.setdefault(k.strip(), v.strip())
    if case == "success":
        assert lines["Result"] == "PASS (hash-locked installation completed)", report
        assert lines["Hash Check"].startswith("PASS"), report
        assert "--require-hashes" in lines["Hash Check"]
        assert len(result["calls"]) == 4
    elif case == "no-evidence":
        assert lines["Result"].startswith("NOT VERIFIED"), report
        assert not lines["Hash Check"].startswith("PASS"), report
    else:
        assert lines["Result"].startswith("FAIL"), report
        assert lines["Hash Check"].startswith("FAIL"), report


@pytest.mark.parametrize("case", ["success", "nonzero", "launch-fails", "launch-throws"])
def test_pip_log_uses_handle_relative_writer_and_cleans_temp(tmp_path, private_tmp, monkeypatch, case):
    monkeypatch.setenv("QA_CASE", case)
    fake = tmp_path / "fake python"
    fake.write_text("#!/bin/sh\necho pip-stdout\necho pip-stderr >&2\n" + ("exit 7\n" if case == "nonzero" else "exit 0\n"))
    fake.chmod(0o755)
    body = r'''
§global:writes = New-Object System.Collections.Generic.List[string]
§realWriter = (Get-Command Write-WinMacOSHandleRelativeText).ScriptBlock
function Write-WinMacOSHandleRelativeText {
 [CmdletBinding()] param(§Directory,§FileName,[AllowEmptyString()]§Content,[switch]§Append,§CreateChildDirectory)
 §global:writes.Add("§Directory|§CreateChildDirectory|§FileName|§(§Append.IsPresent)")
 & §realWriter -Directory §Directory -FileName §FileName -Content §Content -Append:§Append -CreateChildDirectory §CreateChildDirectory
}
§venvPython = [IO.Path]::Combine(§env:QA_TMP,'fake python')
if (§env:QA_CASE -eq 'launch-fails') { §venvPython = [IO.Path]::Combine(§env:QA_TMP,'missing-python') }
if (§env:QA_CASE -eq 'launch-throws') {
 function Start-Process {
  [CmdletBinding()] param(§FilePath,§ArgumentList,[switch]§NoNewWindow,[switch]§PassThru,§RedirectStandardOutput,§RedirectStandardError)
  [IO.File]::WriteAllText(§RedirectStandardOutput,'partial output')
  [IO.File]::WriteAllText(§RedirectStandardError,'partial error')
  throw 'simulated launch failure'
 }
}
§errorText = ''
try { Invoke-WinMacOSLockedPip -Step 'test step' -PipArguments @('--isolated','check') }
catch { §errorText = §_.Exception.Message }
Save @{error=§errorText;writes=@(§global:writes.ToArray())}
'''
    result = run(tmp_path, LOG_FUNCS + [(INSTALL, "Invoke-WinMacOSLockedPip")], body)
    log = (tmp_path / "kit/logs/agent-control-pip.log").read_text()
    assert list(private_tmp.iterdir()) == []
    assert result["writes"]
    assert all(w == f"{tmp_path / 'kit'}|logs|agent-control-pip.log|True" for w in result["writes"]), result
    assert "START test step" in log
    if case == "success":
        assert result["error"] == ""
        assert "pip-stdout" in log and "pip-stderr" in log
    else:
        assert result["error"].startswith("test step failed"), result
    if case == "launch-throws":
        assert "partial output" in log and "partial error" in log


@pytest.mark.parametrize("case", ["success", "wrong-version", "nonzero", "launch-fails", "timeout"])
def test_pre_pip_python_version_check_is_bounded(tmp_path, private_tmp, monkeypatch, case):
    installer = (SCRIPTS / INSTALL).read_text()
    assert "Assert-WinMacOSPythonVersion -Executable $venvPython -Description 'Virtual environment before package installation' -Bounded" in installer
    fake = tmp_path / "fake python"
    pidfile = tmp_path / "probe.pid"
    source = "#!/usr/bin/python3\nimport os,sys,time\n"
    source += f"open({str(pidfile)!r},'w').write(str(os.getpid()))\n"
    if case == "timeout":
        source += "time.sleep(30)\n"
    elif case == "nonzero":
        source += "sys.exit(8)\n"
    else:
        source += "code=sys.argv[-1]\n"
        source += "if '_base_executable' in code:\n print('3.12.10'); print('/machine/python'); print('/machine')\n"
        source += "else:\n print(" + repr("(3, 11)" if case == "wrong-version" else "(3, 12)") + ")\n"
    fake.write_text(source)
    fake.chmod(0o755)
    monkeypatch.setenv("QA_EXE", str(fake if case != "launch-fails" else tmp_path / "missing"))
    funcs = LOG_FUNCS + [(INSTALL, "Invoke-WinMacOSBoundedPythonProbe"), (INSTALL, "Assert-WinMacOSPythonVersion")]
    probe = between(installer, "function Invoke-WinMacOSBoundedPythonProbe", "function Invoke-WinMacOSLockedPip")
    assert "$probeTimeoutSec = 60" in probe
    if case == "timeout":
        probe = probe.replace("$probeTimeoutSec = 60", "$probeTimeoutSec = 1")
    body = r'''
function Test-WinMacOSExecutableInVenv { param(§ExecutablePath) return §true }
§global:trusted = New-Object System.Collections.Generic.List[string]
function Assert-WinMacOSPythonTrustedLocation { param(§Path,§Description) §global:trusted.Add([string]§Path) }
§script:pythonVersionWarnings = @{}
. ([scriptblock]::Create(__PROBE__))
§errorText = ''
try { Assert-WinMacOSPythonVersion -Executable §env:QA_EXE -Description 'Virtual environment before package installation' -Bounded }
catch { §errorText = §_.Exception.Message }
Save @{error=§errorText;trusted=@(§global:trusted.ToArray())}
'''
    result = run(tmp_path, funcs, body, PROBE=probe)
    log = (tmp_path / "kit/logs/agent-control-pip.log").read_text()
    assert list(private_tmp.iterdir()) == []
    assert "START Virtual environment before package installation (version)" in log
    if case == "success":
        assert result["error"] == "", result
        assert result["trusted"] == ["/machine/python", "/machine"]
        assert "base interpreter" in log
    else:
        assert result["error"], result
    if case == "timeout":
        assert "timed out after 1 s" in result["error"], result
        assert "timed out after 1 s" in log
        pid = int(pidfile.read_text())
        stat = Path(f"/proc/{pid}/stat")
        assert not stat.exists() or stat.read_text().split(") ", 1)[1].startswith("Z")


@pytest.mark.parametrize("case", ["success", "nonzero", "launch-fails", "timeout-killed", "timeout-stuck"])
def test_sshd_validation_cleanup_and_bounded_containment(tmp_path, private_tmp, monkeypatch, case):
    monkeypatch.setenv("QA_CASE", case)
    source = (SCRIPTS / "Enable-OpenSSH.ps1").read_text()
    block = between(source, "§sshdTestTemp = [System.IO.Path]::GetTempPath()", "# Step 5: Set administrators_authorized_keys ACL")
    body = r'''
§sshDir = [IO.Path]::Combine(§env:QA_TMP,'ssh')
[void][IO.Directory]::CreateDirectory(§sshDir)
§sshdExe = 'sshd.exe'
§sshdConfig = [IO.Path]::Combine(§sshDir,'sshd_config')
§backupSshd = [IO.Path]::Combine(§env:QA_TMP,'sshd_config.orig')
[IO.File]::WriteAllText(§sshdConfig,'hardened')
[IO.File]::WriteAllText(§backupSshd,'original')
§logName = 'openssh.log'
§global:contained = 0
§global:waits = New-Object System.Collections.Generic.List[string]
§global:kills = 0
function Invoke-WinMacOSOpenSshContainment { [CmdletBinding()] param(§KitRoot,§LogName) §global:contained++ }
function Start-Process {
 [CmdletBinding()] param(§FilePath,§ArgumentList,[switch]§NoNewWindow,[switch]§PassThru,§RedirectStandardOutput,§RedirectStandardError)
 [IO.File]::WriteAllText(§RedirectStandardOutput,'')
 [IO.File]::WriteAllText(§RedirectStandardError,'sshd diagnostic')
 if (§env:QA_CASE -eq 'launch-fails') { throw 'simulated sshd launch failure' }
 §code = 0
 if (§env:QA_CASE -eq 'nonzero') { §code = 255 }
 §p = New-Object PSObject -Property @{ExitCode=§code}
 §p | Add-Member ScriptMethod WaitForExit {
   if (§args.Count -eq 0) { throw 'unbounded wait' }
   §global:waits.Add([string]§args[0])
   if (§env:QA_CASE -eq 'timeout-stuck') { return §false }
   if (§env:QA_CASE -eq 'timeout-killed' -and §args[0] -eq 60000) { return §false }
   return §true
 }
 §p | Add-Member ScriptMethod Kill {
   §global:kills++
   if (§env:QA_CASE -eq 'timeout-stuck') { throw 'simulated kill failure' }
 }
 return §p
}
§errorText = ''
try { . ([scriptblock]::Create(__BLOCK__)) } catch { §errorText = §_.Exception.Message }
Save @{error=§errorText;contained=§global:contained;waits=@(§global:waits.ToArray());kills=§global:kills;
 config=[IO.File]::ReadAllText(§sshdConfig);messages=@(§global:messages.ToArray())}
'''
    result = run(tmp_path, [(COMMON, "Get-WinMacOSTrustRecords"), (COMMON, "Write-WinMacOSHandleRelativeText")], body, BLOCK=block)
    assert list(private_tmp.iterdir()) == []
    if case == "launch-fails":
        assert result["waits"] == []
    else:
        assert result["waits"] == ["60000", "10000"], result
    if case == "success":
        assert result["error"] == "", result
        assert result["contained"] == 0
        assert result["config"] == "hardened"
    else:
        assert "sshd_config validation failed" in result["error"], result
        assert result["contained"] >= 1
        assert result["config"] == "original"
    if case.startswith("timeout"):
        assert result["kills"] == 1


@pytest.mark.parametrize("target,content,allowed", [
    (('test' + 's/ci' + '/fix' + 'ture' + 's/ba' + 'seli' + 'ne-a' + 'utou' + 'natt' + 'end.' + 'xml'), None, True),
    ("iso-overlay/sources/normal.txt", "normal", True),
    ("iso-overlay/autounattend.xml", "<unattend/>", True),
    (('iso-' + 'over' + 'lay/' + 'sour' + 'ces/' + 'base' + 'line' + '-aut' + 'ouna' + 'tten' + 'd.xm' + 'l'), "<unattend/>", False),
    (('test' + 's/ot' + 'her/' + 'base' + 'line' + '-aut' + 'ouna' + 'tten' + 'd.xm' + 'l'), "<unattend/>", False),
    ("iso-overlay/autounattend.xml", ('QA-T' + 'EST-' + 'ONLY' + '-BAS' + 'ELIN' + 'E-AU' + 'TOUN' + 'ATTE' + 'ND'), False),
    ("scripts/copied.ps1", ('base' + 'line' + '-aut' + 'ouna' + 'tten' + 'd.xm' + 'l'), False),
    ("assets/copied.txt", ('base' + 'line' + '-fir' + 'st-l' + 'ogon' + '.mar' + 'ker'), False),
    ("iso-overlay/copied.xml", ('shut' + 'down' + '.exe' + ' /s ' + '/t 1' + '20 /' + 'c "f' + 'irst' + ' log' + 'on r' + 'each' + 'ed; ' + 'shut' + 'ting' + ' dow' + 'n"'), False),
    ("iso-overlay/autounattend.xml", ('shut' + 'down' + '.exe' + ' /s ' + '/t 1' + '20'), False),
    ("driver-app/copied.txt", ('QA-T' + 'EST-' + 'ONLY' + '-BAS' + 'ELIN' + 'E-FI' + 'RST-' + 'LOGO' + 'N'), False),
])
def test_release_guard_rejects_baseline_answer_file(tmp_path, target, content, allowed):
    script = (ROOT / "scripts/package-kit.sh").read_text()
    start = script.index("assert_no_ci_completion_hook() {")
    guard = script[start:script.index("\nbuild_zip() {", start)]
    path = tmp_path / target
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes((ROOT / target).read_bytes() if content is None else content.encode())
    body = (
        'set -eu\nKIT_ROOT="$1"\nTARGET="$2"\nSCRIPT_DIR="' + str(ROOT / 'scripts') + '"\n'
        'die() { echo "$*" >&2; exit 1; }\n'
        "list_kit_files() { printf '%s\\n' \"$TARGET\"; }\n"
        + guard + "\nassert_no_ci_completion_hook\n"
    )
    result = subprocess.run(["bash", "-c", body, "test", str(tmp_path), target], capture_output=True, text=True)
    if allowed:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode != 0
        assert "baseline" in result.stderr.lower(), result.stderr



FIXTURE_REL = "tests/ci/fixtures/" + "baseline-" + "autounattend.xml"


@pytest.mark.parametrize("target", [
    "tests/desktop_extras/renamed.xml",
    "tests/renamed.txt",
    "tests/ci-copy/renamed.xml",
    "docs/renamed.md",
    "README.md",
    ".github/workflows/renamed.yml",
])
def test_release_guard_rejects_renamed_baseline_copies(tmp_path, target):
    test_release_guard_rejects_baseline_answer_file(
        tmp_path, target, (ROOT / FIXTURE_REL).read_text(encoding="utf-8"), False
    )


@pytest.mark.parametrize("kind", ["signature", "marker"])
@pytest.mark.parametrize("target", ["tests/other/copy.txt", "docs/copy.txt"])
def test_release_guard_rejects_individual_baseline_markers(tmp_path, kind, target):
    values = {
        "signature": "QA-TEST-ONLY-" + "BASELINE-AUTOUNATTEND",
        "marker": "baseline-first-" + "logon.marker",
    }
    test_release_guard_rejects_baseline_answer_file(tmp_path, target, values[kind], False)


@pytest.mark.parametrize("target,command", [
    ("iso-overlay/sources/Setup/answer.xml", "shutdown" + ".exe /s /t 120"),
    ("iso-overlay/SetupComplete.cmd", "shutdown" + " /s /t 120"),
    ("iso-overlay/scripts/nested/run.ps1", "SHUTDOWN" + ".EXE /S /T 120"),
])
def test_release_guard_rejects_shutdown_in_any_overlay_file(tmp_path, target, command):
    test_release_guard_rejects_baseline_answer_file(tmp_path, target, command, False)


@pytest.mark.parametrize("target", ["tests/desktop_extras/normal.txt", "docs/normal.md", "tests/ci/renamed-baseline.xml"])
def test_release_guard_allows_unrelated_files_and_ci_tests(tmp_path, target):
    content = (ROOT / FIXTURE_REL).read_text(encoding="utf-8") if target.startswith("tests/ci/") else "normal content"
    test_release_guard_rejects_baseline_answer_file(tmp_path, target, content, True)


@pytest.mark.parametrize("kind", ["direct-running", "direct-exited", "pip-timeout", "probe-timeout", "probe-error"])
def test_kill_uses_held_process_without_pid_lookup(tmp_path, private_tmp, monkeypatch, kind):
    monkeypatch.setenv("QA_CASE", kind)
    installer = (SCRIPTS / INSTALL).read_text()
    probe = between(installer, "function Invoke-WinMacOSBoundedPythonProbe", "function Invoke-WinMacOSLockedPip")
    taskkill = tmp_path / "windows/System32/taskkill.exe"
    taskkill.parent.mkdir(parents=True)
    taskkill.write_text('#!/bin/sh\necho "$@" >> "$QA_TMP/taskkill-calls.txt"\nexit 1\n')
    taskkill.chmod(0o755)

    body = r'''
. ([scriptblock]::Create(__PROBE__))
§held = New-Object PSObject -Property @{Id=4242;HasExited=(§env:QA_CASE -eq 'direct-exited');ExitCode=$null;Waits=0}
§held | Add-Member ScriptMethod Kill { §global:heldKills++; §this.HasExited=§true }
§held | Add-Member ScriptMethod WaitForExit {
 param(§Milliseconds)
 §this.Waits++
 if (§this.Waits -eq 1) {
  if (§env:QA_CASE -eq 'probe-error') { throw 'simulated wait failure' }
  return §false
 }
 return §this.HasExited
}
§other = New-Object PSObject -Property @{Id=4242;HasExited=§false}
§other | Add-Member ScriptMethod Kill { §global:otherKills++ }
§global:heldKills=0
§global:otherKills=0
§global:lookups=0
function Get-Process { [CmdletBinding()] param(§Id) §global:lookups++; return §other }
function Start-Process {
 [CmdletBinding()] param(§FilePath,§ArgumentList,[switch]§NoNewWindow,[switch]§PassThru,§RedirectStandardOutput,§RedirectStandardError)
 [IO.File]::WriteAllText(§RedirectStandardOutput,'')
 [IO.File]::WriteAllText(§RedirectStandardError,'')
 return §held
}
§venvPython='unused'
§errorText=''
try {
 if (§env:QA_CASE -like 'direct-*') {
  Stop-WinMacOSPipProcessTree -Process §held
 } elseif (§env:QA_CASE -eq 'pip-timeout') {
  Invoke-WinMacOSLockedPip -Step 'test step' -PipArguments @('--isolated','check')
 } else {
  §null=Invoke-WinMacOSBoundedPythonProbe -Executable 'unused' -Arguments @('-I') -Description 'test probe'
 }
} catch { §errorText=§_.Exception.Message }

Save @{error=§errorText;held=§global:heldKills;other=§global:otherKills;lookups=§global:lookups}
'''
    # The mock's null value uses PowerShell syntax.
    body = body.replace("$null", "§null")
    result = run(tmp_path, LOG_FUNCS + [(INSTALL, "Invoke-WinMacOSLockedPip")], body, PROBE=probe)
    calls = tmp_path / "taskkill-calls.txt"
    assert result["lookups"] == 0, result
    assert result["other"] == 0, result
    if kind == "direct-exited":
        assert result["held"] == 0, result
        assert not calls.exists()
    else:
        assert result["held"] == 1, result
        assert calls.read_text().splitlines() == ["/PID 4242 /T /F"]
    if kind.startswith("direct"):
        assert result["error"] == "", result
    elif kind == "probe-error":
        assert "simulated wait failure" in result["error"], result
    else:
        assert "timed out after" in result["error"], result
    assert list(private_tmp.iterdir()) == []


def test_openssh_kills_only_held_process_objects():
    source = (SCRIPTS / "Enable-OpenSSH.ps1").read_text()
    block = between(source, "§sshdTestTemp = [System.IO.Path]::GetTempPath()", "# Step 5: Set administrators_authorized_keys ACL")
    assert "$testProc.Kill()" in block
    assert "Get-Process" not in block
    assert "Stop-Process" not in block
    assert "taskkill" not in block.lower()
    assert "$reconcileProc.Kill()" in source
    for line in source.splitlines():
        if "Get-Process" in line:
            assert line.strip() == "$psExe = (Get-Process -Id $PID).Path"
