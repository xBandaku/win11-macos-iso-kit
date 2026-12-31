#!/usr/bin/env python3
"""Fail if the test-only baseline answer file leaks into the kit.

The baseline answer file lives only under tests/ci/fixtures/ and is attached to
the baseline VM as a separate drive. Only four exact test paths may contain its
filename or its content signature QA-TEST-ONLY-BASELINE-AUTOUNATTEND.
"""

from __future__ import annotations

import argparse
import json
import sys
import zipfile
from pathlib import Path

SIGNATURE = "QA-TEST-ONLY-BASELINE-AUTOUNATTEND"
FORBIDDEN_NAMES = {"baseline-autounattend.xml"}
SCAN_DIRS = ("scripts", "iso-overlay")
DEFAULT_ZIPS = ("artifacts/win11-macos-iso-kit.zip",)
ALLOWED_PATHS = frozenset({
    "tests/ci/fixtures/baseline-autounattend.xml",
    "tests/ci/check-baseline-answer-file.py",
    "tests/ci/test_baseline_answer_file_guard.py",
    "tests/ci/make-baseline-answer-iso.sh",
})
# These are kit directories, never a wrapping folder around the whole kit.
KIT_DIRS = frozenset({".git", ".github", "assets", "driver-app", "iso-overlay", "scripts", "sources", "tests"})


def _decode(data: bytes) -> str:
    if data.startswith(b"\xff\xfe") or data.startswith(b"\xfe\xff"):
        return data.decode("utf-16", errors="replace")
    return data.decode("utf-8", errors="replace")


def normalize(name: str) -> str:
    return name.replace("\\", "/")


def zip_prefix(names: list[str]) -> str:
    """Return the single top-level folder that wraps every zip member, if any."""
    tops: set[str] = set()
    for raw in names:
        name = normalize(raw)
        if "/" not in name:
            return ""
        tops.add(name.split("/", 1)[0])
    if len(tops) != 1:
        return ""
    top = next(iter(tops))
    if not top or top in {".", ".."} or top.lower() in KIT_DIRS:
        return ""
    return top + "/"


def is_allowed(rel: str) -> bool:
    parts = rel.split("/")
    if len(parts) < 2:
        return False
    if any(part.lower() in {"iso-overlay", "scripts"} for part in parts[:-1]):
        return False
    return rel in ALLOWED_PATHS


def check_entry(rel: str, display: str, read_content, directory: bool = False) -> list[str]:
    if is_allowed(rel):
        return []
    base = rel.rstrip("/").split("/")[-1].lower()
    if base in FORBIDDEN_NAMES:
        return [f"{display}: forbidden filename"]
    if directory:
        return []
    try:
        text = _decode(read_content())
    except Exception as exc:  # unreadable content is a failure, not a pass
        return [f"{display}: unreadable ({exc})"]
    if SIGNATURE in text:
        return [f"{display}: content signature {SIGNATURE}"]
    return []


def scan_tree(root: Path, repo_root: Path | None = None) -> list[str]:
    hits: list[str] = []
    if not root.exists():
        return hits
    base = repo_root if repo_root is not None else root.parent
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        rel = normalize(path.relative_to(base).as_posix())
        hits.extend(check_entry(rel, str(path), path.read_bytes))
    return hits


def scan_zip(path: Path) -> list[str]:
    hits: list[str] = []
    if not path.is_file():
        return hits
    try:
        with zipfile.ZipFile(path) as zf:
            infos = zf.infolist()
            prefix = zip_prefix([info.filename for info in infos])
            for info in infos:
                name = normalize(info.filename)
                rel = name[len(prefix):] if prefix else name
                hits.extend(check_entry(
                    rel,
                    f"{path}:{info.filename}",
                    lambda info=info: zf.read(info),
                    directory=info.is_dir() or name.endswith("/"),
                ))
    except zipfile.BadZipFile as exc:
        hits.append(f"{path}: bad zip ({exc})")
    return hits


def main() -> int:
    ap = argparse.ArgumentParser(description="Fail if the test-only baseline answer file is in the kit")
    ap.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--zip", dest="zips", type=Path, action="append", default=[])
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args()

    repo = args.repo_root.resolve()
    findings: list[str] = []
    for rel in SCAN_DIRS:
        findings.extend(scan_tree(repo / rel, repo))

    zips = list(args.zips)
    if not zips:
        zips = [repo / z for z in DEFAULT_ZIPS]
    for z in zips:
        findings.extend(scan_zip(z if z.is_absolute() else repo / z))

    fixture = repo / "tests/ci/fixtures/baseline-autounattend.xml"
    fixture_ok = fixture.is_file() and SIGNATURE in fixture.read_text(encoding="utf-8", errors="replace")
    if not fixture_ok:
        findings.append(f"{fixture}: expected test-only baseline answer file with signature is missing")

    result = {
        "suite": "baseline-answer-file-guard",
        "status": "pass" if not findings else "fail",
        "signature": SIGNATURE,
        "findings": findings,
    }
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    if findings:
        print("[baseline-answer-file-guard] FAIL")
        for item in findings:
            print(f"  {item}")
        return 1
    print("[baseline-answer-file-guard] PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
