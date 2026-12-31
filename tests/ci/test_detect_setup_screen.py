#!/usr/bin/env python3
"""OCR screen classification tests on saved screendumps from VM run 52861881944."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

CI = Path(__file__).resolve().parent
DET = CI / "detect-setup-screen.py"
ART = Path("/workspace/qa-runs/v12-ci/run-52861881944/artifacts")

pytestmark = pytest.mark.skipif(
    not ART.is_dir() or shutil.which("tesseract") is None,
    reason="saved VM screendumps or tesseract not available",
)


def classify(rel: str) -> dict:
    proc = subprocess.run([sys.executable, str(DET), str(ART / rel)], capture_output=True, text=True, check=True)
    return json.loads(proc.stdout)


@pytest.mark.parametrize("engine", ["genisoimage", "xorriso"])
@pytest.mark.parametrize("case", ["vm-kit", "vm-trim"])
def test_disk_page_detected(engine: str, case: str) -> None:
    d = classify(f"vm-install-report-{engine}/{case}/screenshots/shot_120.ppm")
    assert d["screen"] == "disk-page", d["ocr"]
    assert d["cant_install"] is True


@pytest.mark.parametrize("engine", ["genisoimage", "xorriso"])
def test_setup_error_detected(engine: str) -> None:
    d = classify(f"vm-install-report-{engine}/vm-edition-drivers/screenshots/shot_120.ppm")
    assert d["screen"] == "setup-error", d["ocr"]


@pytest.mark.parametrize("engine", ["genisoimage", "xorriso"])
def test_stock_boot_prompt_detected(engine: str) -> None:
    d = classify(f"vm-install-report-{engine}/vm-baseline/screenshots/shot_120.ppm")
    assert d["screen"] == "boot-prompt", d["ocr"]


def test_firmware_screen_is_not_disk_page() -> None:
    d = classify("vm-install-report-xorriso/vm-kit/screenshots/shot_001.ppm")
    assert d["screen"] != "disk-page"


def test_oobe_privacy_classify_text() -> None:
    from importlib.machinery import SourceFileLoader
    det = SourceFileLoader("detect_setup_screen", str(DET)).load_module()
    res = det.classify("Choose privacy settings for your device\nLocation Yes\nFind my device Yes\nDiagnostic data\nNext")
    assert res["screen"] == "oobe-privacy"
    assert det.classify("Is this the right country or region?\nUnited States")["screen"] == "oobe-region"
    assert det.classify("Is this the right keyboard layout?\nUS")["screen"] == "oobe-keyboard"


def test_oobe_privacy_detected_on_saved_981b973_screenshots() -> None:
    base = Path("/workspace/isokit-ci/981b973")
    if not base.is_dir() or shutil.which("tesseract") is None:
        pytest.skip("981b973 screenshots not available")
    for name in ("vm-xorriso-final.png", "vm-genisoimage-final.png"):
        p = base / name
        if not p.is_file():
            pytest.skip(f"missing {p}")
        proc = subprocess.run([sys.executable, str(DET), str(p)], capture_output=True, text=True, check=True)
        d = json.loads(proc.stdout)
        assert d["screen"] == "oobe-privacy", d
        targets = d.get("oobe_targets") or {}
        assert len(targets.get("toggles") or []) >= 2, targets
        assert targets.get("action") is not None, targets

def test_desktop_classify_text() -> None:
    from importlib.machinery import SourceFileLoader
    det = SourceFileLoader("detect_setup_screen", str(DET)).load_module()
    assert det.classify("Recycle Bin\nWindows 11 Enterprise Evaluation\nBuild 26100")["screen"] == "desktop"
    assert det.classify("Pinned\nRecommended\nSearch for apps, settings, and documents")["screen"] == "desktop"


def test_black_screen_detected_on_synthetic_png(tmp_path: Path) -> None:
    if shutil.which("ffmpeg") is None:
        pytest.skip("ffmpeg not available")
    black_png = tmp_path / "black.png"
    subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=320x200", "-vframes", "1", str(black_png)],
        check=True,
    )
    proc = subprocess.run([sys.executable, str(DET), str(black_png)], capture_output=True, text=True, check=True)
    d = json.loads(proc.stdout)
    assert d["screen"] == "black-screen", d


def test_c13cd4b_desktop_and_black_screen_screenshots() -> None:
    base = Path("/workspace/isokit-ci/c13cd4b/art-52951918009/vm-install-report-xorriso/vm-kit/screenshots")
    if not base.is_dir() or shutil.which("tesseract") is None or shutil.which("ffmpeg") is None:
        pytest.skip("c13cd4b screenshots not available")
    for fname, expected in (("shot_154.png", "desktop"), ("shot_156.png", "black-screen")):
        p = base / fname
        if not p.is_file():
            pytest.skip(f"missing {p}")
        proc = subprocess.run([sys.executable, str(DET), str(p)], capture_output=True, text=True, check=True)
        d = json.loads(proc.stdout)
        assert d["screen"] == expected, (fname, d)

def test_guest_crash_classify_text() -> None:
    from importlib.machinery import SourceFileLoader
    det = SourceFileLoader("detect_setup_screen", str(DET)).load_module()
    res = det.classify("Your device ran into a problem and needs to restart.\n10% complete\nStop code: SYSTEM SERVICE EXCEPTION (0x3B)")
    assert res["screen"] == "guest-crash", res
    assert res.get("stop_code") == "SYSTEM_SERVICE_EXCEPTION (0x3B)", res
    res2 = det.classify("Your PC ran into a problem and needs to restart.\nStop code: WORKER_THREAD_RETURNED_AT_BAD_IRQL")
    assert res2["screen"] == "guest-crash", res2
    assert res2.get("stop_code") == "WORKER_THREAD_RETURNED_AT_BAD_IRQL", res2


def test_guest_crash_detected_on_86d64a4_shot_085() -> None:
    p = Path("/workspace/isokit-ci/86d64a4/art-52986231770/vm-install-report-xorriso/vm-kit/screenshots/shot_085.png")
    if not p.is_file() or shutil.which("tesseract") is None or shutil.which("ffmpeg") is None:
        pytest.skip("86d64a4 shot_085.png not available")
    proc = subprocess.run([sys.executable, str(DET), str(p)], capture_output=True, text=True, check=True)
    d = json.loads(proc.stdout)
    assert d["screen"] == "guest-crash", d
    assert "SYSTEM_SERVICE_EXCEPTION" in (d.get("stop_code") or ""), d
