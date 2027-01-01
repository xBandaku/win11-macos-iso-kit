"""First-logon diagnostics for Agent Control tasks and listeners."""
import json

import pytest
from ps_harness import run_ps


@pytest.mark.parametrize("case", ["listening", "missing", "write-error", "disabled"])
def test_agent_diagnostics(tmp_path, case):
    kit = tmp_path / "kit"
    (kit / "agent-control").mkdir(parents=True)
    (kit / "agent-control" / "config.json").write_text(json.dumps({"port": 8877}))
    body = r"""
$case = '__CASE__'
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$agentEnabled = $case -ne 'disabled'
$script:written = ''
$script:warning = ''
function Get-ScheduledTask {
 [CmdletBinding()] param($TaskName)
 if ($case -eq 'missing') { throw 'task missing' }
 [PSCustomObject]@{State='Running'}
}
function Get-ScheduledTaskInfo {
 [CmdletBinding()] param($TaskName)
 [PSCustomObject]@{LastTaskResult=267009}
}
function Get-NetTCPConnection {
 [CmdletBinding()] param($State)
 [PSCustomObject]@{LocalPort=445;LocalAddress='0.0.0.0';OwningProcess=4}
 if ($case -ne 'missing') { [PSCustomObject]@{LocalPort=8877;LocalAddress='127.0.0.1';OwningProcess=1234} }
}
function Get-CimInstance {
 [CmdletBinding()] param([Parameter(Position=0)]$ClassName)
 if ($case -ne 'missing') { [PSCustomObject]@{CommandLine='pythonw.exe -B -m agent_control'} }
}
function Assert-WinMacOSNoReparsePoint { [CmdletBinding()] param($Path) }
function Write-WinMacOSHandleRelativeText {
 [CmdletBinding()] param($Directory,$FileName,$Content,$CreateChildDirectory)
 if ($case -eq 'write-error') { throw 'write denied' }
 Check ($FileName -eq 'agent-diagnostics.log' -and $CreateChildDirectory -eq 'logs') 'unexpected output path'
 $script:written = $Content
}
function Write-WinMacOSLog {
 [CmdletBinding()] param($Message,$Level,$LogName)
 $script:warning = $Message
}
$text = [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_SCRIPTS, 'FirstLogon-Setup.ps1'))
$start = $text.IndexOf('    # Capture Agent Control task and listener state')
$end = $text.IndexOf("    Assert-WinMacOSFirstLogonCanContinue -Step 'recording completion' -KeepLock", $start)
Check ($start -ge 0 -and $end -gt $start) 'diagnostics block missing'
. ([scriptblock]::Create($text.Substring($start, $end-$start)))
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json @{written=$script:written;warning=$script:warning}))
"""
    r = run_ps(tmp_path, [], body.replace("__CASE__", case))
    if case == "disabled":
        assert r == {"written": "", "warning": ""}
    elif case == "write-error":
        assert r["written"] == ""
        assert "write denied" in r["warning"]
    elif case == "missing":
        assert "task missing" in r["written"]
        assert "Listener on port 8877: none" in r["written"]
        assert "matching processes=0" in r["written"]
    else:
        assert "Task 'Win11MacOS Agent Control': state=Running; lastResult=267009" in r["written"]
        assert "Task 'Win11MacOS Agent HUD': state=Running" in r["written"]
        assert "Listener on port 8877: 127.0.0.1 pid=1234" in r["written"]
        assert "port 445" not in r["written"]
        assert "matching processes=1" in r["written"]
