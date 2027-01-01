#!/usr/bin/env python3
"""Guard: fail if any Windows image files (.iso/.wim/.esd/.swm) exist in a path or git index."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

FORBIDDEN_EXTS = {".iso", ".wim", ".esd", ".swm"}
REQUIRED_GITIGNORE = ["*.iso", "*.wim", "*.esd", "*.swm", "tests/fixtures/real-boot/"]


def scan_dir(root: Path, skip_dirs: set[str]) -> list[str]:
    hits: list[str] = []
    if not root.exists():
        return hits
    for p in root.rglob("*"):
        if any(part in skip_dirs for part in p.parts):
            continue
        if p.is_file() and p.suffix.lower() in FORBIDDEN_EXTS:
            hits.append(str(p))
    return sorted(hits)


def scan_git_tracked(repo_root: Path) -> tuple[bool, list[str]]:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "ls-files", "-z"],
        capture_output=True,
    )
    if proc.returncode != 0:
        return False, []
    hits: list[str] = []
    for raw in proc.stdout.split(b"\x00"):
        if not raw:
            continue
        rel = raw.decode("utf-8", errors="replace")
        p = Path(rel)
        if p.suffix.lower() in FORBIDDEN_EXTS or rel.startswith("tests/fixtures/real-boot/"):
            hits.append(rel)
    return True, sorted(hits)


def check_gitignore(repo_root: Path) -> list[str]:
    gi = repo_root / ".gitignore"
    if not gi.is_file():
        return list(REQUIRED_GITIGNORE)
    lines = {line.strip() for line in gi.read_text(encoding="utf-8", errors="replace").splitlines()}
    return [req for req in REQUIRED_GITIGNORE if req not in lines]


def main() -> int:
    ap = argparse.ArgumentParser(description="Fail if Windows image files are present or tracked")
    ap.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--dir", dest="dirs", type=Path, action="append", default=[], help="Extra directory (e.g. artifact dir) to scan")
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args()

    repo_root = args.repo_root.resolve()
    missing_gi = check_gitignore(repo_root)
    is_git, tracked_hits = scan_git_tracked(repo_root)
    repo_fs_hits = scan_dir(repo_root, {".git", ".pytest_cache", "__pycache__"})
    extra_hits: dict[str, list[str]] = {}
    for d in args.dirs:
        extra_hits[str(d)] = scan_dir(d.resolve(), {".git"})

    total_violations = len(missing_gi) + len(tracked_hits) + len(repo_fs_hits) + sum(len(v) for v in extra_hits.values())
    result = {
        "suite": "no-windows-images-guard",
        "status": "pass" if total_violations == 0 else "fail",
        "is_git_repo": is_git,
        "missing_gitignore_entries": missing_gi,
        "git_tracked_forbidden_files": tracked_hits,
        "repo_forbidden_files": repo_fs_hits,
        "extra_dir_forbidden_files": extra_hits,
        "total_violations": total_violations,
    }
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")

    if total_violations:
        print(f"[no-windows-images] FAIL: {total_violations} violation(s) found", file=sys.stderr)
        if missing_gi:
            print(f"  Missing .gitignore entries: {missing_gi}", file=sys.stderr)
        if tracked_hits:
            print(f"  Git-tracked forbidden files: {tracked_hits}", file=sys.stderr)
        if repo_fs_hits:
            print(f"  Forbidden files in repo tree: {repo_fs_hits}", file=sys.stderr)
        for d, hits in extra_hits.items():
            if hits:
                print(f"  Forbidden files in {d}: {hits}", file=sys.stderr)
        return 1

    print(f"[no-windows-images] PASS: 0 forbidden Windows image files (git_repo={is_git})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
