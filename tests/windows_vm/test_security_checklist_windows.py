"""Automated Windows VM tests for ISO Security's 12-item checklist + Enable-XLimitedStep follow-up.

Skips cleanly on non-Windows. Designed to run both elevated (admin/High integrity)
and unelevated (standard user/Medium integrity) on windows-latest and on a real Win11 VM.

Manual-only portions (not automatable in CI):
- Item 1 (partial): Repeating Agent Control token High-label readback on a non-English Windows locale
  (windows-latest is en-US; SDDL check itself is language-independent and verified here).
- Item 8 (partial): Volume mount point (requires mounting a separate NTFS volume/VHDX) and
  OneDrive/cloud placeholder reparse tags (IO_REPARSE_TAG_CLOUD requires a cloud sync provider).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"

pytestmark = pytest.mark.skipif(
    sys.platform != "win32",
    reason="Windows-only: security checklist tests require Windows ACLs, integrity labels, and NTFS reparse points",
)


def _ps_exe() -> str:
    for exe in ("powershell.exe", "powershell", "pwsh.exe", "pwsh"):
        found = shutil.which(exe)
        if found:
            return found
    pytest.skip("PowerShell not found")


def _run_ps(tmp_path: Path, body: str, env_extra: dict[str, str] | None = None, timeout: int = 180) -> dict:
    script = tmp_path / "check.ps1"
    out = tmp_path / "out.json"
    prelude = r"""
$ErrorActionPreference = 'Stop'
$scriptsRoot = $env:QA_SCRIPTS
Import-Module (Join-Path $scriptsRoot 'lib\Common.psm1') -Force
Import-Module (Join-Path $scriptsRoot 'lib\Extras.psm1') -Force
"""
    script.write_text(prelude + "\n" + body + "\n", encoding="utf-8")
    env = dict(os.environ, QA_SCRIPTS=str(SCRIPTS), QA_TMP=str(tmp_path), QA_OUT=str(out))
    if env_extra:
        env.update(env_extra)
    proc = subprocess.run(
        [_ps_exe(), "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(script)],
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout,
    )
    assert proc.returncode == 0, f"PS failed (exit={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
    return json.loads(out.read_text(encoding="utf-8-sig")) if out.exists() else {}


def _is_elevated() -> bool:
    if sys.platform != "win32":
        return False
    try:
        import ctypes
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False


def test_01_02_token_high_label_acl_and_sddl(tmp_path: Path) -> None:
    """Checklist #1 & #2: Token High integrity label (language-independent SDDL + icacls) and restricted ACL."""
    if not _is_elevated():
        pytest.skip("Setting High mandatory label on token file requires elevated token")
    res = _run_ps(
        tmp_path,
        r"""
$tok = Join-Path $env:QA_TMP 'api.token'
[IO.File]::WriteAllText($tok, 'test-token-value')
Set-RestrictedAcl -Path $tok
& icacls $tok /setintegritylevel High | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls /setintegritylevel High failed ($LASTEXITCODE)" }
$icOut = (& icacls $tok 2>&1) -join [Environment]::NewLine
$acl = Get-Acl -LiteralPath $tok
$rules = @($acl.Access | ForEach-Object { "$($_.IdentityReference):$($_.FileSystemRights):$($_.AccessControlType)" })
$outObj = @{
    icacls = $icOut
    protected = $acl.AreAccessRulesProtected
    rules = $rules
    readable = ([IO.File]::ReadAllText($tok) -eq 'test-token-value')
}
$outObj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["protected"] is True
    assert res["readable"] is True
    assert "High Mandatory Level" in res["icacls"] or "S-1-16-12288" in res["icacls"]
    for r in res["rules"]:
        low = r.lower()
        assert "everyone" not in low
        assert "builtin\\users" not in low


def test_03_files_bundle_authenticode_pin(tmp_path: Path) -> None:
    """Checklist #3: Files bundle pin format + optional live Authenticode check when QA_ALLOW_NETWORK=1."""
    pins_file = SCRIPTS / "download-pins.json"
    pins = json.loads(pins_file.read_text(encoding="utf-8"))
    files_pin = next((p for p in pins.get("downloads", []) if p.get("id") == "files-community-fallback"), None)
    assert files_pin is not None
    assert files_pin["signaturePolicy"] == "require-valid"
    assert files_pin["expectedThumbprint"] == "8CE51C0995500AE31A86F9D62454D6F8129A57D6"
    if os.environ.get("QA_ALLOW_NETWORK") != "1":
        pytest.skip("Set QA_ALLOW_NETWORK=1 to download and verify live Files msixbundle Authenticode signature")
    res = _run_ps(
        tmp_path,
        r"""
$pin = Get-WinMacOSDownloadPin -Id 'files-community-fallback'
$dest = Join-Path $env:QA_TMP 'Files.msixbundle'
Invoke-SafeHttpsDownload -Uri $pin.url -OutFile $dest -ExpectedSha256 $pin.sha256
$sig = Test-WinMacOSAuthenticodeSignature -Path $dest -ExpectedSigner $pin.expectedSigner -ExpectedThumbprint $pin.expectedThumbprint
@{ valid = [bool]$sig; signer = $pin.expectedSigner; thumbprint = $pin.expectedThumbprint } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
        timeout=300,
    )
    assert res["valid"] is True


def test_04_user_precreated_staging_refused(tmp_path: Path) -> None:
    """Checklist #4: Pre-created user-writable/unprotected staging dir must be refused."""
    res = _run_ps(
        tmp_path,
        r"""
$fakeStaging = Join-Path $env:QA_TMP 'precreated-staging'
[void][IO.Directory]::CreateDirectory($fakeStaging)
& icacls $fakeStaging /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null
$refused = $false
$errMsg = ''
try {
    $fn = Get-Command -Name 'Initialize-WinMacOSStagingDirectory' -ErrorAction SilentlyContinue
    if ($null -ne $fn) {
        Initialize-WinMacOSStagingDirectory -Path $fakeStaging -ErrorAction Stop | Out-Null
    } else {
        Assert-WinMacOSStagingDirectorySafe -Path $fakeStaging -ErrorAction Stop | Out-Null
    }
} catch {
    $refused = $true
    $errMsg = $_.Exception.Message
}
@{ refused = $refused; err = $errMsg } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["refused"] is True, f"Unsafe pre-created staging directory was not refused: {res}"


def test_05_trust_report_refuses_desktop_junction(tmp_path: Path) -> None:
    """Checklist #5: Trust Report refuses a Desktop folder or report file that is a junction/reparse point."""
    res = _run_ps(
        tmp_path,
        r"""
$target = Join-Path $env:QA_TMP 'real-target'
$juncDesktop = Join-Path $env:QA_TMP 'DesktopLink'
[void][IO.Directory]::CreateDirectory($target)
& cmd.exe /c mklink /J "$juncDesktop" "$target" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "mklink /J failed" }
$reportPath = Join-Path $juncDesktop 'trust-report.txt'
$refused = $false
$errMsg = ''
try {
    Assert-WinMacOSTrustReportPath -Path $reportPath -ErrorAction Stop | Out-Null
} catch {
    $refused = $true
    $errMsg = $_.Exception.Message
}
@{ refused = $refused; err = $errMsg } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["refused"] is True, f"Trust report path through Desktop junction was not refused: {res}"


def test_07_enable_xlimited_step_refuses_high_integrity_and_allows_medium(tmp_path: Path) -> None:
    """Checklist #7 + Security Follow-up: Enable-XLimitedStep refuses high-integrity token; Limited opens C:\\ chain."""
    elevated = _is_elevated()
    res = _run_ps(
        tmp_path,
        r"""
$rid = & (Get-Module Extras) { Get-XLimitedStepIntegrityRid }
$enabled = $false
try { Enable-XLimitedStep; $enabled = $true } catch { $enabled = $false }
$flag = & (Get-Module Extras) { $script:XLimitedStepActive }
$root = Join-Path $env:QA_TMP 'chain-root'
$sub = Join-Path $root 'sub'
[void][IO.Directory]::CreateDirectory($sub)
[IO.File]::WriteAllText((Join-Path $sub 'a.txt'), 'ok')
Remove-WinMacOSSafeItem -Path $sub -Root @($root) -ErrorAction Stop | Out-Null
@{
    integrity_rid = [long]$rid
    enabled = $enabled
    flag = [bool]$flag
    sub_deleted = (-not [IO.Directory]::Exists($sub))
} | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["sub_deleted"] is True, "Safe delete failed to open ancestor chain (C:\\)"
    if elevated:
        assert res["integrity_rid"] >= 0x3000, f"Expected High integrity RID (>=0x3000), got {hex(res['integrity_rid'])}"
        assert res["enabled"] is False, "Enable-XLimitedStep MUST refuse a high-integrity / elevated token"
        assert res["flag"] is False
    else:
        assert res["integrity_rid"] < 0x3000, f"Expected Medium integrity RID (<0x3000), got {hex(res['integrity_rid'])}"
        assert res["enabled"] is True, "Enable-XLimitedStep should succeed on a medium-integrity unelevated token"
        assert res["flag"] is True


def test_08_directory_symlink_removed_as_link_only(tmp_path: Path) -> None:
    """Checklist #8 (automatable part): Directory symlink removed as link only without touching target."""
    res = _run_ps(
        tmp_path,
        r"""
$root = Join-Path $env:QA_TMP 'root'
$outside = Join-Path $env:QA_TMP 'outside'
[void][IO.Directory]::CreateDirectory($root)
[void][IO.Directory]::CreateDirectory($outside)
[IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'safe')
$link = Join-Path $root 'dir-symlink'
$mk = & cmd.exe /c mklink /D "$link" "$outside" 2>&1
if ($LASTEXITCODE -ne 0) {
    @{ skipped = $true; reason = "mklink /D unavailable without elevation/DevMode: $mk" } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
    exit 0
}
Remove-WinMacOSSafeItem -Path $link -Root @($root) -ErrorAction Stop | Out-Null
@{
    skipped = $false
    link_gone = (-not [IO.Directory]::Exists($link))
    outside_intact = [IO.File]::Exists((Join-Path $outside 'keep.txt'))
} | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    if res.get("skipped"):
        pytest.skip(res["reason"])
    assert res["link_gone"] is True
    assert res["outside_intact"] is True


def test_09_env_limited_step_ignored_when_elevated(tmp_path: Path) -> None:
    """Checklist #9: WINMACOS_LIMITED_USER_STEP=1 has no effect when elevated."""
    if not _is_elevated():
        pytest.skip("Elevated-only check")
    res = _run_ps(
        tmp_path,
        r"""
$flagBefore = & (Get-Module Extras) { $script:XLimitedStepActive }
$deferred = [bool](& (Get-Module Extras) { Test-XDeferUserDelete })
$enabled = $false
try { Enable-XLimitedStep; $enabled = $true } catch { $enabled = $false }
$flagAfter = & (Get-Module Extras) { $script:XLimitedStepActive }
@{ before = [bool]$flagBefore; deferred = $deferred; enabled = $enabled; after = [bool]$flagAfter } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
        env_extra={"WINMACOS_LIMITED_USER_STEP": "1"},
    )
    assert res["before"] is False
    assert res["enabled"] is False
    assert res["after"] is False
    assert res["deferred"] is True


def test_10_elevated_agent_uninstall_skips_desktop_shortcuts(tmp_path: Path) -> None:
    """Checklist #10: Elevated Uninstall-AgentControl.ps1 does not delete Desktop/Start Menu shortcuts."""
    if not _is_elevated():
        pytest.skip("Elevated-only check")
    script_path = SCRIPTS / "Uninstall-AgentControl.ps1"
    text = script_path.read_text(encoding="utf-8")
    assert "Remove-WinMacOSSafeItem" in text
    res = _run_ps(
        tmp_path,
        r"""
$target = Join-Path $env:QA_TMP 'target'
$junc = Join-Path $env:QA_TMP 'DesktopJunc'
[void][IO.Directory]::CreateDirectory($target)
$sentinel = Join-Path $target 'Agent Control HUD.lnk'
[IO.File]::WriteAllText($sentinel, 'sentinel')
& cmd.exe /c mklink /J "$junc" "$target" | Out-Null
$refused = $false
try {
    Remove-WinMacOSSafeItem -Path (Join-Path $junc 'Agent Control HUD.lnk') -Root @($env:QA_TMP) -FileOnly -ErrorAction Stop | Out-Null
} catch {
    $refused = $true
}
@{ refused = $refused; sentinel_intact = [IO.File]::Exists($sentinel) } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["refused"] is True
    assert res["sentinel_intact"] is True


def test_11_reset_agent_browser_profile_elevation_policy(tmp_path: Path) -> None:
    """Checklist #11: Reset-AgentBrowserProfile.ps1 refuses elevation with exit 1 before any change."""
    if not _is_elevated():
        pytest.skip("Elevated refusal check runs in the elevated pass")
    reset_script = SCRIPTS / "Reset-AgentBrowserProfile.ps1"
    proc = subprocess.run(
        [_ps_exe(), "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(reset_script)],
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert proc.returncode != 0, f"Reset-AgentBrowserProfile.ps1 must refuse elevation; got exit 0:\n{proc.stdout}"


def test_12_handle_count_stable_across_repeated_deletes(tmp_path: Path) -> None:
    """Checklist #12: Handle count stays bounded across 60 repeated Remove-WinMacOSSafeItem deletes."""
    res = _run_ps(
        tmp_path,
        r"""
$root = Join-Path $env:QA_TMP 'handle-test'
[void][IO.Directory]::CreateDirectory($root)
$proc = [System.Diagnostics.Process]::GetCurrentProcess()
for ($w = 0; $w -lt 5; $w++) {
    $d = Join-Path $root "warm-$w"
    [void][IO.Directory]::CreateDirectory($d)
    [IO.File]::WriteAllText((Join-Path $d 'f.txt'), 'x')
    Remove-WinMacOSSafeItem -Path $d -Root @($root) -ErrorAction Stop | Out-Null
}
[GC]::Collect(); [GC]::WaitForPendingFinalizers()
$proc.Refresh()
$before = $proc.HandleCount
for ($i = 0; $i -lt 60; $i++) {
    $d = Join-Path $root "iter-$i"
    $sub = Join-Path $d 'nested'
    [void][IO.Directory]::CreateDirectory($sub)
    [IO.File]::WriteAllText((Join-Path $sub 'a.txt'), 'abc')
    [IO.File]::WriteAllText((Join-Path $d 'b.txt'), 'def')
    Remove-WinMacOSSafeItem -Path $d -Root @($root) -ErrorAction Stop | Out-Null
}
[GC]::Collect(); [GC]::WaitForPendingFinalizers()
$proc.Refresh()
$after = $proc.HandleCount
@{ before = $before; after = $after; delta = ($after - $before) } | ConvertTo-Json | Set-Content -LiteralPath $env:QA_OUT -Encoding UTF8
""",
    )
    assert res["delta"] <= 40, f"Possible handle leak across 60 safe deletes: {res}"
