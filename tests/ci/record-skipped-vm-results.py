#!/usr/bin/env python3
"""Record explicit skipped JSON results for downstream VM CI steps that did not run
because an upstream VM step failed.

Never writes a stub for a step that actually executed (outcome != 'skipped'), so
make-report.py --require-json still fails if a step ran and failed to produce its JSON.
"""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path


def _write_if_missing(path: Path, payload: dict) -> bool:
    if path.exists():
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return True


def record_skipped_results(
    report_dir: Path,
    *,
    vm_kit_outcome: str,
    vm_baseline_outcome: str,
    vm_v12_outcome: str,
) -> list[str]:
    written: list[str] = []
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    kit_out = (vm_kit_outcome or "").strip().lower()
    base_out = (vm_baseline_outcome or "").strip().lower()
    v12_out = (vm_v12_outcome or "").strip().lower()

    if base_out == "skipped" and kit_out != "success":
        p = report_dir / "baseline-diff.json"
        if _write_if_missing(p, {
            "suite": "baseline-diff",
            "status": "skipped",
            "reason": f"not run because upstream vm_kit step outcome was '{kit_out or 'unknown'}'",
            "upstream_step": "vm_kit",
            "upstream_outcome": kit_out or "unknown",
            "timestamp_utc": ts,
        }):
            written.append(str(p))

    if v12_out == "skipped" and (kit_out != "success" or base_out != "success"):
        blocker = "vm_kit" if kit_out != "success" else "vm_baseline"
        blocker_out = kit_out if blocker == "vm_kit" else base_out
        for fname, suite_name in (
            ("vm-edition-drivers.json", "vm-install-edition-drivers"),
            ("vm-trim.json", "vm-install-trim-editions"),
        ):
            p = report_dir / fname
            if _write_if_missing(p, {
                "suite": suite_name,
                "status": "skipped",
                "reason": f"not run because upstream {blocker} step outcome was '{blocker_out or 'unknown'}'",
                "upstream_step": blocker,
                "upstream_outcome": blocker_out or "unknown",
                "timestamp_utc": ts,
            }):
                written.append(str(p))

    return written


def main() -> int:
    ap = argparse.ArgumentParser(description="Record skipped downstream VM CI JSON results when an upstream step failed")
    ap.add_argument("--report-dir", type=Path, required=True)
    ap.add_argument("--vm-kit-outcome", default="")
    ap.add_argument("--vm-baseline-outcome", default="")
    ap.add_argument("--vm-v12-outcome", default="")
    args = ap.parse_args()

    written = record_skipped_results(
        args.report_dir,
        vm_kit_outcome=args.vm_kit_outcome,
        vm_baseline_outcome=args.vm_baseline_outcome,
        vm_v12_outcome=args.vm_v12_outcome,
    )
    for w in written:
        print(f"[record-skipped-vm-results] Recorded skipped result: {w}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
