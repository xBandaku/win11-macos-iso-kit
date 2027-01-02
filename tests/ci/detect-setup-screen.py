#!/usr/bin/env python3
"""Classify a QEMU screendump (PPM or PNG) for the VM install driver.

Prints JSON:
  {
    "screen": "disk-page" | "setup-error" | "boot-prompt" | "reboot-into-media"
              | "oobe-privacy" | "oobe-region" | "oobe-keyboard"
              | "oobe-network" | "oobe-account" | "oobe-eula"
              | "desktop" | "black-screen" | "guest-crash" | "other",
              | "no-bootable-device",
    "cant_install": bool,
    "ocr": "...",
    "oobe_targets": {"toggles": [[abs_x, abs_y], ...], "action": [abs_x, abs_y] | null, "action_label": str | null}
  }
"""

from __future__ import annotations

import csv
import io
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from importlib.machinery import SourceFileLoader

_boot = SourceFileLoader("boot_order", str(Path(__file__).resolve().parent / "boot-order.py")).load_module()


def is_black_frame(path: Path, mean_threshold: float = 2.0, max_threshold: int = 16) -> bool:
    """Return True only when the frame is effectively solid black (display off / sleep).

    Checks both mean and max luminance so black-background text screens (like the
    UEFI 'Press any key to boot from CD' prompt) are not misclassified as black.
    """
    proc = subprocess.run(
        [
            "ffmpeg", "-loglevel", "error", "-i", str(path),
            "-vf", "scale=160:100,format=gray", "-f", "rawvideo", "-vframes", "1", "-",
        ],
        capture_output=True, check=False, timeout=30,
    )
    if proc.returncode != 0 or not proc.stdout:
        return False
    data = proc.stdout
    return (sum(data) / len(data)) < mean_threshold and max(data) < max_threshold


def _image_dims(path: Path) -> tuple[int, int]:
    proc = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=width,height", "-of", "csv=p=0", str(path),
        ],
        capture_output=True, text=True, check=False, timeout=30,
    )
    if proc.returncode == 0 and "," in proc.stdout:
        w, h = proc.stdout.strip().split(",", 1)
        return int(w), int(h)
    return 1280, 800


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


def ocr_taskbar(path: Path) -> str:
    """Crop the bottom 8% taskbar strip, upscale 3x, and OCR it for wallpaper-agnostic desktop detection."""
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "taskbar.png"
        proc = subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(path),
             "-vf", "crop=iw:ih*0.08:0:ih*0.92,scale=iw*3:ih*3,format=gray", str(p)],
            capture_output=True, check=False, timeout=30,
        )
        if proc.returncode != 0 or not p.is_file():
            return ""
        t = subprocess.run(
            ["tesseract", str(p), "stdout", "--psm", "6"],
            capture_output=True, text=True, timeout=30, check=False,
        )
        return (t.stdout or "").strip()


def _is_taskbar_desktop(taskbar_text: str) -> bool:
    """Return True when the bottom taskbar strip shows Windows 11 taskbar features (clock/date + Search/weather)."""
    if not taskbar_text:
        return False
    tb = re.sub(r"\s+", " ", taskbar_text.lower())
    has_clock = bool(re.search(r"\b\d{1,2}:\d{2}\s*(?:am|pm)?\b", tb))
    has_date = bool(re.search(r"\b\d{1,2}/\d{1,2}/20\d{2}\b", tb))
    has_search = "search" in tb
    has_weather = bool(re.search(r"\b\d{1,3}\s*[°o]?[fc]\b", tb)) or any(
        w in tb for w in ("sunny", "cloudy", "partly", "mostly", "clear", "rain", "windy")
    )
    return (has_clock and has_date) or ((has_clock or has_date) and (has_search or has_weather))


def _to_abs(x: float, y: float, w: int, h: int) -> list[int]:
    ax = max(0, min(32767, int(round(x * 32767.0 / max(1, w)))))
    ay = max(0, min(32767, int(round(y * 32767.0 / max(1, h)))))
    return [ax, ay]


def find_oobe_privacy_targets(path: Path) -> dict:
    """Locate visible 'Yes' privacy toggles and the primary Next/Accept button as usb-tablet abs coords."""
    w, h = _image_dims(path)
    toggles: list[list[int]] = []
    action: list[int] | None = None
    action_label: str | None = None

    with tempfile.TemporaryDirectory() as td:
        up = Path(td) / "up.png"
        subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(path),
             "-vf", "scale=iw*2:ih*2,format=gray", str(up)],
            capture_output=True, check=True, timeout=60,
        )
        tsv = subprocess.run(
            ["tesseract", str(up), "stdout", "--psm", "11", "tsv"],
            capture_output=True, text=True, timeout=60, check=False,
        ).stdout or ""
        seen_y: list[int] = []
        for row in csv.DictReader(io.StringIO(tsv), delimiter="\t"):
            txt = (row.get("text") or "").strip()
            if txt != "Yes":
                continue
            try:
                lx = int(row["left"]) / 2.0
                ty = int(row["top"]) / 2.0
                bw = int(row["width"]) / 2.0
                bh = int(row["height"]) / 2.0
            except (KeyError, ValueError):
                continue
            # Privacy toggles live in the right-hand column between the heading and footer.
            if lx < w * 0.45 or ty < h * 0.25 or ty > h * 0.80:
                continue
            cy = int(round(ty + bh / 2.0))
            if any(abs(cy - py) < 25 for py in seen_y):
                continue
            seen_y.append(cy)
            # Click the toggle switch just to the left of the "Yes" label.
            cx = max(w * 0.45, lx - 28.0)
            toggles.append(_to_abs(cx, cy, w, h))

        # Primary Next/Accept button is white text on a solid blue rectangle in the bottom-right.
        # Crop bottom-right and negate so tesseract reads white-on-blue cleanly.
        cx0, cy0 = int(w * 0.55), int(h * 0.72)
        cw, ch = w - cx0, h - cy0
        btn_img = Path(td) / "btn.png"
        subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(path),
             "-vf", f"crop={cw}:{ch}:{cx0}:{cy0},scale=iw*2:ih*2,format=gray,negate", str(btn_img)],
            capture_output=True, check=True, timeout=60,
        )
        btn_tsv = subprocess.run(
            ["tesseract", str(btn_img), "stdout", "--psm", "11", "tsv"],
            capture_output=True, text=True, timeout=60, check=False,
        ).stdout or ""
        for row in csv.DictReader(io.StringIO(btn_tsv), delimiter="\t"):
            txt = (row.get("text") or "").strip()
            low = txt.lower()
            if low in ("next", "accept"):
                try:
                    bx = cx0 + (int(row["left"]) + int(row["width"]) / 2.0) / 2.0
                    by = cy0 + (int(row["top"]) + int(row["height"]) / 2.0) / 2.0
                except (KeyError, ValueError):
                    continue
                action = _to_abs(bx, by, w, h)
                action_label = low
                break

    if action is None:
        # Fallback to standard Win11 OOBE primary button center (bottom-right of card).
        action = _to_abs(w * 0.825, h * 0.835, w, h)
        action_label = "fallback-primary"

    return {"toggles": toggles, "action": action, "action_label": action_label}


def extract_stop_code(text: str) -> str | None:
    m = re.search(r"stop\s*code\s*[:\-]?\s*([A-Z0-9_ ]+(?:\(0x[0-9A-Fa-f]+\))?)", text, flags=re.IGNORECASE)
    if not m:
        return None
    raw = re.sub(r"\s+", " ", m.group(1)).strip()
    # Normalize "SYSTEM SERVICE EXCEPTION (0x3B)" -> "SYSTEM_SERVICE_EXCEPTION (0x3B)"
    code_match = re.match(r"^([A-Za-z0-9_ ]+?)\s*(\((0x[0-9A-Fa-f]+)\))?$", raw)
    if code_match:
        name = re.sub(r"\s+", "_", code_match.group(1).strip().upper())
        hex_part = code_match.group(2)
        return f"{name} {hex_part}".strip() if hex_part else name
    return raw


def classify(text: str, taskbar_text: str = "") -> dict:
    c = re.sub(r"\s+", " ", text.lower())
    crash = (
        "your device ran into a problem" in c
        or "your pc ran into a problem" in c
        or bool(re.search(r"stop\s*code\s*[:\-]", c))
    )
    stop_code = extract_stop_code(text) if crash else None
    hits = sum(1 for k in ("unallocated", "disk 0", "total size") if k in c)
    disk = "select location" in c or hits >= 2
    err = "encountered an unexpected error" in c or bool(re.search(r"error code:\s*0x", c))
    boot = "press any key to boot from" in c or "no bootable option" in c
    media = _boot.upgrade_media_dialog(text)

    oobe_privacy = (
        "choose privacy settings" in c
        or ("privacy settings for your device" in c)
        or ("location" in c and "find my device" in c and "diagnostic data" in c)
    )
    oobe_region = "is this the right country or region" in c
    oobe_keyboard = (
        "is this the right keyboard layout" in c
        or "want to add a second keyboard layout" in c
    )
    oobe_network = (
        "let's connect you to a network" in c
        or "lets connect you to a network" in c
        or ("connect to a network" in c and "ethernet" in c)
    )
    oobe_account = (
        "who's going to use this" in c
        or "whos going to use this" in c
        or "let's add your microsoft account" in c
        or "sign in with microsoft" in c
    )
    oobe_eula = (
        "please review the license agreement" in c
        or "windows 11 license terms" in c
    )

    if "no bootable option or device was found" in c:
        screen = "no-bootable-device"
    elif crash:
        screen = "guest-crash"
    elif media:
        screen = "reboot-into-media"
    elif err:
        screen = "setup-error"
    elif disk:
        screen = "disk-page"
    elif oobe_privacy:
        screen = "oobe-privacy"
    elif oobe_region:
        screen = "oobe-region"
    elif oobe_keyboard:
        screen = "oobe-keyboard"
    elif oobe_network:
        screen = "oobe-network"
    elif oobe_account:
        screen = "oobe-account"
    elif oobe_eula:
        screen = "oobe-eula"
    elif (
        _is_taskbar_desktop(taskbar_text)
        or "recycle bin" in c
        or ("windows 11" in c and "evaluation" in c and "build" in c)
        or ("pinned" in c and "recommended" in c)
        or "search for apps" in c
        or "type here to search" in c
    ):
        screen = "desktop"
    elif boot:
        screen = "boot-prompt"
    else:
        screen = "other"
    res = {
        "screen": screen,
        "cant_install": "can't be installed on this drive" in c or "cant be installed on this drive" in c or "be installed on this drive" in c,
    }
    if stop_code:
        res["stop_code"] = stop_code
    return res


def windows_stage_detected(screen: str, text: str) -> bool:
    """Return True only for Windows Setup or a later Windows stage, not firmware screens."""
    c = re.sub(r"\s+", " ", text.lower())
    if screen == "no-bootable-device" or "no bootable option or device was found" in c:
        return False
    if screen in {
        "disk-page", "setup-error", "reboot-into-media", "guest-crash", "desktop",
        "oobe-privacy", "oobe-region", "oobe-keyboard", "oobe-network",
        "oobe-account", "oobe-eula",
    }:
        return True
    if _boot.setup_start_page(text) or _boot.installing_phase(text):
        return True
    return any(phrase in c for phrase in (
        "windows setup",
        "windows 11 setup",
        "getting files ready",
        "getting windows ready",
        "windows is collecting",
        "copying windows files",
        "installing features",
        "installing updates",
        "finishing up",
        "this might take a few minutes",
        "getting devices ready",
        "preparing windows",
        "hi there",
        "let's set up",
        "getting things ready",
        "windows boot manager",
        "just a moment",
        "updates are underway",
        "working on updates",
    ))



def find_disk_page_targets(path: Path) -> dict:
    """Locate the Disk 0 row and the Next button on the Setup disk page as usb-tablet abs coords."""
    w, h = _image_dims(path)
    disk = None
    nxt = None
    with tempfile.TemporaryDirectory() as td:
        up = Path(td) / "disk-up.png"
        subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-y", "-i", str(path),
             "-vf", "scale=iw*2:ih*2,format=gray", str(up)],
            capture_output=True, check=True, timeout=60,
        )
        tsv = subprocess.run(
            ["tesseract", str(up), "stdout", "--psm", "11", "tsv"],
            capture_output=True, text=True, timeout=60, check=False,
        ).stdout or ""
        words = []
        for row in csv.DictReader(io.StringIO(tsv), delimiter="	"):
            txt = (row.get("text") or "").strip()
            if not txt:
                continue
            try:
                x = (int(row["left"]) + int(row["width"]) / 2.0) / 2.0
                y = (int(row["top"]) + int(row["height"]) / 2.0) / 2.0
            except (KeyError, ValueError):
                continue
            words.append((txt.lower(), x, y))
        for i, (txt, x, y) in enumerate(words):
            if txt == "disk" and i + 1 < len(words) and words[i + 1][0].startswith("0"):
                disk = _to_abs(x, y, w, h)
                break
            if txt in ("disk", "disk0") and disk is None and y < h * 0.75:
                disk = _to_abs(x, y, w, h)
        for txt, x, y in words:
            if txt == "next" and y > h * 0.65 and x > w * 0.45:
                nxt = _to_abs(x, y, w, h)
                break
    if disk is None:
        disk = _to_abs(w * 0.27, h * 0.50, w, h)
    if nxt is None:
        nxt = _to_abs(w * 0.705, h * 0.795, w, h)
    return {"disk": disk, "next": nxt}


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: detect-setup-screen.py <screendump>", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.is_file() or path.stat().st_size == 0:
        print(json.dumps({"screen": "other", "cant_install": False, "ocr": "", "error": "missing screendump"}))
        return 0
    if is_black_frame(path):
        print(json.dumps({
            "screen": "black-screen",
            "cant_install": False,
            "ocr": "",
            "oobe_targets": None,
        }))
        return 0
    try:
        text = ocr(path)
    except Exception as exc:
        print(json.dumps({"screen": "other", "cant_install": False, "ocr": "", "error": str(exc)}))
        return 0
    tb_text = ""
    try:
        tb_text = ocr_taskbar(path)
    except Exception:
        tb_text = ""
    out = classify(text, taskbar_text=tb_text)
    out["ocr"] = text.strip()[:2000]
    if tb_text:
        out["taskbar_ocr"] = tb_text[:400]
    if out["screen"] == "disk-page":
        try:
            out["disk_targets"] = find_disk_page_targets(path)
        except Exception as exc:
            out["disk_targets"] = {"disk": None, "next": None, "error": str(exc)}
    if out["screen"] == "oobe-privacy":
        try:
            out["oobe_targets"] = find_oobe_privacy_targets(path)
        except Exception as exc:
            out["oobe_targets"] = {"toggles": [], "action": None, "action_label": None, "error": str(exc)}
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
