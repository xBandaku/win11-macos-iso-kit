"""Round 18: mutex ownership and OpenSSH launch-failure containment results."""
from __future__ import annotations

import pytest
from ps_harness import SCRIPTS
import test_round17 as r17


@pytest.mark.parametrize("edition", ["Desktop", "Core"])
@pytest.mark.parametrize("name", [r"Global\Win11MacOS-OpenSSH", r"Global\Win11MacOS-FirstLogon-Uninstall"])
@pytest.mark.parametrize("mode", ["system", "owner-user", "owner-missing", "owner-error"])
def test_secure_mutex_requires_system_or_administrators_owner(tmp_path, monkeypatch, edition, name, mode):
    # The round 17 helper runs the production function against simulated Windows ACLs.
    # Call the underlying function without pytest's parametrization wrapper.
    fn = r17.test_secure_mutex_windows_branches
    fn(tmp_path, monkeypatch, edition, name, mode)
    import json
    data = json.loads((tmp_path / "result.json").read_text(encoding="utf-8-sig"))
    if mode == "system":
        assert data["created"] and data["owner"] == "S-1-5-18"
    else:
        assert not data["created"]
        assert data["disposed"] == 1


@pytest.mark.parametrize("mode,expected", [
    ("success", "pending (contained)"),
    ("contain-error", "FAIL (containment failed: simulated containment error)"),
    ("nonterminating", "FAIL (containment failed: simulated containment error)"),
    ("register-error", "FAIL (contained; reconcile task registration failed: simulated registration error)"),
    ("missing", "FAIL (containment not performed after launch error)"),
])
def test_launch_failure_records_containment_only_after_success(tmp_path, monkeypatch, mode, expected):
    monkeypatch.setenv("QA_MODE", mode)
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text()
    start = src.index("                try {\n                    $openSshScript = Join-Path $scriptsDir 'Enable-OpenSSH.ps1'")
    end_marker = "\n                }\n            }\n"
    trust = src.index("Result    = $startResult", start)
    end = src.index(end_marker, trust) + len("\n                }\n")
    block = src[start:end]

    scripts = tmp_path / "scripts"
    scripts.mkdir()
    (scripts / "Enable-OpenSSH.ps1").write_text("")
    monkeypatch.setenv("QA_FAKE_SCRIPTS", str(scripts))

    body = r"""
Set-StrictMode -Version Latest
$kitRoot='test'
$scriptsDir=$env:QA_FAKE_SCRIPTS
$openSshTimeoutSec=1
$trustEntries=New-Object System.Collections.ArrayList
$script:critical=New-Object System.Collections.Generic.List[string]
$script:before=''
function Write-WinMacOSLog { [CmdletBinding()] param($Message,$Level,$LogName) }
function Join-Path {
 param([Parameter(Position=0)][string]$Path,[Parameter(Position=1)][string]$ChildPath)
 if ($Path -eq $env:QA_FAKE_SCRIPTS) { return $Path }
 return [IO.Path]::Combine($Path,$ChildPath)
}
function Start-Process { [CmdletBinding()] param($FilePath,$ArgumentList,[switch]$PassThru,$WindowStyle) throw 'simulated launch error' }
function Add-WinMacOSCriticalFailure { param($Reason) $script:critical.Add([string]$Reason) }
function Register-WinMacOSOpenSshReconcileTask {
 [CmdletBinding()] param($KitRoot,$TargetUser,$LogName)
 if ($env:QA_MODE -eq 'register-error') { throw 'simulated registration error' }
}
if ($env:QA_MODE -ne 'missing') {
 function global:Invoke-WinMacOSOpenSshContainment {
   [CmdletBinding()] param($KitRoot,$LogName)
   $script:before=[string]$startResult
   if ($env:QA_MODE -eq 'contain-error') { throw 'simulated containment error' }
   if ($env:QA_MODE -eq 'nonterminating') { Write-Error 'simulated containment error' }
 }
}
""" + block + r17.save("@{results=@($trustEntries | ForEach-Object { $_.Result }); before=$script:before; critical=@($script:critical)}")
    r = r17.run(tmp_path, ["Write-WinMacOSSafeDeleteLog"], body)
    assert r["results"] == [expected], r
    assert r["before"] != "pending (contained)"
    if mode == "success":
        assert r["critical"] == []
    else:
        assert len(r["critical"]) == 1
