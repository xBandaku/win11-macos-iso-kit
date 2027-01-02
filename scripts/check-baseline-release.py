#!/usr/bin/env python3
"""Reject test-only baseline answer content outside tests/ci, and symlinked answer files."""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

NAME = "baseline-" + "autounattend.xml"
SIGNATURE = "qa-test-only-" + "baseline"
MARKER = "baseline-first-" + "logon.marker"
SHUTDOWN_NOTE = "first logon reached;" + " shutting down"
SHUTDOWN_CMD = re.compile(
    r"""shutdown(?:\.exe)?["']?\s+["']?/s\b""",
    re.IGNORECASE,
)
ANSWER_NAMES = {"autounattend.xml", "unattend.xml", NAME}
SKIP_DIRS = {".git", "__pycache__", ".pytest_cache", "artifacts", "iso-cache", "node_modules", ".venv"}


def decode(data: bytes) -> str:
    if data.startswith(b"\xff\xfe"):
        return data.decode("utf-16-le", errors="replace")
    if data.startswith(b"\xfe\xff"):
        return data.decode("utf-16-be", errors="replace")
    if b"\x00" in data[:64]:
        try:
            return data.decode("utf-16-le", errors="replace")
        except Exception:
            pass
    return data.decode("utf-8", errors="replace")


def scan(root: Path) -> list[str]:
    findings: list[str] = []
    for path in root.rglob("*"):
        rel = path.relative_to(root).as_posix()
        parts = rel.split("/")
        if any(part in SKIP_DIRS for part in parts):
            continue
        if rel.startswith("tests/fixtures/real-boot/") or rel == "tests/fixtures/real-boot":
            continue
        base = path.name.lower()
        if path.is_symlink():
            if base in ANSWER_NAMES or base == NAME:
                findings.append(f"{rel}: symlinked answer file")
            else:
                findings.append(f"{rel}: symlink or reparse point")
            continue
        if not path.is_file():
            continue
        if base == NAME and rel != "tests/ci/fixtures/" + NAME:
            findings.append(f"{rel}: test-only baseline answer file outside tests/ci/fixtures")
        if rel.startswith("tests/ci/"):
            continue
        if rel == "checksums.sha256":
            continue
        try:
            text = decode(path.read_bytes()).lower()
        except OSError as exc:
            findings.append(f"{rel}: unreadable ({exc})")
            continue
        if NAME in text or SIGNATURE in text or MARKER in text or SHUTDOWN_NOTE in text:
            findings.append(f"{rel}: test-only baseline content outside tests/ci")
        if rel.startswith("iso-overlay/") and SHUTDOWN_CMD.search(text):
            findings.append(f"{rel}: test-only baseline shutdown command in release overlay")
    return findings


def scan_overlay(overlay: Path) -> list[str]:
    """Scan a custom overlay as release content without the kit-root exemptions."""
    findings: list[str] = []
    if overlay.is_symlink():
        return [f"overlay {overlay}: symlink or reparse point"]
    if not overlay.is_dir():
        return [f"overlay {overlay}: overlay directory not found"]
    for path in sorted(overlay.rglob("*")):
        rel = path.relative_to(overlay).as_posix()
        label = f"overlay/{rel}"
        base = path.name.lower()
        if path.is_symlink():
            if base in ANSWER_NAMES or base == NAME:
                findings.append(f"{label}: symlinked answer file")
            else:
                findings.append(f"{label}: symlink or reparse point")
            continue
        if path.is_dir():
            continue
        if not path.is_file():
            findings.append(f"{label}: unsupported file type")
            continue
        if base == NAME:
            findings.append(f"{label}: test-only baseline answer file outside tests/ci/fixtures")
        try:
            text = decode(path.read_bytes()).lower()
        except OSError as exc:
            findings.append(f"{label}: unreadable ({exc})")
            continue
        if NAME in text or SIGNATURE in text or MARKER in text or SHUTDOWN_NOTE in text:
            findings.append(f"{label}: test-only baseline content outside tests/ci")
        if SHUTDOWN_CMD.search(text):
            findings.append(f"{label}: test-only baseline shutdown command in release overlay")
    return findings


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    ap.add_argument("--overlay", type=Path, default=None, help="Custom overlay directory to scan as release content")
    args = ap.parse_args()
    findings = scan(args.root.resolve())
    if args.overlay is not None:
        default = args.root.resolve() / "iso-overlay"
        overlay = args.overlay
        absolute = overlay.absolute()
        if overlay.is_symlink() or absolute.parent.resolve() / absolute.name != default:
            findings.extend(scan_overlay(overlay))
    if findings:
        for item in findings:
            print(item, file=sys.stderr)
        return 1
    print("[baseline-release-guard] PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
