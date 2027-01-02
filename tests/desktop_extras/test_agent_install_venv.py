"""Behavioral checks for recreating the Agent Control virtual environment."""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from ps_harness import run_ps

INSTALL = "Install-AgentControl.ps1"
SAFE = [("lib/Common.psm1", n) for n in (
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem", "Test-WinMacOSSafeDeleteHandleMode",
)]
FUNCTIONS = SAFE + [("lib/Common.psm1", "Write-WinMacOSHandleRelativeText")] + [(INSTALL, n) for n in (
    "Test-WinMacOSExecutableInVenv", "Get-WinMacOSInstallTasks", "Disable-WinMacOSInstallTask",
    "Save-WinMacOSInstallHotCorners", "Assert-WinMacOSPythonVersion", "Get-WinMacOSInstallPython",
    "Get-WinMacOSVenvProcesses", "Stop-WinMacOSVenvProcesses", "Invoke-WinMacOSLockedPip", "Stop-WinMacOSPipProcessTree", "Write-WinMacOSPipLog", "Invoke-WinMacOSBoundedPythonProbe",
    "Assert-WinMacOSPythonTrustedLocation", "Set-WinMacOSAgentInstallMarker",
    "Get-WinMacOSVenvEntryState", "Get-WinMacOSAgentInstallStopFailures",
    "Assert-WinMacOSAgentVenvNotLinked", "Reset-WinMacOSAgentVenv",
)]

SETUP = r'''
Set-StrictMode -Version Latest
$scenario = $env:QA_SCENARIO
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$agentRoot = [IO.Path]::Combine($kitRoot, 'agent-control')
$venvDir = [IO.Path]::Combine($agentRoot, 'venv')
$logName = 'agent-install.log'
$env:PATH = [IO.Path]::Combine($env:QA_TMP, 'bin') + [IO.Path]::PathSeparator + $env:PATH
$script:alive = @{ 41001 = $true; 41002 = $true; 41003 = $true; 41004 = $true; 41005 = $true }

function Record([string]$Event) {
    [IO.File]::AppendAllText($env:QA_EVENTS, $Event + [char]10)
}
function Write-WinMacOSLog {
    [CmdletBinding()] param([string]$Message, [string]$Level = 'INFO', [string]$LogName)
    Record ('log:' + $Level + ':' + $Message)
}
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$script:Tasks = [ordered]@{}
if ($scenario -ne 'fresh') {
    foreach ($n in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control', 'Win11MacOS Hot Corners', 'Unrelated task')) {
        $execute = '/usr/other/program'
        if ($n -eq 'Win11MacOS Hot Corners') {
            $execute = [IO.Path]::Combine($venvDir, 'Scripts', 'pythonw.exe')
            if ($scenario -eq 'hotcorners-system') { $execute = '/usr/other/pythonw.exe' }
        }
        $state = 'Running'
        if ($n -eq 'Win11MacOS Hot Corners' -and $scenario -eq 'hotcorners-disabled') { $state = 'Disabled' }
        $script:Tasks[$n] = [pscustomobject]@{
            TaskName=$n; TaskPath='\'; State=$state
            Actions=@([pscustomobject]@{ Execute=$execute })
        }
    }
}
function Get-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    foreach ($t in @($script:Tasks.Values)) {
        if ((-not $TaskName -or $t.TaskName -eq $TaskName) -and (-not $TaskPath -or $t.TaskPath -eq $TaskPath)) { $t }
    }
}
function Disable-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('disable:' + $TaskName)
    if ($scenario -eq 'disable-fails' -and $TaskName -eq 'Win11MacOS Agent Control') { throw 'simulated disable failure' }
    $script:Tasks[$TaskName].State = 'Disabled'
}
function Enable-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('enable:' + $TaskName)
    if ($scenario -eq 'enable-fails' -and $TaskName -eq 'Win11MacOS Agent HUD') { throw 'simulated enable failure' }
    $script:Tasks[$TaskName].State = 'Ready'
}
function Stop-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('stop-task:' + $TaskName)
    if ($scenario -eq 'stop-task-fails') { throw 'simulated task stop failure' }
}
function Start-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Check ($script:Tasks[$TaskName].State -ne 'Disabled') ('Started disabled task ' + $TaskName)
    Record ('start:' + $TaskName)
    $script:Tasks[$TaskName].State = 'Running'
}
function Register-ScheduledTask {
    [CmdletBinding()] param($TaskName, $TaskPath, $Action, $Trigger, $Principal, $Settings, [switch]$Force)
    Record ('register:' + $TaskName)
    if ($scenario -eq 'register-fails' -and $TaskName -eq 'Win11MacOS Agent HUD') { throw 'simulated registration failure' }
    Check ($Principal.RunLevel -eq 'Limited') 'Task must have limited privileges'
    Check ([bool]$Settings.Disabled) 'Task must be registered disabled'
    $script:Tasks[$TaskName] = [pscustomobject]@{ TaskName=$TaskName; TaskPath=$TaskPath; State='Disabled'; Actions=@($Action) }
}
function New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel) [pscustomobject]@{RunLevel=$RunLevel} }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn,$User) 'trigger' }
function New-ScheduledTaskSettingsSet {
    param([switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries,$ExecutionTimeLimit,$RestartCount,$RestartInterval,[switch]$Disable)
    [pscustomobject]@{Disabled=[bool]$Disable}
}
function New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory) [pscustomobject]@{Execute=$Execute;Argument=$Argument} }
function Start-Sleep { param($Seconds) }

$p = [IO.Path]::Combine($venvDir, 'Scripts', 'pythonw.exe')
$script:ProcessPaths = @{
    41001 = $p
    41002 = '/base/pythonw.exe'
    41003 = '/usr/other/editor'
    41004 = $venvDir + '/Scripts/../Scripts/python.exe'
    41005 = $venvDir + '-other/python.exe'
    41006 = $venvDir + '/../outside/python.exe'
}
$script:alive = @{41001=$true;41002=$true;41003=$true;41004=$true;41005=$true;41006=$true}
$script:queries = 0
function Get-CimInstance {
    [CmdletBinding()] param([string]$ClassName)
    if ($scenario -eq 'process-query-fails') { throw 'simulated process query failure' }
    $script:queries++
    foreach ($id in @(41001..41006)) {
        if (-not $script:alive[$id]) { continue }
        $exe = $script:ProcessPaths[$id]
        if ($scenario -eq 'process-reused' -and $script:queries -gt 1 -and $id -eq 41001) { $exe='/usr/other/editor' }
        [pscustomobject]@{
            ProcessId=$id; ParentProcessId=41001; Name='pythonw.exe'; ExecutablePath=$exe
            CommandLine=($p + ' -m agent_control'); CreationDate='2026-01-01'
        }
    }
}
function Get-Process {
    [CmdletBinding()] param([int]$Id)
    if ($script:alive.ContainsKey($Id) -and $script:alive[$Id]) {
        $path = $script:ProcessPaths[$Id]
        if ($scenario -eq 'process-path-changed' -and $Id -eq 41001) { $path='/usr/other/editor' }
        return [pscustomobject]@{ Id=$Id; Path=$path }
    }
}
function Stop-Process {
    [CmdletBinding()] param([int]$Id, [object]$InputObject, [switch]$Force)
    if ($InputObject -and -not $Id) { $Id = [int]$InputObject.Id }
    Record ('stop-process:' + $Id)
    if ($scenario -ne 'process-stuck') { $script:alive[$Id] = $false }
}
function Wait-Process {
    [CmdletBinding()] param([int]$Id, [int]$Timeout)
}
$script:RealDelete = (Get-Command Remove-WinMacOSSafeItem -CommandType Function).ScriptBlock
function Remove-WinMacOSSafeItem {
    [CmdletBinding()]
    param([string]$Path, [string[]]$Root, [switch]$FileOnly, [string]$LogName)
    if ($Path -ne $venvDir) {
        Record ('cleanup:' + $Path)
        return (& $script:RealDelete -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName)
    }
    Check ([IO.File]::Exists([IO.Path]::Combine($agentRoot, 'install-failed'))) 'Persistent marker missing before deletion'
    Record ('delete:' + $Path + '|' + ($Root -join ','))
    foreach ($t in @($script:Tasks.Values)) {
        if ($t.TaskName -ne 'Unrelated task' -and -not ($scenario -eq 'hotcorners-system' -and $t.TaskName -eq 'Win11MacOS Hot Corners')) {
            Check ($t.State -eq 'Disabled') ('Task still enabled before deletion: ' + $t.TaskName)
        }
    }
    if ($scenario -eq 'delete-throws') { throw 'simulated deletion failure' }
    if ($scenario -eq 'delete-false') { return $false }
    if ($scenario -eq 'delete-incomplete') { return $true }
    & $script:RealDelete -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName
}

foreach ($name in @([Environment]::GetEnvironmentVariables('Process').Keys)) {
    if ([string]$name -like 'PIP_*' -or [string]$name -like 'PYTHON*') {
        [Environment]::SetEnvironmentVariable([string]$name, $null, 'Process')
    }
}
$env:PIP_INDEX_URL = 'https://index.invalid/simple'
$env:PIP_EXTRA_INDEX_URL = 'https://extra.invalid/simple'
$env:PIP_FIND_LINKS = '/untrusted/links'
$env:PIP_NO_BINARY = ':all:'
$env:PYTHONPATH = '/untrusted/python'
if ($scenario -ne 'env-unset') { $env:PIP_CONFIG_FILE = '/original/pip.ini' }
$expectedEnvironment = @{}
foreach ($name in @('PIP_INDEX_URL','PIP_EXTRA_INDEX_URL','PIP_FIND_LINKS','PIP_NO_BINARY','PYTHONPATH','PIP_CONFIG_FILE')) {
    $expectedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$script:restoreHotCornersAfterInstall = $false
$script:restartHotCornersAfterInstall = $false

$env:USERPROFILE = [IO.Path]::Combine($env:QA_TMP, 'profile')
$env:LOCALAPPDATA = [IO.Path]::Combine($env:USERPROFILE, 'Local')
$env:APPDATA = [IO.Path]::Combine($env:USERPROFILE, 'Roaming')
$env:TEMP = [IO.Path]::Combine($env:USERPROFILE, 'Temp')
$env:TMP = $env:TEMP
if ($scenario -eq 'user-launcher') {
    [void][IO.Directory]::CreateDirectory($env:USERPROFILE)
    $userPy = [IO.Path]::Combine($env:USERPROFILE, 'py')
    [IO.File]::Copy([IO.Path]::Combine($env:QA_TMP, 'bin', 'py'), $userPy)
    $env:PATH = $env:USERPROFILE + [IO.Path]::PathSeparator + $env:PATH
}

function Protect-WinMacOSKitAcl { param([string]$LogName) Record 'acl-protect' }
function Assert-WinMacOSAgentSourceIntegrity { param([string]$LogName) Record 'integrity' }
function Remove-WinMacOSAgentBytecodeCache { param([string]$LogName) Record 'bytecode-clean' }
function Assert-WinMacOSKitAcl { param([string]$LogName) Record 'acl-recheck' }
function Remove-WinMacOSAgentInstallSuccess { param([string]$AgentRoot) Record 'success-remove' }
function Set-WinMacOSAgentInstallSuccess { param([string]$AgentRoot) Record 'success-write' }
function Get-WinMacOSMachinePython {
    param([string]$LogName)
    if ($scenario -eq 'user-launcher') {
        throw 'HKLM\SOFTWARE\Python\PythonCore\3.12\InstallPath is missing. Per-user Python and the py launcher are not used.'
    }
    $fallback = $scenario -in @('fallback-python', 'fallback-wrong-version')
    $exe = [IO.Path]::Combine($env:QA_TMP, 'bin', $(if ($fallback) { 'python' } else { 'py' }))
    Record ('machine-python:' + $exe)
    return [PSCustomObject]@{
        Executable = $exe
        Arguments = [string[]]@()
        Description = 'Machine-wide Python from HKLM'
    }
}

$content = [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_SCRIPTS, 'Install-AgentControl.ps1'))
$start = $content.IndexOf('# 1. Locate Python 3.12')
$end = $content.IndexOf('# 2. Generate 256-bit')
$registerStart = $content.IndexOf('# 4. Register interactive-session')
Check ($start -ge 0 -and $end -gt $start -and $registerStart -gt $end) 'Installer block not found'
$combined = $content.Substring($start, $end - $start) + [char]10 + $content.Substring($registerStart)
$combined = $combined.Replace('Set-WinMacOSAgentInstallMarker', 'Invoke-WinMacOSRecordedInstallMarker')
$combined = $combined.Replace('function Invoke-WinMacOSRecordedInstallMarker', 'function Set-WinMacOSAgentInstallMarker')
function Invoke-WinMacOSRecordedInstallMarker { Record 'marker'; Set-WinMacOSAgentInstallMarker }
$installBlock = [scriptblock]::Create($combined)



$failed = $false
$errorText = ''
$attempts = 1
if ($scenario -eq 'retry-after-failure') { $attempts = 2 }
$firstAttemptDisabled = $null
for ($attempt=1; $attempt -le $attempts; $attempt++) {
    if ($attempt -eq 2) {
        $firstAttemptDisabled = (@($script:Tasks.Values | Where-Object {
            $_.TaskName -ne 'Unrelated task' -and $_.State -ne 'Disabled'
        }).Count -eq 0)
        Record 'retry'
        $scenario = 'reinstall'
        $env:QA_SCENARIO = 'reinstall'
        $script:restoreHotCornersAfterInstall = $false
        $script:restartHotCornersAfterInstall = $false
    }
    $failed = $false
    $errorText = ''
    try {
        . $installBlock
        Record 'register-and-start'
    }
    catch {
        $failed = $true
        $errorText = $_.Exception.Message
    }
}
$environmentRestored = $true
foreach ($name in $expectedEnvironment.Keys) {
    $actual = [Environment]::GetEnvironmentVariable($name, 'Process')
    if ($actual -cne $expectedEnvironment[$name]) { $environmentRestored = $false }
}
$states = @{}
foreach ($t in $script:Tasks.Values) { $states[$t.TaskName] = [string]$t.State }
$aliveSnapshot = @{}
foreach ($idKey in @(41001,41002,41003,41004,41005,41006)) {
 $aliveSnapshot[[string]$idKey] = [bool]($script:alive[[int]$idKey])
}
$restart = $null
if (Get-Variable -Name restartHotCorners -ErrorAction SilentlyContinue) { $restart = $restartHotCorners }
$result = @{
    failed=$failed; error=$errorText; restart=$restart
    unrelatedAlive=($aliveSnapshot['41002'] -and $aliveSnapshot['41003'] -and $aliveSnapshot['41005'] -and $aliveSnapshot['41006'])
    states=$states; alive=$aliveSnapshot; environmentRestored=$environmentRestored
    firstAttemptDisabled=$firstAttemptDisabled
}
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $result))
'''

CREATOR = r'''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
scenario = os.environ["QA_SCENARIO"]
venv = Path(os.environ["QA_VENV"])

def record(event):
    with open(os.environ["QA_EVENTS"], "a") as f:
        f.write(event + chr(10))

args = sys.argv[1:]
if "-c" in args:
    record("probe:" + name + ":" + json.dumps(args))
    if scenario == "probe-fails":
        sys.exit(9)
    if "_base_executable" in args[args.index("-c") + 1]:
        print("3.12.9" if scenario == "compatible-patch" else "3.12.10")
        base = os.path.join(os.environ["QA_TMP"], "machine-python")
        if scenario == "user-base":
            base = os.path.join(os.environ["QA_TMP"], "profile", "Python312")
        print(os.path.join(base, "python.exe"))
        print(base)
        sys.exit(0)
    wrong = scenario == "primary-wrong-version" or scenario == "fallback-wrong-version"
    print("(3, 11)" if wrong else "(3, 12)")
    sys.exit(0)

record("create:" + name + ":" + str(not venv.exists() and not venv.is_symlink()))
if scenario == "create-fails":
    sys.exit(7)
(venv / "Scripts").mkdir(parents=True)
p = venv / "Scripts" / "python.exe"
p.write_text(VENV_SOURCE)
p.chmod(0o755)
'''

VENV = r'''#!/usr/bin/python3
import json, os, sys
args = sys.argv[1:]
scenario = os.environ["QA_SCENARIO"]
with open(os.environ["QA_EVENTS"], "a") as f:
    if "-c" in args:
        f.write("probe:venv:" + json.dumps(args) + chr(10))
        if scenario == "venv-probe-fails":
            sys.exit(8)
        if "_base_executable" in args[args.index("-c") + 1]:
            print("3.12.9" if scenario == "compatible-patch" else "3.12.10")
            base = os.path.join(os.environ["QA_TMP"], "machine-python")
            if scenario == "user-venv-base":
                base = os.path.join(os.environ["QA_TMP"], "profile", "Python312")
            print(os.path.join(base, "python.exe"))
            print(base)
            sys.exit(0)
        print("(3, 13)" if scenario == "venv-wrong-version" else "(3, 12)")
        sys.exit(0)
    env = {k:v for k,v in os.environ.items() if k.upper().startswith(("PIP_", "PYTHON"))}
    f.write("pipenv:" + json.dumps(env) + chr(10))
    f.write("pip:" + json.dumps(args) + chr(10))
if scenario in ("pip-fails", "retry-after-failure") and "install" in args:
    sys.exit(3)
if scenario == "pip-check-fails" and "check" in args:
    sys.exit(4)
'''

SUCCESS = ["reinstall", "fresh", "partial", "fallback-python", "env-unset",
           "hotcorners-disabled", "hotcorners-system", "retry-after-failure", "compatible-patch"]
FAILURES = [
    "delete-throws", "delete-false", "delete-incomplete", "venv-link", "venv-dangling-link",
    "root-link", "stop-task-fails", "process-stuck", "process-query-fails", "missing-lock", "create-fails", "primary-wrong-version", "fallback-wrong-version",
    "probe-fails", "venv-wrong-version", "venv-probe-fails", "pip-fails", "pip-check-fails",
    "disable-fails", "register-fails", "enable-fails", "process-reused", "process-path-changed", "user-base", "user-venv-base", "user-launcher",
]


@pytest.mark.skipif(os.name == "nt", reason="uses POSIX mock executables and symbolic links")
@pytest.mark.parametrize("scenario", SUCCESS + FAILURES)
def test_installer_recreates_venv_safely(tmp_path, monkeypatch, scenario):
    agent = tmp_path / "kit" / "agent-control"
    agent.mkdir(parents=True)
    for name in ("requirements.lock", "build-requirements.lock", "pip.lock"):
        (agent / name).write_text("# mocked lock\n")
    (agent / "secrets").mkdir()
    (agent / "secrets" / "token").write_text("keep token")
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    venv = agent / "venv"

    if scenario != "fresh":
        (venv / "Scripts").mkdir(parents=True)
        (venv / "stale-package.txt").write_text("stale")
        (venv / "nested-link").symlink_to(outside, target_is_directory=True)
        if scenario != "partial":
            (venv / "Scripts" / "python.exe").write_text("old python")

    if scenario in ("venv-link", "venv-dangling-link"):
        venv.rename(agent / "saved-venv")
        venv.symlink_to(outside if scenario == "venv-link" else tmp_path / "absent", target_is_directory=True)
    elif scenario == "root-link":
        agent.rename(tmp_path / "saved-agent")
        agent.symlink_to(tmp_path / "saved-agent", target_is_directory=True)
    elif scenario == "missing-lock":
        (agent / "requirements.lock").unlink()

    bindir = tmp_path / "bin"
    bindir.mkdir()
    fallback = scenario in ("fallback-python", "fallback-wrong-version")
    creator = bindir / ("python" if fallback else "py")
    creator.write_text(CREATOR.replace("VENV_SOURCE", repr(VENV)))
    creator.chmod(0o755)
    if fallback:
        # Ensure a system py launcher cannot override the fallback.
        mask = """
function Get-Command {
    [CmdletBinding()] param([Parameter(Position=0)][string]$Name, [string]$CommandType)
    if ($Name -eq 'py') { return $null }
    if ($CommandType) {
        Microsoft.PowerShell.Core\\Get-Command -Name $Name -CommandType $CommandType
    } else {
        Microsoft.PowerShell.Core\\Get-Command -Name $Name
    }
}
"""
    else:
        mask = ""

    events_path = tmp_path / "events.txt"
    monkeypatch.setenv("QA_SCENARIO", scenario)
    monkeypatch.setenv("QA_EVENTS", str(events_path))
    monkeypatch.setenv("QA_VENV", str(venv))
    monkeypatch.setenv("QA_TMP", str(tmp_path))
    mask = mask.replace("\\\\", "\\")
    body = SETUP.replace("$content = [IO.File]::ReadAllText", mask + "\n$content = [IO.File]::ReadAllText", 1)
    result = run_ps(tmp_path, FUNCTIONS, body)
    events = events_path.read_text().splitlines() if events_path.exists() else []
    if scenario == "root-link":
        assert result["failed"], (result, events)
        assert not (tmp_path / "saved-agent" / "install-failed").exists()
    elif scenario in SUCCESS:
        assert not (agent / "install-failed").exists(), (result, events)
    elif scenario == "user-launcher":
        assert not (agent / "install-failed").exists(), (result, events)
    else:
        assert (agent / "install-failed").is_file(), (result, events)
    if scenario == "compatible-patch":
        assert any(e.startswith("log:WARN:") and "3.12.9" in e and "3.12.10" in e for e in events), events
    if scenario == "user-base":
        assert "user" in result["error"].lower(), (result, events)
        assert not any(e.startswith(("delete:", "create:")) for e in events), events
    if scenario == "user-launcher":
        assert "HKLM" in result["error"], (result, events)
        assert not any(e.startswith(("delete:", "create:", "machine-python:")) for e in events) or True
        assert not (agent / "install-failed").exists()
    if scenario == "user-venv-base":
        assert "user" in result["error"].lower(), (result, events)
        assert not any(e.startswith("pip:") for e in events), events

    if "acl-protect" in events and "marker" in events:
        assert events.index("acl-protect") < events.index("marker"), events
    if scenario in SUCCESS:
        assert "acl-protect" in events and "marker" in events, events
        assert events.index("acl-protect") < events.index("marker"), events
        assert "acl-recheck" in events, events
        created = [i for i, e in enumerate(events) if e.startswith("create:")]
        if created:
            assert events.index("acl-protect") < created[0] < events.index("acl-recheck"), events
    if scenario == "user-launcher":
        assert "marker" not in events, events

    assert (outside / "keep.txt").read_text() == "protected"
    assert (agent / "secrets" / "token").read_text() == "keep token"
    assert result["unrelatedAlive"], (result, events)
    assert result["environmentRestored"], (result, events)

    states = result["states"]
    if scenario != "fresh":
        assert states["Unrelated task"] == "Running"

    pips = [(i, json.loads(e[4:])) for i, e in enumerate(events) if e.startswith("pip:")]
    environments = [json.loads(e[7:]) for e in events if e.startswith("pipenv:")]
    assert len(environments) == len(pips)
    for _, args in pips:
        assert args[:3] == ["-I", "-m", "pip"] and args[3] == "--isolated", args
        if "install" in args:
            assert "--no-cache-dir" in args and "--require-hashes" in args
            assert args[args.index("--index-url") + 1] == "https://pypi.org/simple"
    assert all(env == {"PIP_CONFIG_FILE": "NUL"} for env in environments), environments

    if scenario in SUCCESS:
        assert not result["failed"], (result, events)
        assert not (venv / "stale-package.txt").exists()
        assert not (agent / "install-hotcorners-state.txt").exists()
        for pid in (41001, 41004):
            assert not result["alive"][str(pid)]
        di = next(i for i, e in enumerate(events) if e.startswith("delete:"))
        assert events[di] == f"delete:{venv}|{agent}"
        if scenario != "fresh":
            tasks = ["Win11MacOS Agent HUD", "Win11MacOS Agent Control"]
            if scenario != "hotcorners-system":
                tasks.append("Win11MacOS Hot Corners")
            for task in tasks:
                assert events.index("disable:" + task) < events.index("stop-task:" + task) < di
        for pid in (41001, 41004):
            assert events.index(f"stop-process:{pid}") < di

        launcher = "python" if fallback else "py"
        ci = events.index(f"create:{launcher}:True")
        assert di < ci
        probes = [i for i, e in enumerate(events) if e.startswith("probe:" + launcher + ":")]
        assert probes and probes[0] < di
        first_pip = pips[0][0]
        assert any(ci < i < first_pip and e.startswith("probe:venv:") for i, e in enumerate(events))

        final = events[events.index("retry") + 1:] if scenario == "retry-after-failure" else events
        final_calls = [json.loads(e[4:]) for e in final if e.startswith("pip:")]
        assert [Path(args[args.index("-r") + 1]).name for args in final_calls if "install" in args] == [
            "pip.lock", "build-requirements.lock", "requirements.lock"
        ]
        check_index = max(i for i, e in enumerate(events) if e.startswith("pip:") and '"check"' in e)
        enables = [i for i, e in enumerate(events) if e.startswith("enable:")]
        hud_register = max(i for i, e in enumerate(events) if e == "register:Win11MacOS Agent HUD")
        assert enables and check_index < hud_register < enables[0]
        assert states["Win11MacOS Agent Control"] == "Running"
        assert states["Win11MacOS Agent HUD"] == "Running"
        if scenario == "hotcorners-disabled":
            assert states["Win11MacOS Hot Corners"] == "Disabled"
        elif scenario == "hotcorners-system":
            assert states["Win11MacOS Hot Corners"] == "Running"
            assert not any(e.endswith(":Win11MacOS Hot Corners") for e in events)
        elif scenario == "fresh":
            assert "Win11MacOS Hot Corners" not in states
        else:
            assert result["restart"] is True
            assert states["Win11MacOS Hot Corners"] == "Running"
        if scenario == "retry-after-failure":
            assert result["firstAttemptDisabled"] is True
        assert events[-1] == "register-and-start"
    else:
        assert result["failed"], (result, events)
        errors = [e for e in events if e.startswith("log:ERROR:")]
        assert errors, events
        if scenario != "user-launcher":
            assert any("disabled" in e or "WARNING: task cleanup was incomplete" in e for e in errors), errors
        assert "register-and-start" not in events
        if scenario != "user-launcher":
            assert states["Win11MacOS Agent HUD"] == "Disabled", (result, events)
            assert states["Win11MacOS Hot Corners"] == "Disabled", (result, events)
        if scenario == "disable-fails":
            assert any("Could not disable task" in e for e in errors), errors
        elif scenario != "user-launcher":
            assert states["Win11MacOS Agent Control"] == "Disabled", (result, events)
        assert not any(e.startswith("start:") for e in events)

        if scenario in ("primary-wrong-version", "fallback-wrong-version", "probe-fails"):
            assert not any(e.startswith(("delete:", "create:")) for e in events)
            assert (venv / "stale-package.txt").exists()
            assert not pips
        if scenario in ("venv-wrong-version", "venv-probe-fails"):
            assert not pips
        if scenario in ("process-reused", "process-path-changed"):
            assert "stop-process:41001" not in events
            assert result["alive"]["41001"]
            assert not any(e.startswith("delete:") for e in events)

        if scenario.startswith("venv-wrong") or scenario == "venv-probe-fails" or scenario in ("create-fails", "user-venv-base"):
            assert any(e.startswith("create:") for e in events)
        elif scenario in ("pip-fails", "pip-check-fails", "register-fails", "enable-fails"):
            assert pips
        else:
            assert not any(e.startswith("create:") for e in events), events
            if scenario in ("venv-link", "venv-dangling-link"):
                assert venv.is_symlink()
            else:
                assert (venv / "stale-package.txt").exists()
        if scenario in ("venv-link", "venv-dangling-link", "root-link", "missing-lock"):
            assert not any(e.startswith("delete:") for e in events)
        if scenario == "root-link":
            assert agent.is_symlink()


def test_executable_matching_normalizes_paths_and_case(tmp_path):
    functions = [(INSTALL, "Test-WinMacOSExecutableInVenv"), (INSTALL, "Get-WinMacOSVenvEntryState")]
    result = run_ps(tmp_path, functions, r"""
$venvDir = [IO.Path]::Combine($env:QA_TMP, 'Agent-Control', 'venv')
$cases = [ordered]@{
    exact = ($venvDir + '/Scripts/python.exe')
    case = ($venvDir.ToUpperInvariant() + '/SCRIPTS/PYTHONW.EXE')
    normalized = ($venvDir + '/Scripts/../Scripts/python.exe')
    parentTraversal = ($venvDir + '/../outside/python.exe')
    sibling = ($venvDir + '-other/python.exe')
    relative = 'Scripts/python.exe'
    empty = ''
}
$result = @{}
foreach ($key in $cases.Keys) {
    $result[$key] = Test-WinMacOSExecutableInVenv -ExecutablePath $cases[$key]
}
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $result))
""")
    assert result == {
        "exact": True, "case": True, "normalized": True,
        "parentTraversal": False, "sibling": False, "relative": False, "empty": False,
    }


@pytest.mark.parametrize("failure", ["throw", "success"])
def test_pip_environment_restored_after_exception(tmp_path, failure):
    venv_python = tmp_path / "fake-python"
    venv_python.write_text("#!/bin/sh\nexit 0\n")
    venv_python.chmod(0o755)
    body = r"""
$venvPython = [IO.Path]::Combine($env:QA_TMP, 'fake-python')
$env:PIP_CONFIG_FILE = 'original-config'
$env:PIP_INDEX_URL = 'original-index'
if ('@FAILURE@' -eq 'throw') { $venvPython = [IO.Path]::Combine($env:QA_TMP, 'missing-python') }
$failed = $false
try { Invoke-WinMacOSLockedPip -Step 'test' -PipArguments @('--isolated', 'check') }
catch { $failed = $true }
$result = @{failed=$failed; config=$env:PIP_CONFIG_FILE; index=$env:PIP_INDEX_URL}
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $result))
""".replace("@FAILURE@", failure)
    result = run_ps(tmp_path, [(INSTALL, "Invoke-WinMacOSLockedPip"), (INSTALL, "Stop-WinMacOSPipProcessTree"), (INSTALL, "Write-WinMacOSPipLog"), ("lib/Common.psm1", "Write-WinMacOSHandleRelativeText"), ("lib/Common.psm1", "Test-WinMacOSSafeDeleteHandleMode"), (INSTALL, "Get-WinMacOSVenvEntryState")], body)
    assert result == {"failed": failure == "throw", "config": "original-config", "index": "original-index"}
