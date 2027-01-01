#!/usr/bin/env python3
"""Compare a kit VM install result JSON against a stock untouched ISO baseline JSON.

The diff PASSes only when BOTH sides passed with positive evidence
(setupcomplete.log or first-logon.log) and the kit shows no regression against
the baseline. If either side failed, timed out, or lacks evidence, the diff FAILS.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from importlib import util as _ilu

_spec = _ilu.spec_from_file_location("vm_verdict", Path(__file__).resolve().parent / "vm-verdict.py")
_vm = _ilu.module_from_spec(_spec)
assert _spec.loader is not None
_spec.loader.exec_module(_vm)


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8-sig"))


def main() -> int:
    ap = argparse.ArgumentParser(description="Diff kit VM install result against stock ISO baseline")
    ap.add_argument("--baseline", type=Path, required=True)
    ap.add_argument("--kit", type=Path, required=True)
    ap.add_argument("--json-out", type=Path, required=True)
    ap.add_argument("--md-out", type=Path, default=None)
    args = ap.parse_args()

    failures: list[str] = []
    notes: list[str] = []

    try:
        base = load_json(args.baseline)
    except Exception as exc:  # missing or unreadable baseline is a failure
        base = {}
        failures.append(f"Baseline result unreadable: {args.baseline} ({exc})")
    try:
        kit = load_json(args.kit)
    except Exception as exc:
        kit = {}
        failures.append(f"Kit result unreadable: {args.kit} ({exc})")

    base_ok, base_problems = _vm.evidence_ok(base)
    kit_ok, kit_problems = _vm.evidence_ok(kit)
    if not base_ok:
        failures.append("Baseline did not pass with evidence: " + "; ".join(base_problems))
    if not kit_ok:
        failures.append("Kit did not pass with evidence: " + "; ".join(kit_problems))

    base_boot = bool(base.get("boot_ok"))
    kit_boot = bool(kit.get("boot_ok"))
    if base_boot and not kit_boot:
        failures.append("Boot regression: stock baseline booted but kit ISO did not.")

    base_setup = bool(base.get("setup_ok"))
    kit_setup = bool(kit.get("setup_ok"))
    if base_setup and not kit_setup:
        failures.append("Setup regression: stock baseline completed setup but kit ISO failed.")

    base_dur = float(base.get("duration_sec", 0) or 0)
    kit_dur = float(kit.get("duration_sec", 0) or 0)
    dur_delta = round(kit_dur - base_dur, 1)
    if base_dur > 0 and kit_dur > base_dur * 2.5 and dur_delta > 600:
        notes.append(f"Kit install took +{dur_delta}s longer than baseline ({kit_dur}s vs {base_dur}s).")

    base_err = int(base.get("setuperr_lines", 0) or 0)
    kit_err = int(kit.get("setuperr_lines", 0) or 0)
    if kit_err > base_err:
        notes.append(
            f"Windows Panther setuperr.log line count: baseline={base_err}, kit={kit_err}. "
            "A baseline that never reached Setup records 0 lines, so this count alone is not a regression."
        )

    status = "fail" if failures else "pass"
    diff = {
        "suite": "baseline-diff",
        "baseline_label": "stock media + test-only answer file",
        "status": status,
        "engine": kit.get("engine", "unknown"),
        "baseline": {
            "status": base.get("status", "missing"),
            "boot_ok": base_boot,
            "setup_ok": base_setup,
            "timed_out": bool(base.get("timed_out", False)),
            "duration_sec": base_dur,
            "setuperr_lines": base_err,
            "setupcomplete_log_present": bool(base.get("setupcomplete_log_present")),
            "first_logon_log_present": bool(base.get("first_logon_log_present")),
        },
        "kit": {
            "status": kit.get("status", "missing"),
            "boot_ok": kit_boot,
            "setup_ok": kit_setup,
            "timed_out": bool(kit.get("timed_out", False)),
            "duration_sec": kit_dur,
            "setuperr_lines": kit_err,
            "setupcomplete_log_present": bool(kit.get("setupcomplete_log_present")),
            "first_logon_log_present": bool(kit.get("first_logon_log_present")),
        },
        "duration_delta_sec": dur_delta,
        "regressions": failures,
        "notes": notes,
    }

    args.json_out.parent.mkdir(parents=True, exist_ok=True)
    args.json_out.write_text(json.dumps(diff, indent=2) + "\n", encoding="utf-8")

    if args.md_out:
        md = [
            f"# Baseline Diff ({diff['engine']})",
            "",
            "- **Baseline:** stock media + test-only answer file",
            "",
            f"- **Status:** {status.upper()}",
            f"- **Baseline:** status={diff['baseline']['status']} setup_ok={base_setup} timed_out={diff['baseline']['timed_out']}",
            f"- **Kit:** status={diff['kit']['status']} setup_ok={kit_setup} timed_out={diff['kit']['timed_out']}",
            f"- **Duration:** baseline={base_dur}s | kit={kit_dur}s (delta {dur_delta:+.1f}s)",
            f"- **setuperr.log lines:** baseline={base_err} | kit={kit_err}",
            "",
        ]
        if failures:
            md.append("## Failures")
            md.extend(f"- {f}" for f in failures)
            md.append("")
        if notes:
            md.append("## Notes")
            md.extend(f"- {n}" for n in notes)
            md.append("")
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text("\n".join(md), encoding="utf-8")

    print(f"[baseline-diff] {status.upper()} (failures={len(failures)}, delta={dur_delta:+.1f}s)")
    return 0 if status == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
