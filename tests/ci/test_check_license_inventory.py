"""Unit tests for reading download pins in tests/ci/check-license-inventory.py."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

CHECKER = Path(__file__).resolve().parent / "check-license-inventory.py"
OVERLAY = Path("iso-overlay") / "sources" / "$OEM$" / "$1" / "Win11MacOS"


def run_checker(tmp_path: Path, data, license_text: str = "# Licenses\n\n| alt-one | MIT |\n| beta-two | MIT |\n| gamma-three | MIT |\n"):
    scripts = tmp_path / OVERLAY / "scripts"
    (scripts / "lib").mkdir(parents=True)
    (scripts / "lib" / "Common.psm1").write_text("# fixture\n", encoding="utf-8")
    (scripts / "download-pins.json").write_text(json.dumps(data), encoding="utf-8")
    (tmp_path / "LICENSE-THIRD-PARTY.md").write_text(license_text, encoding="utf-8")
    out = tmp_path / "result.json"
    proc = subprocess.run(
        [sys.executable, str(CHECKER), "--repo-root", str(tmp_path), "--json-out", str(out)],
        capture_output=True,
        text=True,
        timeout=60,
    )
    result = json.loads(out.read_text(encoding="utf-8")) if out.exists() else None
    return proc, result


def downloads(result: dict) -> list[str]:
    return [c["name"] for c in result["checked"] if c["category"] == "download-pin"]


A = {"id": "alt-one", "name": "Alt One"}
B = {"id": "beta-two", "name": "Beta Two"}
C = {"id": "gamma-three", "name": "Gamma Three"}


def test_downloads_only(tmp_path: Path) -> None:
    proc, result = run_checker(tmp_path, {"downloads": [A, B]})
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert downloads(result) == ["alt-one", "beta-two"]


def test_pins_only(tmp_path: Path) -> None:
    proc, result = run_checker(tmp_path, {"pins": [B]})
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert downloads(result) == ["beta-two"]


def test_both_keys_are_merged_and_deduped(tmp_path: Path) -> None:
    proc, result = run_checker(tmp_path, {"downloads": [A, B], "pins": [B, C]})
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert downloads(result) == ["alt-one", "beta-two", "gamma-three"]


@pytest.mark.parametrize(
    "data, message",
    [
        ({"schema_version": 1}, "neither 'downloads' nor 'pins' key exists"),
        ({"downloads": []}, "is empty"),
        ({"pins": []}, "is empty"),
        ({"downloads": [], "pins": []}, "is empty"),
    ],
)
def test_missing_keys_or_empty_list_fails(tmp_path: Path, data: dict, message: str) -> None:
    proc, result = run_checker(tmp_path, data)
    assert proc.returncode == 1, proc.stdout + proc.stderr
    assert "Cannot load download pins" in proc.stderr
    assert message in proc.stderr
    assert result["status"] == "fail"


def test_unlisted_download_fails(tmp_path: Path) -> None:
    proc, result = run_checker(tmp_path, {"downloads": [A, {"id": "unknown-download"}]})
    assert proc.returncode == 1, proc.stdout + proc.stderr
    assert [m["name"] for m in result["unlisted"]] == ["unknown-download"]
