"""Round 7 behavioral checks for agent integrity, bytecode cleanup, and the hot corners denial message."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path

import pytest

from ps_harness import run_ps, SCRIPTS

COMMON = "lib/Common.psm1"
pytestmark = pytest.mark.skipif(os.name == "nt", reason="uses Linux harness mocks")

KIT = Path("/workspace/win11-macos-iso/iso-overlay/sources/$OEM$/$1/Win11MacOS")


def _sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _fixture(tmp_path: Path) -> Path:
    kit = tmp_path / "kit"
    source = kit / "agent-control" / "agent_control"
    hud = kit / "agent-control" / "hud"
    source.mkdir(parents=True)
    hud.mkdir(parents=True)
    (source / "app.py").write_bytes(b"app\n")
    (hud / "hud_app.py").write_bytes(b"hud\n")
    for name in ("requirements.lock", "build-requirements.lock", "pip.lock", "config.default.json"):
        (kit / "agent-control" / name).write_bytes(name.encode() + b"\n")
    entries = []
    for rel in (
        "agent-control/agent_control/app.py",
        "agent-control/build-requirements.lock",
        "agent-control/config.default.json",
        "agent-control/hud/hud_app.py",
        "agent-control/pip.lock",
        "agent-control/requirements.lock",
    ):
        entries.append(f"{_sha((kit / rel).read_bytes())}  {rel}")
    (kit / "agent-integrity.sha256").write_text("\n".join(entries) + "\n")
    return kit


BODY = r'''
$ErrorActionPreference = 'Stop'
$script:KitRoot = Join-Path $env:QA_TMP 'kit'
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$outcome = 'ok'
try { Assert-WinMacOSAgentSourceIntegrity -LogName 'test.log' } catch { $outcome = $_.Exception.Message }
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{ outcome = $outcome }))
'''

FUNCS = [
    (COMMON, "Assert-WinMacOSAgentSourceIntegrity"),
    (COMMON, "Test-WinMacOSAgentIntegrityPathAllowed"),
]


def _run(tmp_path: Path) -> dict:
    return run_ps(tmp_path, FUNCS, BODY)


def test_valid_manifest_passes(tmp_path):
    _fixture(tmp_path)
    assert _run(tmp_path)["outcome"] == "ok"


def test_missing_manifest_fails_closed(tmp_path):
    kit = _fixture(tmp_path)
    (kit / "agent-integrity.sha256").unlink()
    outcome = _run(tmp_path)["outcome"]
    assert "missing" in outcome and "agent-integrity.sha256" in outcome


def test_mismatched_hash_fails_closed(tmp_path):
    kit = _fixture(tmp_path)
    (kit / "agent-control" / "agent_control" / "app.py").write_bytes(b"changed\n")
    assert "does not match" in _run(tmp_path)["outcome"]


def test_extra_file_fails_closed(tmp_path):
    kit = _fixture(tmp_path)
    (kit / "agent-control" / "hud" / "extra.py").write_bytes(b"extra\n")
    assert "not listed" in _run(tmp_path)["outcome"]


@pytest.mark.parametrize("bad", ["../outside.py", "/etc/passwd", "agent-control\\agent_control\\app.py", "C:/Windows/x.py"])
def test_bad_manifest_path_fails_closed(tmp_path, bad):
    kit = _fixture(tmp_path)
    manifest = kit / "agent-integrity.sha256"
    manifest.write_text(manifest.read_text() + f"{'a' * 64}  {bad}\n")
    outcome = _run(tmp_path)["outcome"]
    assert outcome != "ok"
    assert any(word in outcome for word in ("..", "absolute", "backslash", "outside"))


def test_pycache_cleaned_before_integrity_check(tmp_path):
    kit = _fixture(tmp_path)
    cache = kit / "agent-control" / "agent_control" / "__pycache__"
    cache.mkdir()
    (cache / "app.cpython-312.pyc").write_bytes(b"pyc")
    body = r'''
$ErrorActionPreference = 'Stop'
$script:KitRoot = Join-Path $env:QA_TMP 'kit'
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
Remove-WinMacOSAgentBytecodeCache -LogName 'test.log'
$outcome = 'ok'
try { Assert-WinMacOSAgentSourceIntegrity -LogName 'test.log' } catch { $outcome = $_.Exception.Message }
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{ outcome = $outcome }))
'''
    funcs = FUNCS + [(COMMON, n) for n in (
        "Remove-WinMacOSAgentBytecodeCache", "Remove-WinMacOSSafeItem", "Write-WinMacOSSafeDeleteLog",
        "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind", "Test-WinMacOSPathWithinRoot",
        "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly", "Remove-WinMacOSSafeChildren",
        "Test-WinMacOSSafeDeleteHandleMode",
    )]
    result = run_ps(tmp_path, funcs, body)
    assert result["outcome"] == "ok"
    assert not cache.exists()


def test_tasks_and_launches_disable_bytecode():
    installer = (SCRIPTS / "Install-AgentControl.ps1").read_text(encoding="utf-8")
    assert "-B -m agent_control" in installer
    assert "-B -m hud.hud_app" in installer
    assert "PYTHONDONTWRITEBYTECODE" in installer
    extras = (SCRIPTS / "lib" / "Extras.psm1").read_text(encoding="utf-8")
    assert "-B " in extras


def test_friendly_denial_message_names_elevated_command():
    text = (SCRIPTS / "Toggle-HotCorners.ps1").read_text(encoding="utf-8")
    assert "needs administrator rights" in text
    assert 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Win11MacOS\\scripts\\Toggle-HotCorners.ps1"' in text
    assert "Could not change hot corners with elevation" not in text


def test_generator_matches_package_kit_manifest_only(tmp_path):
    import shutil
    import subprocess

    repo = Path("/workspace/win11-macos-iso")
    script = repo / "scripts" / "package-kit.sh"
    if "--manifest-only" not in script.read_text(encoding="utf-8"):
        pytest.skip("scripts/package-kit.sh does not support --manifest-only yet")
    overlay_manifest = KIT / "agent-integrity.sha256"
    existed = overlay_manifest.exists()
    before = overlay_manifest.read_bytes() if existed else None
    caches = [p for p in KIT.rglob("__pycache__") if p.is_dir()]
    try:
        for cache in caches:
            shutil.rmtree(cache)
        proc = subprocess.run(
            ["bash", str(script), "--manifest-only"],
            cwd=repo,
            capture_output=True,
            text=True,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        if proc.returncode != 0 and "--manifest-only" in (proc.stderr + proc.stdout) and "unknown" in (proc.stderr + proc.stdout).lower():
            pytest.skip("scripts/package-kit.sh rejected --manifest-only")
        assert proc.returncode == 0, proc.stderr + proc.stdout
        official = overlay_manifest.read_bytes()
    finally:
        if existed:
            overlay_manifest.write_bytes(before)
        elif overlay_manifest.exists():
            overlay_manifest.unlink()
    generated = subprocess.run(
        ["python3", str(repo / "scripts" / "gen-agent-integrity.py")],
        cwd=repo,
        capture_output=True,
        check=True,
        env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
    ).stdout
    assert generated == official


def test_generator_set_matches_installer_enumeration():
    import re
    import subprocess

    common = (SCRIPTS / "lib" / "Common.psm1").read_text(encoding="utf-8")
    start = common.index("function Assert-WinMacOSAgentSourceIntegrity")
    end = common.index("\nfunction ", start + 1)
    body = common[start:end]
    folders = re.search(r"foreach \(\$folderName in @\(([^)]+)\)\)", body).group(1)
    dirs = re.findall(r"'([^']+)'", folders)
    assert dirs == ["agent_control", "hud"]
    fixed = re.findall(r"'(agent-control/[^']+)'", body)
    fixed = [item for item in fixed if item.count("/") == 1]
    assert set(fixed) == {
        "agent-control/requirements.lock",
        "agent-control/build-requirements.lock",
        "agent-control/pip.lock",
        "agent-control/config.default.json",
    }
    assert "__pycache__" in body and ".pyc" in body
    generated = subprocess.run(
        ["python3", "/workspace/win11-macos-iso/scripts/gen-agent-integrity.py"],
        capture_output=True,
        check=True,
        env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
    ).stdout.decode()
    paths = [line.split("  ", 1)[1] for line in generated.splitlines() if line]
    allowed_prefixes = tuple(f"agent-control/{name}/" for name in dirs)
    for path in paths:
        assert path in fixed or path.startswith(allowed_prefixes), path
        assert "__pycache__" not in path.split("/") and not path.endswith(".pyc")
    for item in fixed:
        assert item in paths
    disk = []
    for name in dirs:
        base = KIT / "agent-control" / name
        for path in base.rglob("*"):
            if not path.is_file():
                continue
            rel = path.relative_to(KIT).as_posix()
            if "__pycache__" in rel.split("/") or rel.endswith(".pyc"):
                continue
            disk.append(rel)
    assert sorted(paths) == sorted(disk + list(fixed))
