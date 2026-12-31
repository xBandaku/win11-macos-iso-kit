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
