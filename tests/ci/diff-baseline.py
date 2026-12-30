#!/usr/bin/env python3
"""Compare a kit VM install result JSON against a stock untouched ISO baseline JSON."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def main() -> int:
    ap = argparse.ArgumentParser(description="Diff kit VM install result against stock ISO baseline")
    ap.add_argument("--baseline", type=Path, required=True)
    ap.add_argument("--kit", type=Path, required=True)
    ap.add_argument("--json-out", type=Path, required=True)
    ap.add_argument("--md-out", type=Path, default=None)
    args = ap.parse_args()

    base = load_json(args.baseline)
    kit = load_json(args.kit)

    regressions: list[str] = []
    notes: list[str] = []

    base_boot = bool(base.get("boot_ok"))
    kit_boot = bool(kit.get("boot_ok"))
    if base_boot and not kit_boot:
        regressions.append("Boot regression: stock baseline booted cleanly but kit ISO did not.")

    base_setup = bool(base.get("setup_ok"))
    kit_setup = bool(kit.get("setup_ok"))
    if base_setup and not kit_setup:
        regressions.append("Setup regression: stock baseline completed setup but kit ISO failed.")

    base_dur = float(base.get("duration_sec", 0) or 0)
    kit_dur = float(kit.get("duration_sec", 0) or 0)
    dur_delta = round(kit_dur - base_dur, 1)
    if base_dur > 0 and kit_dur > base_dur * 2.5 and dur_delta > 600:
        notes.append(f"Kit install took +{dur_delta}s longer than baseline ({kit_dur}s vs {base_dur}s).")

    base_err = int(base.get("setuperr_lines", 0) or 0)
    kit_err = int(kit.get("setuperr_lines", 0) or 0)
    if kit_err > base_err:
        regressions.append(f"Windows Panther setuperr.log grew from {base_err} (baseline) to {kit_err} (kit).")

    kit_setupcomplete = bool(kit.get("setupcomplete_log_present"))
    kit_firstlogon = bool(kit.get("first_logon_log_present"))
    if kit_setup and not kit_setupcomplete:
        regressions.append("Kit SetupComplete log missing after setup.")
    if kit_setup and not kit_firstlogon:
        notes.append("Kit first-logon.log not yet present (verify auto-logon completed before shutdown).")

    diff = {
        "suite": "baseline-diff",
        "status": "fail" if regressions else "pass",
        "engine": kit.get("engine", "unknown"),
        "baseline": {
            "boot_ok": base_boot,
            "setup_ok": base_setup,
            "duration_sec": base_dur,
            "setuperr_lines": base_err,
        },
        "kit": {
            "boot_ok": kit_boot,
            "setup_ok": kit_setup,
            "duration_sec": kit_dur,
            "setuperr_lines": kit_err,
            "setupcomplete_log_present": kit_setupcomplete,
            "first_logon_log_present": kit_firstlogon,
        },
        "duration_delta_sec": dur_delta,
        "regressions": regressions,
        "notes": notes,
    }

    args.json_out.parent.mkdir(parents=True, exist_ok=True)
    args.json_out.write_text(json.dumps(diff, indent=2) + "\n", encoding="utf-8")

    md = [
        f"# Baseline Diff ({diff['engine']})",
        "",
        f"- **Status:** {diff['status'].upper()}",
        f"- **Boot:** baseline={base_boot} | kit={kit_boot}",
        f"- **Setup:** baseline={base_setup} | kit={kit_setup}",
        f"- **Duration:** baseline={base_dur}s | kit={kit_dur}s (delta {dur_delta:+.1f}s)",
        f"- **setuperr.log lines:** baseline={base_err} | kit={kit_err}",
        f"- **Kit logs:** setupcomplete.log={kit_setupcomplete}, first-logon.log={kit_firstlogon}",
        "",
    ]
    if regressions:
        md.append("## Regressions")
        md.extend(f"- {r}" for r in regressions)
        md.append("")
    if notes:
        md.append("## Notes")
        md.extend(f"- {n}" for n in notes)
        md.append("")

    if args.md_out:
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text("\n".join(md), encoding="utf-8")

    print(f"[baseline-diff] {diff['status'].upper()} (regressions={len(regressions)}, delta={dur_delta:+.1f}s)")
    return 1 if regressions else 0


if __name__ == "__main__":
    sys.exit(main())
