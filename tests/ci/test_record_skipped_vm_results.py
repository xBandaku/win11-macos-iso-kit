"""Tests for tests/ci/record-skipped-vm-results.py and vm-install-ci.yml integration."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests" / "ci" / "record-skipped-vm-results.py"
MAKE_REPORT = ROOT / "tests" / "ci" / "make-report.py"
WORKFLOW = ROOT / ".github" / "workflows" / "vm-install-ci.yml"


def _run_recorder(report_dir: Path, kit: str, baseline: str, v12: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "--report-dir",
            str(report_dir),
            "--vm-kit-outcome",
            kit,
            "--vm-baseline-outcome",
            baseline,
            "--vm-v12-outcome",
            v12,
        ],
        capture_output=True,
        text=True,
        check=True,
    )


def test_records_skipped_downstream_results_when_vm_kit_fails(tmp_path: Path):
    (tmp_path / "vm-kit.json").write_text(
        json.dumps({"suite": "vm-install-kit", "status": "fail", "boot_ok": True, "setup_ok": True, "timed_out": False}),
        encoding="utf-8",
    )
    _run_recorder(tmp_path, kit="failure", baseline="skipped", v12="skipped")

    for name in ("baseline-diff.json", "vm-edition-drivers.json", "vm-trim.json"):
        p = tmp_path / name
        assert p.is_file(), f"missing {name}"
        data = json.loads(p.read_text(encoding="utf-8"))
        assert data["status"] == "skipped"
        assert data["upstream_step"] == "vm_kit"
        assert data["upstream_outcome"] == "failure"

    rep = subprocess.run(
        [
            sys.executable,
            str(MAKE_REPORT),
            "--output-dir",
            str(tmp_path),
            "--engine",
            "xorriso",
            "--vm-json",
            str(tmp_path / "vm-kit.json"),
            "--baseline-diff-json",
            str(tmp_path / "baseline-diff.json"),
            "--suite-json",
            str(tmp_path / "vm-edition-drivers.json"),
            "--suite-json",
            str(tmp_path / "vm-trim.json"),
            "--require-json",
            str(tmp_path / "vm-kit.json"),
            "--require-json",
            str(tmp_path / "baseline-diff.json"),
            "--require-json",
            str(tmp_path / "vm-edition-drivers.json"),
            "--require-json",
            str(tmp_path / "vm-trim.json"),
        ],
        capture_output=True,
        text=True,
    )
    assert rep.returncode == 1, rep.stdout + rep.stderr
    assert "REQUIRED result missing" not in rep.stderr
    report = json.loads((tmp_path / "build-report.json").read_text(encoding="utf-8"))
    assert report["overall_status"] == "fail"
    assert report["missing_required_results"] == []


def test_never_writes_stub_when_step_actually_ran(tmp_path: Path):
    _run_recorder(tmp_path, kit="success", baseline="failure", v12="failure")
    assert not (tmp_path / "baseline-diff.json").exists()
    assert not (tmp_path / "vm-edition-drivers.json").exists()
    assert not (tmp_path / "vm-trim.json").exists()


def test_records_only_v12_skipped_when_baseline_fails(tmp_path: Path):
    existing = {"suite": "baseline-diff", "status": "fail", "reason": "real diff failure"}
    (tmp_path / "baseline-diff.json").write_text(json.dumps(existing), encoding="utf-8")
    _run_recorder(tmp_path, kit="success", baseline="failure", v12="skipped")

    assert json.loads((tmp_path / "baseline-diff.json").read_text(encoding="utf-8")) == existing
    for name in ("vm-edition-drivers.json", "vm-trim.json"):
        data = json.loads((tmp_path / name).read_text(encoding="utf-8"))
        assert data["status"] == "skipped"
        assert data["upstream_step"] == "vm_baseline"


def test_vm_install_workflow_wires_nbd_client_and_skipped_recorder():
    text = WORKFLOW.read_text(encoding="utf-8")
    assert "nbd-client" in text
    assert "id: vm_kit" in text
    assert "id: vm_baseline" in text
    assert "id: vm_v12" in text
    assert "tests/ci/record-skipped-vm-results.py" in text
    assert text.index("record-skipped-vm-results.py") < text.index("make-report.py")
