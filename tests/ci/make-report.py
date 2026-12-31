#!/usr/bin/env python3
"""Per-build QA test report generator (Markdown + JSON).

Refuses to write into any directory containing Windows image files (.iso/.wim/.esd/.swm).
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

FORBIDDEN_EXTS = {".iso", ".wim", ".esd", ".swm"}


def assert_safe_output_dir(out_dir: Path) -> None:
    resolved = out_dir.resolve()
    if any(part.lower() == "iso-cache" for part in resolved.parts):
        raise ValueError(f"Refusing to write report inside iso-cache directory: {resolved}")
    if resolved.exists():
        for p in resolved.rglob("*"):
            if p.is_file() and p.suffix.lower() in FORBIDDEN_EXTS:
                raise ValueError(
                    f"Refusing to write report into directory containing Windows image file: {p}"
                )


def git_meta(repo_root: Path) -> dict:
    meta = {"commit": "unknown", "branch": "unknown", "dirty": None}
    try:
        sha = subprocess.check_output(["git", "-C", str(repo_root), "rev-parse", "HEAD"], text=True, stderr=subprocess.DEVNULL).strip()
        branch = subprocess.check_output(["git", "-C", str(repo_root), "rev-parse", "--abbrev-ref", "HEAD"], text=True, stderr=subprocess.DEVNULL).strip()
        dirty = bool(subprocess.check_output(["git", "-C", str(repo_root), "status", "--porcelain"], text=True, stderr=subprocess.DEVNULL).strip())
        meta.update({"commit": sha, "branch": branch, "dirty": dirty})
    except Exception:
        pass
    return meta


def load_optional_json(path: Path | None) -> dict | None:
    if path is None or not path.is_file():
        return None
    return json.loads(path.read_text(encoding="utf-8-sig"))


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate per-build QA Markdown + JSON report")
    ap.add_argument("--output-dir", type=Path, required=True)
    ap.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--build-id", default=time.strftime("%Y%m%d-%H%M%SZ", time.gmtime()))
    ap.add_argument("--engine", default="unknown")
    ap.add_argument("--source-iso-sha256", default="not-provided")
    ap.add_argument("--output-iso-sha256", default="not-provided")
    ap.add_argument("--suite-json", type=Path, action="append", default=[], help="Suite result JSON(s)")
    ap.add_argument("--vm-json", type=Path, default=None)
    ap.add_argument("--baseline-diff-json", type=Path, default=None)
    ap.add_argument(
        "--require-json",
        type=Path,
        action="append",
        default=[],
        help="A result JSON that must exist and load; a missing one makes the report FAIL",
    )
    args = ap.parse_args()

    try:
        assert_safe_output_dir(args.output_dir)
    except ValueError as exc:
        print(f"[make-report] ERROR: {exc}", file=sys.stderr)
        return 2

    args.output_dir.mkdir(parents=True, exist_ok=True)
    suites = []
    for sj in args.suite_json:
        data = load_optional_json(sj)
        if data is not None:
            suites.append(data)

    vm_result = load_optional_json(args.vm_json)
    baseline_diff = load_optional_json(args.baseline_diff_json)

    missing_required = sorted(str(p) for p in args.require_json if load_optional_json(p) is None)
    for m in missing_required:
        print(f"[make-report] REQUIRED result missing: {m}", file=sys.stderr)
    any_fail = any(str(s.get("status", "")).lower() == "fail" for s in suites)
    if missing_required:
        any_fail = True
    any_skipped = any(str(s.get("status", "")).lower() == "skipped" for s in suites)
    if vm_result and vm_result.get("status") == "fail":
        any_fail = True
    if baseline_diff and baseline_diff.get("status") == "fail":
        any_fail = True

    report = {
        "build_id": args.build_id,
        "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "overall_status": "fail" if any_fail else ("skipped" if any_skipped else "pass"),
        "inputs": {
            "engine": args.engine,
            "source_iso_sha256": args.source_iso_sha256,
            "output_iso_sha256": args.output_iso_sha256,
            "git": git_meta(args.repo_root.resolve()),
        },
        "suites": suites,
        "vm_install": vm_result,
        "missing_required_results": missing_required,
        "baseline_diff": baseline_diff,
    }

    json_path = args.output_dir / "build-report.json"
    md_path = args.output_dir / "build-report.md"
    json_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    bt = chr(96)
    git_info = report["inputs"]["git"]
    md = [
        f"# Win11 macOS-Edition Per-Build QA Report ({args.build_id})",
        "",
        f"- **Overall Status:** {bt}{report['overall_status'].upper()}{bt}",
        f"- **Generated (UTC):** {report['generated_utc']}",
        f"- **Builder Engine:** {bt}{args.engine}{bt}",
        f"- **Source ISO SHA-256:** {bt}{args.source_iso_sha256}{bt}",
        f"- **Output ISO SHA-256:** {bt}{args.output_iso_sha256}{bt}",
        f"- **Git:** branch {bt}{git_info['branch']}{bt}, commit {bt}{git_info['commit']}{bt}",
        "",
        "## Test Suites",
        "",
        "| Suite | Status | Details |",
        "| --- | --- | --- |",
    ]
    for s in suites:
        name = s.get("suite", "unnamed")
        st = str(s.get("status", "unknown")).upper()
        counts = s.get("counts")
        detail = json.dumps(counts) if counts else s.get("reason", "")
        md.append(f"| {name} | {st} | {detail} |")
    if not suites:
        md.append("| (none) | - | No suite JSON files supplied |")
    md.append("")

    if vm_result:
        md.extend([
            "## VM Install Result",
            "",
            f"- **Status:** {str(vm_result.get('status', 'unknown')).upper()}",
            f"- **Boot OK:** {vm_result.get('boot_ok')}",
            f"- **Setup OK:** {vm_result.get('setup_ok')}",
            f"- **Duration:** {vm_result.get('duration_sec')}s",
            "",
        ])

    if baseline_diff:
        md.extend([
            "## Baseline Diff (Kit vs stock media + test-only answer file)",
            "",
            f"- **Status:** {str(baseline_diff.get('status', 'unknown')).upper()}",
            f"- **Duration Delta:** {baseline_diff.get('duration_delta_sec')}s",
            f"- **Regressions:** {len(baseline_diff.get('regressions', []))}",
            "",
        ])
        for r in baseline_diff.get("regressions", []):
            md.append(f"- REGRESSION: {r}")

    md_path.write_text("\n".join(md) + "\n", encoding="utf-8")
    print(f"[make-report] Wrote {md_path} and {json_path} (overall={report['overall_status'].upper()})")
    return 1 if (any_fail or any_skipped) else 0


if __name__ == "__main__":
    sys.exit(main())
