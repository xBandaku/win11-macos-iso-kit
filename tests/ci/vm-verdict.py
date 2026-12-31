#!/usr/bin/env python3
"""Verdict logic for the VM install harness (tests/ci/run-vm-install.sh).

A PASS requires positive evidence: the VM was not stopped by the timeout, QEMU did
not exit with an error, and SetupComplete (setupcomplete.log) or a first-logon
marker (first-logon.log) was extracted from the installed disk. Anything else is
FAIL. Standard library only.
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
) -> tuple[str, list[str]]:
    reasons: list[str] = []
    if timed_out:
        reasons.append("timeout: VM was stopped by the harness timeout before install evidence appeared")
    if qemu_exit not in (0,):
        reasons.append(f"qemu exited with status {qemu_exit}")
    if not (setupcomplete or first_logon):
        reasons.append("missing evidence: neither setupcomplete.log nor first-logon.log was found")
    if expected_driver and not driver_evidence:
        reasons.append(f"expected driver {expected_driver} not found in setupact.log")
    return ("fail" if reasons else "pass"), reasons


def evidence_ok(result: dict) -> tuple[bool, list[str]]:
    """Check a result JSON for a genuine pass with positive evidence."""
    problems: list[str] = []
    status = str(result.get("status", "missing")).lower()
    if status != "pass":
        problems.append(f"status={status}")
    if _truthy(result.get("timed_out", False)):
        problems.append("timed_out=true")
    if not (
        _truthy(result.get("setupcomplete_log_present"))
        or _truthy(result.get("first_logon_log_present"))
    ):
        problems.append("no setupcomplete.log or first-logon.log evidence")
    return (not problems), problems


def main() -> int:
    ap = argparse.ArgumentParser(description="Decide VM install pass/fail from collected evidence")
    ap.add_argument("--timed-out", type=int, default=0)
    ap.add_argument("--qemu-exit", type=int, default=0)
    ap.add_argument("--setupcomplete", type=int, default=0)
    ap.add_argument("--first-logon", type=int, default=0)
    ap.add_argument("--expected-driver", default="")
    ap.add_argument("--driver-evidence", type=int, default=0)
    ap.add_argument("--json-out", type=Path, default=None, help="Optional path to write the verdict JSON")
    args = ap.parse_args()

    status, reasons = judge(
        timed_out=bool(args.timed_out),
        qemu_exit=args.qemu_exit,
        setupcomplete=bool(args.setupcomplete),
        first_logon=bool(args.first_logon),
        expected_driver=args.expected_driver or None,
        driver_evidence=bool(args.driver_evidence),
    )
    payload = {"status": status, "reasons": reasons}
    if args.json_out:
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(payload))
    return 0 if status == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
