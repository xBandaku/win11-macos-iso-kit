#!/usr/bin/env python3
"""Regression tests for FirstLogon-Setup.ps1 and Common.psm1 winget pipeline hygiene."""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
COMMON = REPO / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts" / "lib" / "Common.psm1"
FIRST_LOGON = REPO / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts" / "FirstLogon-Setup.ps1"
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if Path("/tmp/pwsh/pwsh").is_file() else None)


def _run_ps(script: str) -> subprocess.CompletedProcess[str]:
    if not PWSH:
        pytest.skip("pwsh not installed")
    return subprocess.run(
        [PWSH, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script],
        capture_output=True, text=True, check=False, timeout=60,
    )


def test_install_pinned_winget_already_installed_returns_single_object(tmp_path: Path) -> None:
    """Reproduces the 9a95d72 strict-mode PropertyNotFoundException on already-installed packages."""
    log_dir = tmp_path / "logs"
    log_dir.mkdir()
    ps = f"""
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
Import-Module '{COMMON}' -Force
# Redirect module log dir to temp dir so Write-WinMacOSLog writes real lines without touching C:/Win11MacOS
$m = Get-Module Common
& $m {{ param($d) $script:LogDir = $d; $script:KitRoot = (Split-Path -Parent $d) }} '{log_dir}'
function script:Initialize-WinMacOSDirectories {{}}
& $m {{ function Initialize-WinMacOSDirectories {{}} }}
# Mock winget v1.6.10121 returning already-installed output for Microsoft.WindowsTerminal
function global:winget {{
    param([Parameter(ValueFromRemainingArguments=$true)]$Args)
    $global:LASTEXITCODE = 0
    if ($Args[0] -eq 'list') {{
        'Name              Id                        Version    Source'
        '-------------------------------------------------------------'
        'Windows Terminal  Microsoft.WindowsTerminal 1.19.10573 winget'
    }} elseif ($Args[0] -eq 'install') {{
        'Found package...'
        'Successfully installed'
    }}
}}
$res = Install-PinnedWingetPackage -PackageId 'Microsoft.WindowsTerminal' -LogName 'first-logon.log'
$wInfo = Get-WingetPackageTrustInfo -PackageId 'Microsoft.WindowsTerminal'
$out = [PSCustomObject]@{{
    TypeName     = $res.GetType().FullName
    IsArray      = ($res -is [System.Array])
    InstalledNow = [bool]$res.InstalledNow
    Success      = [bool]$res.Success
    Version      = [string]$wInfo.Version
}}
$out | ConvertTo-Json -Compress
"""
    proc = _run_ps(ps)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    # Last non-empty JSON line
    json_line = [ln for ln in proc.stdout.splitlines() if ln.strip().startswith("{")][-1]
    data = json.loads(json_line)
    assert not data["IsArray"], data
    assert data["InstalledNow"] is False, data
    assert data["Success"] is True, data
    assert data["Version"] == "1.19.10573", data


def test_install_pinned_winget_fresh_install_stdout_does_not_pollute_return(tmp_path: Path) -> None:
    """Fresh winget install stdout must go to Out-Host, not pollute $res."""
    log_dir = tmp_path / "logs"
    log_dir.mkdir()
    ps = f"""
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
Import-Module '{COMMON}' -Force
$m = Get-Module Common
& $m {{ param($d) $script:LogDir = $d; $script:KitRoot = (Split-Path -Parent $d); function Initialize-WinMacOSDirectories {{}} }} '{log_dir}'
function global:winget {{
    param([Parameter(ValueFromRemainingArguments=$true)]$Args)
    if ($Args[0] -eq 'list') {{
        $global:LASTEXITCODE = 1
        'No installed package found matching input criteria.'
    }} elseif ($Args[0] -eq 'install') {{
        $global:LASTEXITCODE = 0
        'Found Git [Git.Git]'
        'Downloading https://example.invalid/git.exe'
        'Successfully installed'
    }}
}}
$res = Install-PinnedWingetPackage -PackageId 'Git.Git' -LogName 'first-logon.log'
$wInfo = Get-WingetPackageTrustInfo -PackageId 'Git.Git'
[PSCustomObject]@{{
    IsArray      = ($res -is [System.Array])
    InstalledNow = [bool]$res.InstalledNow
    Success      = [bool]$res.Success
    Version      = [string]$wInfo.Version
}} | ConvertTo-Json -Compress
"""
    proc = _run_ps(ps)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    json_line = [ln for ln in proc.stdout.splitlines() if ln.strip().startswith("{")][-1]
    data = json.loads(json_line)
    assert not data["IsArray"], data
    assert data["InstalledNow"] is True, data
    assert data["Success"] is True, data
    assert data["Version"] == "Unknown", data


def test_first_logon_setup_fault_tolerance_and_ast() -> None:
    code = FIRST_LOGON.read_text(encoding="utf-8")
    assert "ScriptStackTrace" in code
    assert "first-logon.failed" in code
    assert "status=ok" in code
    assert "FirstLogon-Setup terminated with unhandled exception" in code
    proc = _run_ps(
        f"$t=$null;$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile('{FIRST_LOGON}',[ref]$t,[ref]$e);$e.Count"
    )
    assert proc.returncode == 0 and proc.stdout.strip() == "0", (proc.stdout, proc.stderr)

def test_staging_readexecute_allows_ntfs_synchronize_and_blocks_writes() -> None:
    ps = """
Set-StrictMode -Version Latest
$rx = [int64][int]([System.Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [System.Security.AccessControl.FileSystemRights]::Synchronize)
$ntfsRx = [int64]0x001200A9
if (($ntfsRx -band (-bnot $rx)) -ne 0) { throw 'NTFS RX rejected' }
foreach ($bad in @(
    [System.Security.AccessControl.FileSystemRights]::CreateFiles,
    [System.Security.AccessControl.FileSystemRights]::AppendData,
    [System.Security.AccessControl.FileSystemRights]::WriteData,
    [System.Security.AccessControl.FileSystemRights]::WriteAttributes,
    [System.Security.AccessControl.FileSystemRights]::Delete
)) {
    $mask = $ntfsRx -bor [int64][int]$bad
    if (($mask -band (-bnot $rx)) -eq 0) { throw "Write bit $bad was not rejected" }
}
'STAGING-MASK-OK'
"""
    proc = _run_ps(ps)
    assert proc.returncode == 0 and 'STAGING-MASK-OK' in proc.stdout, (proc.stdout, proc.stderr)
    assert 'FileSystemRights]::Synchronize' in COMMON.read_text(encoding='utf-8')


def test_winget_app_installer_pin_and_altappswitcher_staging_guard() -> None:
    pins_path = REPO / 'iso-overlay' / 'sources' / '$OEM$' / '$1' / 'Win11MacOS' / 'scripts' / 'download-pins.json'
    pins = {d['id']: d for d in json.loads(pins_path.read_text(encoding='utf-8'))['downloads']}
    assert 'winget-app-installer' in pins and pins['winget-app-installer']['signaturePolicy'] == 'require-valid'
    assert len(pins['winget-app-installer']['sha256']) == 64
    assert 'winget-app-installer-deps' in pins and len(pins['winget-app-installer-deps']['sha256']) == 64
    fl_text = FIRST_LOGON.read_text(encoding='utf-8')
    assert 'winget-app-installer' in fl_text and '0x8A15005E' in fl_text
    idx = fl_text.index('if (-not (Test-Path -LiteralPath $altAppExe))')
    sl = fl_text[idx:idx + 300]
    assert sl.index('try {') < sl.index('Initialize-WinMacOSStagingDirectory')
