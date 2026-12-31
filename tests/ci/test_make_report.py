#!/usr/bin/env python3
"""Unit tests for tests/ci/make-report.py (UTF-8 BOM and BOM-less JSON handling)."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "tests" / "ci" / "make-report.py"


def _run_make_report(out_dir: Path, *extra_args: str) -> subprocess.CompletedProcess[str]:
    cmd = [
        sys.executable,
        str(SCRIPT),
        "--output-dir",
        str(out_dir),
        "--repo-root",
        str(REPO_ROOT),
        "--engine",
        "oscdimg",
        *extra_args,
    ]
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def test_make_report_parses_utf8_without_bom(tmp_path: Path) -> None:
    suite_json = tmp_path / "suite-nobom.json"
    suite_json.write_bytes(
        json.dumps({"suite": "nobom-suite", "status": "pass", "counts": {"passed": 3}}).encode("utf-8")
    )
    out_dir = tmp_path / "out-nobom"
    proc = _run_make_report(out_dir, "--suite-json", str(suite_json))
    assert proc.returncode == 0, proc.stderr
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "pass"
    assert len(report["suites"]) == 1
    assert report["suites"][0]["suite"] == "nobom-suite"


def test_make_report_parses_utf8_with_bom(tmp_path: Path) -> None:
    suite_json = tmp_path / "suite-bom.json"
    suite_json.write_bytes(
        b"\xef\xbb\xbf"
        + json.dumps({"suite": "bom-suite", "status": "pass", "reason": "written by PS 5.1"}).encode("utf-8")
    )
    vm_json = tmp_path / "vm-bom.json"
    vm_json.write_bytes(
        b"\xef\xbb\xbf"
        + json.dumps({"status": "pass", "boot_ok": True, "setup_ok": True, "duration_sec": 42}).encode("utf-8")
    )
    out_dir = tmp_path / "out-bom"
    proc = _run_make_report(out_dir, "--suite-json", str(suite_json), "--vm-json", str(vm_json))
    assert proc.returncode == 0, proc.stderr
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "pass"
    assert report["suites"][0]["suite"] == "bom-suite"
    assert report["vm_install"]["boot_ok"] is True


def test_make_report_mixed_bom_and_nobom_propagates_fail(tmp_path: Path) -> None:
    ok_json = tmp_path / "ok.json"
    ok_json.write_bytes(json.dumps({"suite": "guard", "status": "pass"}).encode("utf-8"))
    fail_json = tmp_path / "ci-steps.json"
    fail_json.write_bytes(
        b"\xef\xbb\xbf"
        + json.dumps({"suite": "windows-ci-steps", "status": "fail", "reason": "oscdimg_build=failure"}).encode("utf-8")
    )
    out_dir = tmp_path / "out-mixed"
    proc = _run_make_report(out_dir, "--suite-json", str(ok_json), "--suite-json", str(fail_json))
    assert proc.returncode == 1
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "fail"
    assert len(report["suites"]) == 2
    md = (out_dir / "build-report.md").read_text(encoding="utf-8")
    assert "**Overall Status:** `FAIL`" in md


def test_make_report_skipped_real_image_is_not_pass(tmp_path: Path) -> None:
    suite_json = tmp_path / "real-image-coverage.json"
    suite_json.write_text(
        json.dumps({
            "suite": "real-image-coverage",
            "status": "skipped",
            "reason": "Eval ISO download unavailable",
        }),
        encoding="utf-8",
    )
    out_dir = tmp_path / "out-skipped"
    proc = _run_make_report(out_dir, "--suite-json", str(suite_json))
    assert proc.returncode != 0
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "skipped"
    md = (out_dir / "build-report.md").read_text(encoding="utf-8")
    assert "SKIPPED" in md
    assert "PASS" not in md.split("Overall Status:", 1)[1].splitlines()[0]


def test_make_report_missing_required_result_is_fail(tmp_path: Path) -> None:
    guard = tmp_path / "guard.json"
    guard.write_text(json.dumps({"suite": "guard", "status": "pass"}), encoding="utf-8")
    out_dir = tmp_path / "out-missing"
    proc = _run_make_report(
        out_dir,
        "--suite-json", str(guard),
        "--vm-json", str(tmp_path / "vm-kit.json"),
        "--require-json", str(tmp_path / "vm-kit.json"),
    )
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "fail"
    assert report["missing_required_results"] == [str(tmp_path / "vm-kit.json")]
    assert "REQUIRED result missing" in proc.stderr


def test_make_report_present_required_result_passes(tmp_path: Path) -> None:
    vm = tmp_path / "vm-kit.json"
    vm.write_text(json.dumps({"status": "pass", "boot_ok": True}), encoding="utf-8")
    out_dir = tmp_path / "out-present"
    proc = _run_make_report(out_dir, "--vm-json", str(vm), "--require-json", str(vm))
    assert proc.returncode == 0, proc.stderr
    report = json.loads((out_dir / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "pass"
    assert report["missing_required_results"] == []
