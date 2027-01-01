"""Behavioral checks for HKLM-only Python selection and path-chain validation."""
from __future__ import annotations
import os
from pathlib import Path
import pytest
from ps_harness import run_ps
COMMON = "lib/Common.psm1"
pytestmark = pytest.mark.skipif(os.name == "nt", reason="uses Linux harness mocks")
FUNCS = ["Test-WinMacOSIsWindows", "Get-WinMacOSMachinePython", "Assert-WinMacOSTrustedPathChain"]
PRELUDE = r'''
$ErrorActionPreference = 'Stop'
$env:WINMACOS_TEST_WINDOWS = '1'
$script:WinMacOSPsfSubject = 'CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US'
$script:WinMacOSTrustedOwnerSids = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$script:Logs = New-Object System.Collections.ArrayList
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) [void]$script:Logs.Add([string]$Message) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$script:Writable = @{}
function Get-Acl {
    param([string]$LiteralPath)
    $writable = $script:Writable.ContainsKey($LiteralPath)
    $acl = [pscustomobject]@{ OwnerSid = 'S-1-5-32-544'; Writable = $writable }
    $acl | Add-Member ScriptMethod GetOwner { param($t) [pscustomobject]@{ Value = $this.OwnerSid } }
    $acl | Add-Member ScriptMethod GetAccessRules {
        param($explicit, $inherited, $type)
        if ($this.Writable) {
            return @([pscustomobject]@{
                AccessControlType = [System.Security.AccessControl.AccessControlType]::Allow
                PropagationFlags = [System.Security.AccessControl.PropagationFlags]::None
                IdentityReference = [pscustomobject]@{ Value = 'S-1-5-32-545' }
                FileSystemRights = [System.Security.AccessControl.FileSystemRights]::Write
            })
        }
        return @()
    }
    return $acl
}
$script:SignerOk = $true
function Test-WinMacOSAuthenticodeSignature {
    param($Path, $SignaturePolicy, $ExpectedSigner, [switch]$FailClosed)
    if ($ExpectedSigner -cne 'CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US') {
        return [pscustomobject]@{ Passed = $false; Reason = 'unexpected expected signer' }
    }
    if (-not $script:SignerOk) { return [pscustomobject]@{ Passed = $false; Reason = 'signer mismatch' } }
    return [pscustomobject]@{ Passed = $true; Reason = 'ok' }
}
'''

def _python_tree(root: Path) -> Path:
    install = root / "Python312"
    (install / "Lib").mkdir(parents=True)
    (install / "DLLs").mkdir()
    (install / "python.exe").write_bytes(b"exe")
    (install / "pythonw.exe").write_bytes(b"exe")
    return install

def _run(tmp_path: Path, registration: str) -> dict:
    body = PRELUDE + registration + r'''
$outcome = 'selected'
$exe = ''
try {
    $selected = Get-WinMacOSMachinePython -LogName 'test.log'
    $exe = [string]$selected.Executable
} catch {
    $outcome = $_.Exception.Message
}
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{ outcome = $outcome; exe = $exe }))
'''
    return run_ps(tmp_path, [(COMMON, n) for n in FUNCS], body)

def test_hkcu_python_is_ignored_when_hklm_machine_python_exists(tmp_path):
    install = _python_tree(tmp_path)
    user = tmp_path / "Users" / "me" / "Python312"
    user.mkdir(parents=True)
    (user / "python.exe").write_bytes(b"user")
    registration = (
        "function Get-WinMacOSPythonInstallRegistration {\n"
        "    return [pscustomobject]@{ Found = $true; WowOnly = $false; ExecutablePath = '" + str(install / "python.exe") + "'; InstallPath = '" + str(install) + "' }\n"
        "}\n"
        "$env:QA_HKCU_PYTHON = '" + str(user / "python.exe") + "'\n"
    )
    result = _run(tmp_path, registration)
    assert result["outcome"] == "selected"
    assert result["exe"] == str(install / "python.exe")

def test_missing_hklm_fails_closed(tmp_path):
    registration = '''
function Get-WinMacOSPythonInstallRegistration {
    return [pscustomobject]@{ Found = $false; WowOnly = $false; ExecutablePath = ''; InstallPath = '' }
}
'''
    result = _run(tmp_path, registration)
    assert "HKLM" in result["outcome"] and "missing" in result["outcome"]
    assert result["exe"] == ""

def test_link_in_python_chain_is_refused(tmp_path):
    real = _python_tree(tmp_path / "real")
    link_parent = tmp_path / "linked"
    link_parent.symlink_to(tmp_path / "real")
    exe = link_parent / "Python312" / "python.exe"
    registration = (
        "function Get-WinMacOSPythonInstallRegistration {\n"
        "    return [pscustomobject]@{ Found = $true; WowOnly = $false; ExecutablePath = '" + str(exe) + "'; InstallPath = '" + str(link_parent / "Python312") + "' }\n"
        "}\n"
    )
    result = _run(tmp_path, registration)
    assert "reparse" in result["outcome"].lower()

def test_user_writable_directory_in_chain_is_refused(tmp_path):
    install = _python_tree(tmp_path)
    registration = (
        "function Get-WinMacOSPythonInstallRegistration {\n"
        "    return [pscustomobject]@{ Found = $true; WowOnly = $false; ExecutablePath = '" + str(install / "python.exe") + "'; InstallPath = '" + str(install) + "' }\n"
        "}\n"
        "$script:Writable['" + str(install) + "'] = $true\n"
    )
    result = _run(tmp_path, registration)
    assert "writable" in result["outcome"]

def test_bad_signer_is_refused(tmp_path):
    install = _python_tree(tmp_path)
    registration = (
        "function Get-WinMacOSPythonInstallRegistration {\n"
        "    return [pscustomobject]@{ Found = $true; WowOnly = $false; ExecutablePath = '" + str(install / "python.exe") + "'; InstallPath = '" + str(install) + "' }\n"
        "}\n"
        "$script:SignerOk = $false\n"
    )
    result = _run(tmp_path, registration)
    assert "Authenticode" in result["outcome"]
