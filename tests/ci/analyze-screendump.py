#!/usr/bin/env python3
"""Analyze a QEMU PPM screendump (pixel metrics + optional tesseract OCR) for boot signals."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path


def parse_ppm(path: Path) -> dict:
    data = path.read_bytes()
    if not data.startswith(b"P6"):
        return {"error": "not a P6 PPM", "width": 0, "height": 0, "non_black_ratio": 0.0, "bright_ratio": 0.0}
    idx = 2
    tokens: list[bytes] = []
    n = len(data)
    ws = b" \t\r\n"
    while len(tokens) < 3 and idx < n:
        while idx < n and data[idx] in ws:
            idx += 1
        if idx < n and data[idx] == ord("#"):
            while idx < n and data[idx] != 10:
                idx += 1
            continue
        start = idx
        while idx < n and data[idx] not in ws:
            idx += 1
        if idx > start:
            tokens.append(data[start:idx])
    if len(tokens) < 3:
        return {"error": "truncated PPM header", "width": 0, "height": 0, "non_black_ratio": 0.0, "bright_ratio": 0.0}
    width, height, maxval = int(tokens[0]), int(tokens[1]), int(tokens[2])
    idx += 1
    pixels = data[idx:]
    total = width * height
    if total <= 0 or len(pixels) < total * 3:
        return {"error": "truncated pixel data", "width": width, "height": height, "non_black_ratio": 0.0, "bright_ratio": 0.0}

    step = 12
    sampled = 0
    non_black = 0
    bright = 0
    for i in range(0, total * 3, step):
        r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
        sampled += 1
        if r > 12 or g > 12 or b > 12:
            non_black += 1
        if r > 160 or g > 160 or b > 160:
            bright += 1

    return {
        "width": width,
        "height": height,
        "maxval": maxval,
        "non_black_ratio": round(non_black / max(sampled, 1), 4),
        "bright_ratio": round(bright / max(sampled, 1), 4),
    }


def run_ocr(path: Path) -> tuple[str, bool]:
    tess = shutil.which("tesseract")
    if not tess:
        return "", False
    for psm in ("6", "11"):
        proc = subprocess.run(
            [tess, str(path), "stdout", "--psm", psm],
            capture_output=True,
            text=True,
            timeout=15,
        )
        txt = (proc.stdout or "").strip()
        if txt:
            return txt, True
    return "", True


def classify(text: str, metrics: dict) -> dict:
    compact = re.sub(r"\s+", " ", text.lower())
    w = int(metrics.get("width", 0) or 0)
    h = int(metrics.get("height", 0) or 0)
    nbr = float(metrics.get("non_black_ratio", 0.0) or 0.0)
    return {
        "press_any_key": bool(re.search(r"press\s+any\s+key\s+to\s+boot\s+from\s+(cd|dvd|dud)", compact)),
        "cdboot_executed": bool(re.search(r"cdboot|couldn'?t\s+find\s+bootmgr|cannot\s+boot\s+from\s+cd", compact)),
        "windows_boot_manager": bool(
            re.search(
                r"windows\s+boot\s+manager|windows\s+failed\s+to\s+start|boot\\bcd|0xc000000f|loading\s+files|efi\\microsoft\\boot|bootmgr",
                compact,
            )
        ),
        "graphics_mode_boot": bool(w >= 1024 and h >= 768 and nbr >= 0.005),
        "uefi_bds_started_cd": bool(re.search(r"bdsdxe:\s*starting\s+boot", compact)),
        "secure_boot_violation": bool(
            re.search(r"security\s+violation|access\s+denied|verification\s+failed|secure\s+boot\s+fail", compact)
        ),
        "no_bootable_device": bool(
            re.search(r"no\s+bootable\s+device|uefi\s+interactive\s+shell|failed\s+to\s+load\s+boot", compact)
        ),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Analyze a QEMU PPM screendump")
    ap.add_argument("ppm", type=Path)
    args = ap.parse_args()
    if not args.ppm.is_file():
        print(json.dumps({"error": f"file not found: {args.ppm}"}))
        return 2
    metrics = parse_ppm(args.ppm)
    ocr_text, ocr_available = run_ocr(args.ppm)
    signals = classify(ocr_text, metrics)
    out = {
        "file": str(args.ppm),
        "metrics": metrics,
        "ocr_available": ocr_available,
        "ocr_text": ocr_text,
        "signals": signals,
    }
    print(json.dumps(out, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
