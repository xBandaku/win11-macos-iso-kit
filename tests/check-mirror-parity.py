#!/usr/bin/env python3
"""Distinct asset-mirror-parity check: top-level assets/ versus the ISO overlay."""

from __future__ import annotations

import hashlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "assets"
MIRROR = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "assets"


def files(base: Path) -> dict[str, Path]:
    return {
        p.relative_to(base).as_posix(): p
        for p in sorted(base.rglob("*"))
        if p.is_file()
    }


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> int:
    source, mirror = files(SOURCE), files(MIRROR)
    errors = []
    for name in sorted(source.keys() | mirror.keys()):
        if name not in mirror:
            errors.append(f"MISSING in overlay: {name}")
        elif name not in source:
            errors.append(f"EXTRA in overlay (not in assets/): {name}")
        elif digest(source[name]) != digest(mirror[name]):
            errors.append(f"DIFFERS: assets/{name} != {MIRROR.relative_to(ROOT).as_posix()}/{name}")
    if errors:
        print(f"[asset-mirror-parity] FAIL: {len(errors)} difference(s). "
              "Regenerate the overlay with scripts/package-kit.sh.", file=sys.stderr)
        for error in errors:
            print(f"[asset-mirror-parity] {error}", file=sys.stderr)
        return 1
    print(f"[asset-mirror-parity] PASS: {len(source)} asset files are byte-identical")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
