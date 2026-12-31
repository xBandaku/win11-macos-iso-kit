#!/usr/bin/env python3
"""Classify a QEMU screendump (PPM or PNG) for the VM install driver.

Prints JSON: {"screen": "disk-page" | "setup-error" | "boot-prompt" | "reboot-into-media" | "other",
              "cant_install": bool, "ocr": "..."}

disk-page: the "Select location to install Windows 11" page. Detected when OCR
(psm 6 and psm 11, upscaled grayscale) contains "select location", or at least two
of "unallocated", "disk 0", "total size".
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from importlib.machinery import SourceFileLoader
_boot = SourceFileLoader("boot_order", str(Path(__file__).resolve().parent / "boot-order.py")).load_module()


def ocr(path: Path) -> str:
    # Upscale 2x with ffmpeg so OCR does not depend on Pillow being installed.
    texts = []
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "ocr.png"
        subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(path),
             "-vf", "scale=iw*2:ih*2,format=gray", str(p)],
            capture_output=True, check=True, timeout=60,
        )
        for psm in ("6", "11"):
            proc = subprocess.run(
                ["tesseract", str(p), "stdout", "--psm", psm],
                capture_output=True, text=True, timeout=60, check=False,
            )
            texts.append(proc.stdout or "")
    return "\n".join(texts)


def classify(text: str) -> dict:
    c = re.sub(r"\s+", " ", text.lower())
    hits = sum(1 for k in ("unallocated", "disk 0", "total size") if k in c)
    disk = "select location" in c or hits >= 2
    err = "encountered an unexpected error" in c or bool(re.search(r"error code:\s*0x", c))
    boot = "press any key to boot from" in c or "no bootable option" in c
    media = _boot.upgrade_media_dialog(text)
    if media:
        screen = "reboot-into-media"
    elif err:
        screen = "setup-error"
    elif disk:
        screen = "disk-page"
    elif boot:
        screen = "boot-prompt"
    else:
        screen = "other"
    return {
        "screen": screen,
        "cant_install": "can't be installed on this drive" in c or "cant be installed on this drive" in c or "be installed on this drive" in c,
    }


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: detect-setup-screen.py <screendump>", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.is_file() or path.stat().st_size == 0:
        print(json.dumps({"screen": "other", "cant_install": False, "ocr": "", "error": "missing screendump"}))
        return 0
    try:
        text = ocr(path)
    except Exception as exc:
        print(json.dumps({"screen": "other", "cant_install": False, "ocr": "", "error": str(exc)}))
        return 0
    out = classify(text)
    out["ocr"] = text.strip()[:2000]
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
