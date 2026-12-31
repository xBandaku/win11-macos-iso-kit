#!/usr/bin/env python3
"""Regression tests for the VM install verdict and the baseline diff."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

CI = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


verdict = _load("vm_verdict", "vm-verdict.py")


def _result(**kw) -> dict:
    base = {
        "status": "pass",
        "timed_out": False,
        "setupcomplete_log_present": True,
        "first_logon_log_present": True,
        "boot_ok": True,
        "setup_ok": True,
        "duration_sec": 900,
        "setuperr_lines": 0,
    }
    base.update(kw)
    return base


def _diff(tmp_path: Path, baseline: dict, kit: dict) -> tuple[int, dict]:
    b = tmp_path / "baseline.json"
    k = tmp_path / "kit.json"
    out = tmp_path / "diff.json"
    b.write_text(json.dumps(baseline), encoding="utf-8")
    k.write_text(json.dumps(kit), encoding="utf-8")
    proc = subprocess.run(
        [sys.executable, str(CI / "diff-baseline.py"), "--baseline", str(b), "--kit", str(k),
         "--json-out", str(out), "--md-out", str(tmp_path / "diff.md")],
        capture_output=True, text=True, check=False,
    )
    return proc.returncode, json.loads(out.read_text(encoding="utf-8"))


def test_timeout_is_fail_even_with_logs() -> None:
    status, reasons = verdict.judge(timed_out=True, qemu_exit=0, setupcomplete=True, first_logon=True)
    assert status == "fail"
    assert any("timeout" in r for r in reasons)


def test_missing_logs_is_fail() -> None:
    status, reasons = verdict.judge(timed_out=False, qemu_exit=0, setupcomplete=False, first_logon=False)
    assert status == "fail"
    assert any("missing evidence" in r for r in reasons)


def test_nonzero_qemu_exit_is_fail() -> None:
    status, _ = verdict.judge(timed_out=False, qemu_exit=1, setupcomplete=True, first_logon=False)
    assert status == "fail"


def test_setupcomplete_only_is_not_pass() -> None:
    status, reasons = verdict.judge(timed_out=False, qemu_exit=0, setupcomplete=True, first_logon=False)
    assert status == "pass-pending"
    assert status != "pass"
    assert any("first-logon" in r for r in reasons)


def test_first_logon_passes() -> None:
    assert verdict.judge(timed_out=False, qemu_exit=0, setupcomplete=False, first_logon=True)[0] == "pass"
    assert verdict.judge(timed_out=False, qemu_exit=0, setupcomplete=True, first_logon=True)[0] == "pass"


def test_expected_driver_missing_is_fail() -> None:
    status, _ = verdict.judge(
        timed_out=False, qemu_exit=0, setupcomplete=True, first_logon=True,
        expected_driver="win11macos_qa_dummy.inf", driver_evidence=False,
    )
    assert status == "fail"


def test_cli_exit_codes(tmp_path: Path) -> None:
    cli = str(CI / "vm-verdict.py")
    pending = subprocess.run([sys.executable, cli, "--setupcomplete", "1"], capture_output=True, text=True)
    assert pending.returncode == 1
    assert "pass-pending" in pending.stdout
    ok = subprocess.run([sys.executable, cli, "--first-logon", "1"], capture_output=True, text=True)
    assert ok.returncode == 0
    timeout = subprocess.run([sys.executable, cli, "--setupcomplete", "1", "--timed-out", "1"], capture_output=True, text=True)
    assert timeout.returncode == 1
    missing = subprocess.run([sys.executable, cli], capture_output=True, text=True)
    assert missing.returncode == 1


def test_diff_fails_when_baseline_failed_and_kit_passed(tmp_path: Path) -> None:
    rc, diff = _diff(
        tmp_path,
        _result(status="fail", timed_out=True, setupcomplete_log_present=False, first_logon_log_present=False, setup_ok=False),
        _result(),
    )
    assert rc == 1
    assert diff["status"] == "fail"
    assert any("Baseline did not pass" in f for f in diff["regressions"])


def test_diff_fails_when_kit_failed_and_baseline_passed(tmp_path: Path) -> None:
    rc, diff = _diff(
        tmp_path,
        _result(),
        _result(status="fail", timed_out=True, setupcomplete_log_present=False, first_logon_log_present=False, setup_ok=False),
    )
    assert rc == 1
    assert diff["status"] == "fail"
    assert any("Kit did not pass" in f for f in diff["regressions"])


def test_diff_fails_when_both_failed_like_run_52861881944(tmp_path: Path) -> None:
    failed = _result(status="fail", setupcomplete_log_present=False, first_logon_log_present=False,
                     setup_ok=False, duration_sec=2404)
    rc, diff = _diff(tmp_path, failed, failed)
    assert rc == 1
    assert diff["status"] == "fail"


def test_diff_fails_when_status_pass_but_evidence_missing(tmp_path: Path) -> None:
    rc, diff = _diff(
        tmp_path,
        _result(setupcomplete_log_present=False, first_logon_log_present=False),
        _result(),
    )
    assert rc == 1
    assert diff["status"] == "fail"


def test_diff_passes_only_when_both_pass_with_evidence(tmp_path: Path) -> None:
    rc, diff = _diff(tmp_path, _result(), _result(setupcomplete_log_present=False))
    assert rc == 0
    assert diff["status"] == "pass"


def test_diff_missing_file_fails(tmp_path: Path) -> None:
    k = tmp_path / "kit.json"
    k.write_text(json.dumps(_result()), encoding="utf-8")
    out = tmp_path / "diff.json"
    proc = subprocess.run(
        [sys.executable, str(CI / "diff-baseline.py"), "--baseline", str(tmp_path / "nope.json"),
         "--kit", str(k), "--json-out", str(out)],
        capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 1
    assert json.loads(out.read_text(encoding="utf-8"))["status"] == "fail"


def test_timeout_names_stuck_oobe_page() -> None:
    status, reasons = verdict.judge(
        timed_out=True,
        qemu_exit=0,
        setupcomplete=True,
        first_logon=False,
        oobe_stuck_page="oobe-privacy",
    )
    assert status == "fail"
    assert any("oobe-privacy" in r for r in reasons), reasons

def test_guest_crash_fails_verdict() -> None:
    status, reasons = verdict.judge(
        timed_out=False,
        qemu_exit=0,
        setupcomplete=False,
        first_logon=False,
        guest_crash="SYSTEM_SERVICE_EXCEPTION (0x3B)",
    )
    assert status == "fail"
    assert any("guest crashed: SYSTEM_SERVICE_EXCEPTION (0x3B)" in r for r in reasons), reasons
    proc = subprocess.run(
        [sys.executable, str(CI / "vm-verdict.py"), "--guest-crash", "SYSTEM_SERVICE_EXCEPTION (0x3B)"],
        capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 1
    payload = json.loads(proc.stdout)
    assert payload["status"] == "fail"
    assert any("guest crashed: SYSTEM_SERVICE_EXCEPTION (0x3B)" in r for r in payload["reasons"]), payload
