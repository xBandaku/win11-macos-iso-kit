#!/usr/bin/env python3
"""Verdict logic for the VM install harness (tests/ci/run-vm-install.sh).

PASS requires first-logon evidence: first-logon.log or the kit marker
state/first-logon.done. For the stock baseline, the test-only answer file writes
C:\\Windows\\Temp\\baseline-first-logon.marker, which the harness reports as
first-logon evidence. The baseline answer file also schedules a guest shutdown after that
marker is written. A baseline PASS means stock Windows reached first logon and the
marker was read; it does not test kit customization.

SetupComplete alone is PASS-pending, not PASS. A timeout, missing first-logon
evidence, or a QEMU error is FAIL. Standard library only.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def _truthy(value: object) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return value.strip().lower() in {"1", "true", "yes", "pass"}
    return False


def judge(
    *,
    timed_out: bool,
    qemu_exit: int,
    setupcomplete: bool,
    first_logon: bool,
    expected_driver: str | None = None,
    driver_evidence: bool = False,
    reboot_into_media: bool = False,
    oobe_stuck_page: str | None = None,
    guest_crash: str | None = None,
    boot_ok: bool | None = None,
    no_bootable_device: bool = False,
) -> tuple[str, list[str]]:
    reasons: list[str] = []
    if no_bootable_device:
        reasons.append("no-bootable-device: firmware reported 'No bootable option or device was found'; Windows did not boot")
    if boot_ok is False and not no_bootable_device:
        reasons.append("boot not detected: neither Windows Setup nor a later Windows stage was detected")
    if guest_crash:
        reasons.append(f"guest crashed: {guest_crash}")
    if reboot_into_media:
        reasons.append("reboot-into-media: Setup rebooted into the installation media instead of the installed disk")
    if timed_out:
        if oobe_stuck_page:
            reasons.append(f"timeout: VM timed out stuck on OOBE page '{oobe_stuck_page}' before first-logon evidence appeared")
        else:
            reasons.append("timeout: VM was stopped by the harness timeout before first-logon evidence appeared")
    if qemu_exit not in (0,):
        reasons.append(f"qemu exited with status {qemu_exit}")
    if expected_driver and not driver_evidence:
        reasons.append(f"expected driver {expected_driver} not found in setupact.log")
    if reasons:
        return "fail", reasons
    if first_logon:
        return "pass", []
    if setupcomplete:
        return "pass-pending", [
            "setupcomplete.log is present but first-logon evidence is missing; not a PASS"
        ]
    return "fail", ["missing evidence: first-logon evidence was not found"]


def evidence_ok(result: dict) -> tuple[bool, list[str]]:
    """Check a result JSON for a genuine pass with first-logon evidence."""
    problems: list[str] = []
    status = str(result.get("status", "missing")).lower()
    if status != "pass":
        problems.append(f"status={status}")
    if _truthy(result.get("timed_out", False)):
        problems.append("timed_out=true")
    if "boot_ok" in result and not _truthy(result.get("boot_ok")):
        problems.append("boot_ok=false")
    if not _truthy(result.get("first_logon_log_present")) and not _truthy(result.get("first_logon_marker_present")):
        problems.append("no first-logon evidence")
    return (not problems), problems


def judge_completion(status: str, reasons: list[str], *, done: bool, failed: bool) -> tuple[str, list[str]]:
    if failed or not done:
        kept = [] if status != "fail" else list(reasons)
        kept.append("first-logon.failed is present" if failed else "missing evidence: first-logon.done was not found offline")
        return "fail", kept
    return status, list(reasons)


def main() -> int:
    ap = argparse.ArgumentParser(description="Decide VM install pass/fail from collected evidence")
    ap.add_argument("--timed-out", type=int, default=0)
    ap.add_argument("--qemu-exit", type=int, default=0)
    ap.add_argument("--setupcomplete", type=int, default=0)
    ap.add_argument("--first-logon", type=int, default=0)
    ap.add_argument("--expected-driver", default="")
    ap.add_argument("--driver-evidence", type=int, default=0)
    ap.add_argument("--reboot-into-media", type=int, default=0)
    ap.add_argument("--oobe-stuck-page", default="")
    ap.add_argument("--guest-crash", default="")
    ap.add_argument("--boot-ok", type=int, choices=[0, 1], default=None)
    ap.add_argument("--no-bootable-device", type=int, default=0)
    ap.add_argument("--json-out", type=Path, default=None, help="Optional path to write the verdict JSON")
    ap.add_argument("--require-completion-markers", action="store_true")
    ap.add_argument("--completion-done", type=int, default=0)
    ap.add_argument("--completion-failed", type=int, default=0)
    args = ap.parse_args()

    status, reasons = judge(
        timed_out=bool(args.timed_out),
        qemu_exit=args.qemu_exit,
        setupcomplete=bool(args.setupcomplete),
        first_logon=bool(args.first_logon),
        expected_driver=args.expected_driver or None,
        driver_evidence=bool(args.driver_evidence),
        reboot_into_media=bool(args.reboot_into_media),
        oobe_stuck_page=(args.oobe_stuck_page or None),
        guest_crash=(args.guest_crash or None),
        boot_ok=(None if args.boot_ok is None else bool(args.boot_ok)),
        no_bootable_device=bool(args.no_bootable_device),
    )
    if args.require_completion_markers:
        status, reasons = judge_completion(status, reasons, done=bool(args.completion_done), failed=bool(args.completion_failed))
    payload = {"status": status, "reasons": reasons}
    if args.json_out:
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(payload))
    return 0 if status == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
