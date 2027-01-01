"""Behavioral checks for pinned Python installation and failed-install enable guards."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from ps_harness import SCRIPTS, run_ps

COMMON = "lib/Common.psm1"
EXTRAS = "lib/Extras.psm1"

SETUP = r'''
Set-StrictMode -Version Latest
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$script:Root = $kitRoot
$scriptsDir = [IO.Path]::Combine($kitRoot, 'scripts')
$agentRoot = [IO.Path]::Combine($kitRoot, 'agent-control')
$venvDir = [IO.Path]::Combine($agentRoot, 'venv')
$logName = 'test.log'
$global:Events = New-Object System.Collections.ArrayList
function Record([string]$Value) { [void]$global:Events.Add($Value) }
function Write-WinMacOSLog {
    [CmdletBinding()] param([string]$Message, [string]$Level = 'INFO', [string]$LogName)
    Record ('log:' + $Level + ':' + $Message)
}
function Write-XLog {
    param($Message, $Level)
    if (([string]$Message).StartsWith('Could not change hot corners:') -and
        ([string]$Message).Contains('Windows Principal functionality is not supported on this platform.')) {
        Record 'hot-passed-guard'
    } else {
        Record ('log:' + $Level + ':' + $Message)
    }
}
function Write-Host {
    param([Parameter(Position=0, ValueFromPipeline=$true)]$Object)
    process { Record ('print:' + [string]$Object) }
}
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
function Get-ScriptPart([string]$Name, [string]$Start, [string]$End = '') {
    $content = [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_SCRIPTS, $Name))
    $a = $content.IndexOf($Start)
    Check ($a -ge 0) ("Missing start marker: " + $Start)
    $z = if ($End) { $content.IndexOf($End, $a + $Start.Length) } else { $content.Length }
    Check ($z -gt $a) ("Missing end marker: " + $End)
    return $content.Substring($a, $z - $a)
}
function Save-TestResult($Data) {
    [IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Data -Depth 10))
}
'''


@pytest.mark.parametrize("scenario", [
    "fresh", "existing-exact", "existing-old", "existing-user", "existing-both",
    "existing-unknown", "install-fails", "post-install-mismatch", "other-fresh", "other-existing",
])
def test_winget_python_pin_and_trust_report(tmp_path, monkeypatch, scenario):
    monkeypatch.setenv("QA_SCENARIO", scenario)
    body = SETUP + r'''
$scenario = $env:QA_SCENARIO
# Exercise the Windows registry branches with an in-memory registry on Linux.
$definition = (Get-Command Get-WinMacOSInstalledPythonDetails).Definition
$platform = '[System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT'
Check ($definition.Contains($platform)) 'Windows registry check not found'
Set-Item -Path Function:Get-WinMacOSInstalledPythonDetails -Value ([scriptblock]::Create($definition.Replace($platform, '$true')))

$script:WingetInstalled = @()
$script:Registry = @{}
$machineKey = 'HKLM:\SOFTWARE\Python\PythonCore\3.12'
$userKey = 'HKCU:\Software\Python\PythonCore\3.12'
$package = 'Python.Python.3.12'
switch ($scenario) {
    'existing-exact'   { $script:WingetInstalled = @('3.12.10'); $script:Registry[$machineKey] = '3.12.10' }
    'existing-old'     { $script:WingetInstalled = @('3.12.8'); $script:Registry[$machineKey] = '3.12.8' }
    'existing-user'    { $script:WingetInstalled = @('3.12.10'); $script:Registry[$userKey] = '3.12.10' }
    'existing-both'    { $script:WingetInstalled = @('3.12.10'); $script:Registry[$machineKey] = '3.12.10'; $script:Registry[$userKey] = '3.12.10' }
    'existing-unknown' { $script:WingetInstalled = @('3.12.10') }
    'other-fresh'      { $package = 'Git.Git' }
    'other-existing'   { $package = 'Git.Git'; $script:WingetInstalled = @('2.0.0') }
}

function Test-Path {
    [CmdletBinding()] param([string]$LiteralPath, [string]$Path)
    if ($LiteralPath -match '^HK(LM|CU):') { return $script:Registry.ContainsKey($LiteralPath) }
    throw "Unexpected Test-Path: $LiteralPath $Path"
}
function Get-Item {
    [CmdletBinding()] param([string]$LiteralPath)
    Check ($script:Registry.ContainsKey($LiteralPath)) "Unexpected registry key: $LiteralPath"
    $entry = [pscustomobject]@{ Value = [string]$script:Registry[$LiteralPath] }
    $entry | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($Name) return $this.Value }
    return $entry
}
function winget {
    $arguments = @($args)
    if ($arguments[0] -eq '--version') {
        # App Installer version probe added before the package loop; report a current winget
        # so the pinned App Installer update is not attempted inside this extracted section.
        $global:LASTEXITCODE = 0
        Write-Output 'v1.30.320'
        return
    }
    if ($arguments[0] -eq 'list') {
        if ($script:WingetInstalled.Count) {
            foreach ($v in $script:WingetInstalled) { Write-Output ("Name    " + $arguments[2] + "    " + $v) }
            $global:LASTEXITCODE = 0
        } else {
            $global:LASTEXITCODE = 1
        }
        return
    }
    Record ('winget:' + ($arguments -join ' '))
    if ($scenario -eq 'install-fails') { $global:LASTEXITCODE = 5; return }
    if ($package -eq 'Python.Python.3.12') {
        $script:WingetInstalled = @('3.12.10')
        if ($scenario -eq 'post-install-mismatch') {
            $script:Registry[$userKey] = '3.12.10'
        } else {
            $script:Registry[$machineKey] = '3.12.10'
        }
    }
    $global:LASTEXITCODE = 0
}
function Get-WinMacOSPinnedPackages { param($Group) return @($package) }
function Get-WingetPackageTrustInfo {
    param($PackageId)
    Record ('trust:' + $PackageId)
    [pscustomobject]@{ Version='manifest-version'; Hash=('a' * 64); Signer='verified signer' }
}
function Update-SessionPath { }
$wingetReady = $true
$trustEntries = New-Object System.Collections.Generic.List[object]
$installedByKit = New-Object System.Collections.Generic.List[string]
$part = Get-ScriptPart 'FirstLogon-Setup.ps1' 'if ($wingetReady) {' '# Core macOS UX + final additions'
& ([scriptblock]::Create($part + [char]10 + '}'))
Save-TestResult @{
    events=$global:Events.ToArray(); trust=$trustEntries.ToArray(); installedByKit=$installedByKit.ToArray()
}
'''
    result = run_ps(tmp_path, [(COMMON, n) for n in (
        "Test-WingetPackageInstalled", "Get-WinMacOSInstalledPythonDetails", "Install-PinnedWingetPackage"
    )], body)
    events = result["events"]
    calls = [e for e in events if e.startswith("winget:")]
    assert len(result["trust"]) == 1
    trust = result["trust"][0]
    package = "Git.Git" if scenario.startswith("other-") else "Python.Python.3.12"
    assert trust["Sha256"] == "a" * 64 and trust["Signer"] == "verified signer"
    assert trust["Version"] == "manifest-version" and trust["Source"] == "winget:" + package
    assert "trust:" + package in events

    if scenario in ("fresh", "install-fails", "post-install-mismatch", "existing-user"):
        assert calls == [
            "winget:install --id Python.Python.3.12 --exact --version 3.12.10 --scope machine "
            "--accept-package-agreements --accept-source-agreements --silent --disable-interactivity"
        ]
    elif scenario == "other-fresh":
        assert calls == [
            "winget:install --id Git.Git --exact --accept-package-agreements "
            "--accept-source-agreements --silent --disable-interactivity"
        ]
    else:
        assert calls == []

    expected = {
        "existing-old": ("3.12.8", "machine"),
        "existing-user": ("3.12.10", "machine, user"),
        "existing-both": ("3.12.10", "machine, user"),
        "existing-unknown": ("3.12.10", "unknown"),
        "post-install-mismatch": ("3.12.10", "user"),
    }
    if scenario in expected:
        version, scope = expected[scenario]
        detail = f"installed version {version}, scope {scope}; expected version 3.12.10, scope machine."
        assert trust["Result"].startswith("WARN (") and detail in trust["Result"]
        assert any(e.startswith("log:WARN:") and detail in e for e in events), events
        if scenario.startswith("existing-") and scenario != "existing-user":
            assert result["installedByKit"] == []
        if scenario == "existing-user":
            assert result["installedByKit"] == ["Python.Python.3.12"]
    elif scenario == "install-fails":
        assert trust["Result"] == "FAIL"
    elif scenario in ("existing-exact", "other-existing"):
        assert trust["Result"] == "PASS (already installed)"
    elif scenario == "existing-user":
        assert calls and "--scope machine" in calls[0]
    else:
        assert trust["Result"] == "PASS (installed)"


@pytest.mark.skipif(os.name == "nt", reason="uses POSIX symbolic links")
@pytest.mark.parametrize("scenario", [
    "success", "install-error", "silent-failure", "preexisting-marker", "dangling-marker",
    "disabled", "disabled-with-marker",
])
def test_first_logon_skips_hot_corners_after_agent_failure(tmp_path, monkeypatch, scenario):
    kit = tmp_path / "kit"
    scripts = kit / "scripts"
    agent = kit / "agent-control"
    scripts.mkdir(parents=True)
    agent.mkdir()
    (scripts / "Enable-OpenSSH.ps1").write_text("", encoding="utf-8")
    installer = {
        "install-error": "throw 'simulated installer failure'\n",
        "silent-failure": "Set-Content -LiteralPath (Join-Path $PSScriptRoot '../agent-control/install-failed') -Value failed\n",
    }.get(scenario, "")
    (scripts / "Install-AgentControl.ps1").write_text(
        "[IO.File]::AppendAllText($env:QA_TRACE, 'agent' + [char]10)\n" + installer, encoding="utf-8"
    )
    (scripts / "Toggle-HotCorners.ps1").write_text(
        "param([switch]$Initialize)\n[IO.File]::AppendAllText($env:QA_TRACE, 'hot:' + [string]$Initialize + [char]10)\n",
        encoding="utf-8",
    )
    trace = tmp_path / "trace.txt"
    monkeypatch.setenv("QA_TRACE", str(trace))
    monkeypatch.setenv("QA_SCENARIO", scenario)
    marker = agent / "install-failed"
    if scenario in ("preexisting-marker", "disabled-with-marker"):
        marker.write_text("failed")
    elif scenario == "dangling-marker":
        marker.symlink_to(tmp_path / "absent")
    body = SETUP + r'''
$kitConfig = [pscustomobject]@{ agentControl=[pscustomobject]@{enabled=($env:QA_SCENARIO -notlike 'disabled*')} }
function Register-WinMacOSOpenSshReconcileTask { [CmdletBinding()] param($KitRoot, $TargetUser, $LogName) }
$part = Get-ScriptPart 'FirstLogon-Setup.ps1' '# 7. Agent OS Control + OpenSSH' '# Secure scripts again immediately before'
& ([scriptblock]::Create($part))
Save-TestResult @{events=$global:Events.ToArray()}
'''
    result = run_ps(tmp_path, [(COMMON, "Get-WinMacOSAgentPathState"), (COMMON, "Get-WinMacOSAgentEnableBlockReason")], body)
    calls = trace.read_text().splitlines() if trace.exists() else []
    skipped = scenario not in ("success", "disabled")
    assert ("hot:True" in calls) == (not skipped), (calls, result)
    assert ("agent" in calls) == (not scenario.startswith("disabled"))
    warnings = [e for e in result["events"] if "Hot corners initialization skipped" in e]
    assert bool(warnings) == skipped, result
    if scenario == "install-error":
        assert any(e.startswith("log:ERROR:") and "simulated installer failure" in e for e in result["events"])



BLOCKED = [
    "marker", "dangling-marker", "missing-python", "missing-pythonw", "python-link",
    "pythonw-link", "venv-link", "scripts-link", "wrong-version", "probe-fails",
]


@pytest.mark.skipif(os.name == "nt", reason="uses POSIX mock executables and symbolic links")
@pytest.mark.parametrize("scenario", ["healthy", "legacy-system"] + BLOCKED)
def test_enable_paths_refuse_incomplete_or_unsafe_venv(tmp_path, monkeypatch, scenario):
    import shutil

    monkeypatch.setenv("QA_SCENARIO", scenario)
    kit = tmp_path / "kit"
    agent = kit / "agent-control"
    bindir = agent / "venv" / "Scripts"
    bindir.mkdir(parents=True)
    (kit / "scripts").mkdir()
    hot = kit / "hotcorners"
    hot.mkdir()
    (hot / "config.json").write_text('{"enabled": true}')
    (hot / "hotcorners.py").write_text("# hot corners\n")
    probe = (
        "#!/bin/sh\n"
        'echo probe >> "$QA_PROBES"\n'
        + ("exit 7\n" if scenario == "probe-fails" else
           "echo '(3, 11)'\n" if scenario == "wrong-version" else "echo '(3, 12)'\n")
    )
    for name in ("python.exe", "pythonw.exe"):
        p = bindir / name
        p.write_text(probe)
        p.chmod(0o755)
    version = "3.11.9" if scenario == "wrong-version" else "3.12.10"
    (agent / "venv" / "pyvenv.cfg").write_text("version = " + version + chr(10))
    if scenario == "probe-fails":
        (agent / "venv" / "pyvenv.cfg").unlink()
    (agent / "install-succeeded").write_text("ok" + chr(10))
    system = tmp_path / "system-pythonw.exe"
    system.write_text("#!/bin/sh\nexit 0\n")
    system.chmod(0o755)
    probes = tmp_path / "probes.txt"
    monkeypatch.setenv("QA_PROBES", str(probes))

    hot_text = (SCRIPTS / "Toggle-HotCorners.ps1").read_text(encoding="utf-8-sig")
    hot_import = r"Import-Module (Join-Path $PSScriptRoot 'lib\Extras.psm1') -Force"
    assert hot_import in hot_text
    # Stand-in for the module-scoped state normally supplied by Extras.psm1.
    (kit / "scripts" / "Toggle-HotCorners.ps1").write_text(
        hot_text.replace(
            hot_import,
            "$script:Root = [IO.Path]::Combine($env:QA_TMP, 'kit')\n"
            "$script:HotTask = 'Win11MacOS Hot Corners'",
        ),
        encoding="utf-8",
    )
    agent_text = (SCRIPTS / "Toggle-AgentControl.ps1").read_text(encoding="utf-8-sig")
    original = r"$kitRoot = 'C:\Win11MacOS'"
    assert original in agent_text
    (kit / "scripts" / "Toggle-AgentControl.ps1").write_text(
        agent_text.replace(original, "$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')"), encoding="utf-8"
    )

    target = {
        "missing-python": bindir / "python.exe",
        "missing-pythonw": bindir / "pythonw.exe",
        "python-link": bindir / "python.exe",
        "pythonw-link": bindir / "pythonw.exe",
        "venv-link": agent / "venv",
        "scripts-link": bindir,
    }.get(scenario)
    if target is not None:
        saved = tmp_path / "saved"
        target.rename(saved)
        if scenario.endswith("link"):
            target.symlink_to(saved)
    if scenario == "marker":
        (agent / "install-failed").write_text("failed")
    elif scenario == "dangling-marker":
        (agent / "install-failed").symlink_to(tmp_path / "absent")
    elif scenario == "legacy-system":
        shutil.rmtree(agent / "venv")

    body = SETUP + r'''
$scenario = $env:QA_SCENARIO
$global:HotTask = 'Win11MacOS Hot Corners'
$serverTask = 'Win11MacOS Agent Control'
$hudTask = 'Win11MacOS Agent HUD'
$global:HotState = 'Disabled'
$global:HotExecute = [IO.Path]::Combine($venvDir, 'Scripts', 'pythonw.exe')
$systemPython = [IO.Path]::Combine($env:QA_TMP, 'system-pythonw.exe')
if ($scenario -eq 'legacy-system') { $global:HotExecute = $systemPython }

function Import-Module { [CmdletBinding()] param([Parameter(Position=0)]$Name, [switch]$Force) }
function Get-CimInstance { [CmdletBinding()] param($ClassName) return @() }
function Start-Sleep { param($Seconds) }
function Get-XHotTask {
    [pscustomobject]@{
        TaskName=$global:HotTask; TaskPath='\'; State=$global:HotState
        Actions=@([pscustomobject]@{Execute=$global:HotExecute; Arguments='test'})
    }
}
function Get-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    if ($TaskName -eq 'Win11MacOS Hot Corners') { return Get-XHotTask }
    [pscustomobject]@{TaskName=$TaskName; State='Disabled'; Principal=$null}
}
function Enable-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('enable:' + $TaskName)
}
function Disable-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('disable:' + $TaskName)
}
function Start-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('start:' + $TaskName)
}
function Stop-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, [string]$TaskPath)
    Record ('stop:' + $TaskName)
}
function Register-ScheduledTask { [CmdletBinding()] param() throw 'Unexpected task registration' }
function Get-XFlag { param($Name, $Default) if ($Name -eq 'HotCornersOwned') { return $true }; return $false }
function Set-XFlag { param($Name, $Value) Record ('flag:' + $Name) }
function Get-XP { param($Object, $Name, $Default)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $Default
}
function Read-XJson { param($Path) [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
function Get-XHotPython {
    param([switch]$SystemOnly)
    if ($SystemOnly -or $scenario -eq 'legacy-system') { return $systemPython }
    $candidate = [IO.Path]::Combine($venvDir, 'Scripts', 'pythonw.exe')
    if ([IO.File]::Exists($candidate)) { return $candidate }
    return $systemPython
}
function Set-XHotConfig { param([bool]$Enabled) Record ('config:' + $Enabled) }
function Stop-XHotCorners { Record 'stop-hot' }

function Invoke-Recorded([string]$Name, [scriptblock]$Action) {
    Record ('begin:' + $Name)
    try {
        $output = @(& $Action)
        foreach ($line in $output) { if ($null -ne $line) { Record ('output:' + [string]$line) } }
    } catch {
        $failure = $_
        # Reaching the Windows-only identity lookup means hot corners passed the guard.
        if ($Name -like '*hot*' -and
            ([string]$failure.InvocationInfo.Line).Contains('System.Security.Principal.WindowsIdentity')) {
            Record 'hot-passed-guard'
        } else {
            Record ('error:' + $Name + ':' + [string]$failure)
        }
    }
    Record ('end:' + $Name)
}

$hotToggle = [IO.Path]::Combine($scriptsDir, 'Toggle-HotCorners.ps1')
$agentToggle = [IO.Path]::Combine($scriptsDir, 'Toggle-AgentControl.ps1')
Invoke-Recorded 'extras-hot' { Enable-XHotCorners }
Invoke-Recorded 'extras-hot-initial' { Enable-XHotCorners -Initial }
Invoke-Recorded 'toggle-hot-enable' { & $hotToggle -Enable }
Invoke-Recorded 'toggle-hot-initialize' { & $hotToggle -Initialize }
Invoke-Recorded 'toggle-hot-default' { & $hotToggle }
if ($scenario -ne 'legacy-system') {
    Invoke-Recorded 'agent-enable' { & $agentToggle -Enable }
    Invoke-Recorded 'agent-action-enable' { & $agentToggle -Action Enable }
    Invoke-Recorded 'agent-restart' {
        . ([scriptblock]::Create((Get-ScriptPart 'Toggle-AgentControl.ps1' 'function Start-AgentTasks {' 'if ($Disable) {')))
        Start-AgentTasks
    }
}
Invoke-Recorded 'system-hot' { Enable-XHotCorners -SystemOnly }
Invoke-Recorded 'disable-extras' { Disable-XHotCorners }
Invoke-Recorded 'disable-hot' { & $hotToggle -Disable }
Invoke-Recorded 'status-hot' { & $hotToggle -Status }
Invoke-Recorded 'disable-agent' { & $agentToggle -Disable }
Invoke-Recorded 'status-agent' { & $agentToggle }
Save-TestResult @{events=$global:Events.ToArray()}
'''
    functions = [(COMMON, "Get-WinMacOSAgentPathState"), (COMMON, "Get-WinMacOSAgentEnableBlockReason")]
    functions += [(EXTRAS, n) for n in (
        "Write-XHotCornersEnableBlock", "Enable-XHotCorners", "Disable-XHotCorners",
        "Get-XHotUserConfigPath", "Test-XHotPathIsLink", "Test-XHotUserPathChain", "Sync-XHotUserConfig", "Set-XHotConfig",
    )]
    functions += [("Toggle-AgentControl.ps1", n) for n in ("Get-AgentToggleBlockReason", "Write-AgentToggleBlock")]
    result = run_ps(tmp_path, functions, body)
    events = result["events"]
    groups = {}
    current = None
    for event in events:
        if event.startswith("begin:"):
            current = event[6:]
            groups[current] = []
        elif event.startswith("end:"):
            current = None
        else:
            groups[current].append(event)

    errors = [e for e in events if e.startswith("error:")]
    assert not errors, errors
    guarded = [
        "extras-hot", "extras-hot-initial", "toggle-hot-enable",
        "toggle-hot-initialize", "toggle-hot-default",
    ]
    if scenario != "legacy-system":
        guarded += ["agent-enable", "agent-action-enable", "agent-restart"]
    for name in guarded:
        entries = groups[name]
        if scenario in BLOCKED:
            assert any(e.startswith("print:") and "Agent Control" in e for e in entries), (name, entries)
            assert any(e.startswith("log:WARN:") and "Agent Control" in e for e in entries), (name, entries)
            assert not any(e.startswith(("enable:", "start:", "register:", "flag:", "config:", "stop")) or
                           e == "hot-passed-guard" for e in entries), (name, entries)
        elif name.startswith("agent-"):
            assert "start:Win11MacOS Agent Control" in entries, (name, entries)
            assert "start:Win11MacOS Agent HUD" in entries, (name, entries)
        else:
            assert "hot-passed-guard" in entries, (name, entries)

    assert "hot-passed-guard" in groups["system-hot"]
    assert "disable:Win11MacOS Hot Corners" in groups["disable-extras"]
    assert "disable:Win11MacOS Hot Corners" in groups["disable-hot"]
    assert "disable:Win11MacOS Agent Control" in groups["disable-agent"]
    assert "disable:Win11MacOS Agent HUD" in groups["disable-agent"]
    assert any(e.startswith("output:Hot corners task") for e in groups["status-hot"]), groups["status-hot"]
    assert any(e.startswith("output:Agent Control Task") for e in groups["status-agent"]), groups["status-agent"]
    if scenario in ("marker", "dangling-marker", "missing-python", "missing-pythonw",
                    "python-link", "pythonw-link", "venv-link", "scripts-link"):
        assert not probes.exists(), "blocked executable must not be probed"
