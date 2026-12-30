#!/usr/bin/env python3
"""Generate agent-integrity.sha256 for the Win11MacOS kit.

Usage:
  python3 scripts/gen-agent-integrity.py [--kit-root DIR] [--output FILE]

Default kit root is iso-overlay/sources/$OEM$/$1/Win11MacOS next to this script's
repository root. Default output is stdout. The manifest uses sha256sum format:
  <sha256>  <path relative to Win11MacOS, forward slashes>

Enumeration, identical to Assert-WinMacOSAgentSourceIntegrity:
  - every regular file recursively under agent-control/agent_control and
    agent-control/hud, excluding any directory named __pycache__ and any file
    whose name ends with .pyc
  - agent-control/requirements.lock
  - agent-control/build-requirements.lock
  - agent-control/pip.lock
  - agent-control/config.default.json
Entries are sorted by path using ordinal (byte) order. Symbolic links are refused.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys
from pathlib import Path

SOURCE_DIRS = ("agent-control/agent_control", "agent-control/hud")
FIXED_FILES = (
    "agent-control/requirements.lock",
    "agent-control/build-requirements.lock",
    "agent-control/pip.lock",
    "agent-control/config.default.json",
)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def enumerate_entries(kit_root: Path) -> list[str]:
    found: list[str] = []
    for rel_dir in SOURCE_DIRS:
        base = kit_root / rel_dir
        if base.is_symlink():
            raise SystemExit(f"refusing linked source directory: {base}")
        if not base.is_dir():
            raise SystemExit(f"missing source directory: {base}")
        for current, dirs, files in os.walk(base, followlinks=False):
            current_path = Path(current)
            kept = []
            for name in dirs:
                child = current_path / name
                if child.is_symlink():
                    raise SystemExit(f"refusing linked directory: {child}")
                if name == "__pycache__":
                    continue
                kept.append(name)
            dirs[:] = kept
            for name in files:
                if name.endswith(".pyc"):
                    continue
                child = current_path / name
                if child.is_symlink() or not child.is_file():
                    raise SystemExit(f"refusing non-regular source file: {child}")
                found.append(child.relative_to(kit_root).as_posix())
    for rel in FIXED_FILES:
        path = kit_root / rel
        if path.is_symlink() or not path.is_file():
            raise SystemExit(f"missing or linked required file: {path}")
        found.append(rel)
    if len(found) != len(set(found)):
        raise SystemExit("duplicate manifest path")
    return sorted(found)


def render(kit_root: Path) -> str:
    lines = []
    for rel in enumerate_entries(kit_root):
        lines.append(f"{sha256_file(kit_root / rel)}  {rel}")
    return "\n".join(lines) + "\n"


def main() -> int:
    repo = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="Generate agent-integrity.sha256")
    parser.add_argument(
        "--kit-root",
        type=Path,
        default=repo / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS",
    )
    parser.add_argument("--output", type=Path, default=None)
    args = parser.parse_args()
    text = render(args.kit_root.resolve())
    if args.output is None:
        sys.stdout.write(text)
    else:
        args.output.write_text(text, encoding="utf-8", newline="\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
