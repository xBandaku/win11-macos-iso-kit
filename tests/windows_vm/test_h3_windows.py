"""Windows-only H3 tests for real NTFS junctions, symlinks and races.

Skipped on Linux. Run on the Windows 11 VM from an elevated PowerShell prompt is
not required; see README.md in this folder.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
COMMON = SCRIPTS / "lib" / "Common.psm1"

pytestmark = pytest.mark.skipif(
    sys.platform != "win32",
    reason="Windows-only: needs real NTFS junctions (mklink /J), symlinks and scheduled tasks; run on the Win11 VM",
)

SAFE = [
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem", "Test-WinMacOSSafeDeleteHandleMode",
    "Initialize-WinMacOSSafeDeleteNative", "Get-WinMacOSSafeDeleteRelativeParts",
    "Open-WinMacOSSafeDeleteChain", "Close-WinMacOSSafeDeleteEntries",
    "Remove-WinMacOSHandleChildren", "Remove-WinMacOSSafeItemHandle",
]


def _pwsh() -> str:
    for exe in ("pwsh", "powershell"):
        from shutil import which
        if which(exe):
            return which(exe)
    pytest.skip("PowerShell not found")


def run(tmp_path: Path, body: str, functions=None, timeout=300) -> dict:
    names = functions or SAFE
    defs = tmp_path / "defs.json"
    defs.write_text(json.dumps([["lib/Common.psm1", n] for n in names]), encoding="utf-8")
    harness = r'''
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $env:QA_SCRIPTS 'lib/Common.psm1') -Force
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) }
function Check([bool]$Condition, [string]$Message) { if (-not $Condition) { throw "CHECK FAILED: $Message" } }
function Junction([string]$Link, [string]$Target) {
    $out = & cmd.exe /c mklink /J "$Link" "$Target" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "mklink /J failed: $out" }
}
'''
    script = tmp_path / "t.ps1"
    script.write_text(harness + "\n" + body + "\n", encoding="utf-8")
    out = tmp_path / "result.json"
    env = dict(os.environ, QA_SCRIPTS=str(SCRIPTS), QA_TMP=str(tmp_path), QA_RESULT=str(out))
    p = subprocess.run([_pwsh(), "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                       capture_output=True, text=True, env=env, timeout=timeout)
    assert p.returncode == 0, f"{p.stdout}\n{p.stderr}"
    return json.loads(out.read_text(encoding="utf-8-sig")) if out.exists() else {}


SETUP = r'''
$qa = $env:QA_TMP
$root = Join-Path $qa 'root'
$outside = Join-Path $qa 'outside'
[void][IO.Directory]::CreateDirectory($root)
[void][IO.Directory]::CreateDirectory($outside)
[IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'protected')
function Outside-Intact { ([IO.File]::Exists((Join-Path $outside 'keep.txt'))) }
function Try-Delete([string]$Path, [switch]$FileOnly) {
    $err = ''
    try { Remove-WinMacOSSafeItem -Path $Path -Root @($root) -FileOnly:$FileOnly -ErrorAction Stop | Out-Null } catch { $err = [string]$_.Exception.Message }
    return $err
}
'''


def test_handle_mode_is_active_on_windows(tmp_path):
    run(tmp_path, SETUP + r'''
Check (Test-WinMacOSSafeDeleteHandleMode) 'Handle-based delete is not active on Windows'
''')


def test_junction_as_target_is_removed_only_as_link(tmp_path):
    run(tmp_path, SETUP + r'''
$j = Join-Path $root 'j'
Junction $j $outside
$err = Try-Delete $j
Check ($err -eq '') "Delete failed: $err"
Check (Outside-Intact) 'Junction target contents were deleted'
Check (-not (Test-Path -LiteralPath $j)) 'Junction itself was not removed'
''')


def test_junction_as_parent_is_refused(tmp_path):
    run(tmp_path, SETUP + r'''
Junction (Join-Path $root 'p') $outside
$err = Try-Delete (Join-Path $root 'p\keep.txt') -FileOnly
Check ($err -like 'Refusing delete*') "Parent junction was not refused: $err"
Check (Outside-Intact) 'Delete went through a parent junction'
''')


def test_junction_as_child_is_removed_only_as_link(tmp_path):
    run(tmp_path, SETUP + r'''
$tree = Join-Path $root 'tree'
[void][IO.Directory]::CreateDirectory((Join-Path $tree 'sub'))
[IO.File]::WriteAllText((Join-Path $tree 'sub\a.txt'), 'x')
Junction (Join-Path $tree 'sub\escape') $outside
Junction (Join-Path $tree 'escape2') $outside
$err = Try-Delete $tree
Check ($err -eq '') "Delete failed: $err"
Check (Outside-Intact) 'A child junction was followed'
Check (-not (Test-Path -LiteralPath $tree)) 'Tree was not deleted'
''')


def test_file_symlink_is_removed_only_as_link(tmp_path):
    run(tmp_path, SETUP + r'''
$tree = Join-Path $root 'tree'
[void][IO.Directory]::CreateDirectory($tree)
$link = Join-Path $tree 'file-link.txt'
$out = & cmd.exe /c mklink "$link" "$(Join-Path $outside 'keep.txt')" 2>&1
if ($LASTEXITCODE -ne 0) { Write-Output "SKIP symlink privilege: $out"; return }
$err = Try-Delete $tree
Check ($err -eq '') "Delete failed: $err"
Check (Outside-Intact) 'File symlink target was deleted'
''')


def test_readonly_file_inside_tree_is_deleted(tmp_path):
    run(tmp_path, SETUP + r'''
$tree = Join-Path $root 'tree'
[void][IO.Directory]::CreateDirectory($tree)
$f = Join-Path $tree 'ro.txt'
[IO.File]::WriteAllText($f, 'x')
[IO.File]::SetAttributes($f, [IO.FileAttributes]::ReadOnly)
$err = Try-Delete $tree
Check ($err -eq '') "Delete failed: $err"
Check (-not (Test-Path -LiteralPath $tree)) 'Tree with read-only file was not deleted'
''')


RACE = r'''
# REQUIRES-HANDLE-PATH: only the handle-based implementation closes this race.
$iterations = 300
$tree = Join-Path $root 'tree'
$race = Join-Path $qa 'race.ps1'
@'
param($Tree, $Outside, $Stop)
while (-not (Test-Path -LiteralPath $Stop)) {
    try {
        if ((Test-Path -LiteralPath $Tree) -and -not ([IO.File]::GetAttributes($Tree) -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $Tree -Recurse -Force -ErrorAction Stop
        }
        if (-not (Test-Path -LiteralPath $Tree)) { cmd.exe /c mklink /J "$Tree" "$Outside" | Out-Null }
    } catch {}
    try {
        if ((Test-Path -LiteralPath $Tree) -and ([IO.File]::GetAttributes($Tree) -band [IO.FileAttributes]::ReparsePoint)) {
            [IO.Directory]::Delete($Tree, $false)
        }
    } catch {}
}
'@ | Set-Content -LiteralPath $race
$stop = Join-Path $qa 'stop.flag'
$job = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', $race, $tree, $outside, $stop) -PassThru -WindowStyle Hidden
try {
    for ($i = 0; $i -lt $iterations; $i++) {
        if (-not (Test-Path -LiteralPath $tree)) { [void][IO.Directory]::CreateDirectory((Join-Path $tree 'sub')) }
        try { Remove-WinMacOSSafeItem -Path $tree -Root @($root) -ErrorAction Stop | Out-Null } catch {}
        Check (Outside-Intact) "Outside file was deleted during race iteration $i"
    }
} finally {
    [IO.File]::WriteAllText($stop, 'stop')
    $job.WaitForExit(10000) | Out-Null
}
'''


def test_folder_swapped_for_junction_during_walk_never_escapes(tmp_path):
    """REQUIRES-HANDLE-PATH (Phase B)."""
    run(tmp_path, SETUP + RACE, timeout=600)


def test_limited_task_failure_does_not_delete_elevated(tmp_path):
    """Static check that runs on Windows too: no elevated fallback exists."""
    text = (SCRIPTS / "Uninstall-MacOSTheme.ps1").read_text(encoding="utf-8-sig")
    assert "UserFileCleanupResult" not in text
    assert "no elevated fallback" in text.lower()


def _run_integrity(tmp_path, elevated_only=False):
    script_body = r'''
$module = Import-Module (Join-Path $env:QA_SCRIPTS 'lib/Extras.psm1') -Force -PassThru
$rid = & $module { Get-XLimitedStepIntegrityRid }
$admin = (New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
[System.IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{ rid = [long]$rid; admin = [bool]$admin } -Compress))
'''
    return script_body


def test_token_integrity_matches_current_shell(tmp_path):
    result = run(tmp_path, _run_integrity(tmp_path))
    rid = int(result["rid"])
    if result["admin"]:
        assert rid >= 0x3000, f"Elevated shell reported integrity {rid:#x}, expected High"
    else:
        assert 0 < rid < 0x3000, f"Non-elevated shell reported integrity {rid:#x}, expected below High"


def test_elevated_shell_reports_high_integrity_and_refuses_limited_step(tmp_path):
    import ctypes
    if not ctypes.windll.shell32.IsUserAnAdmin():
        pytest.skip("Run this test from an elevated PowerShell on the Win11 VM to check High integrity")
    result = run(tmp_path, _run_integrity(tmp_path) + r'''
$module = Get-Module Extras
$refused = $false
try { Enable-XLimitedStep -ErrorAction Stop } catch { $refused = $true }
Check $refused 'Enable-XLimitedStep did not refuse the elevated shell'
Check (-not (& $module { [bool]$script:XLimitedStepActive })) 'Elevated shell enabled the Limited step'
''')
    assert int(result["rid"]) >= 0x3000
    assert int(result["rid"]) in (0x3000, 0x4000) or int(result["rid"]) > 0x4000
