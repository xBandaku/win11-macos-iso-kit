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


# Saved-screenshot tests exercise real ffmpeg and tesseract. Under heavy host load,
# the detector's wall-clock limits can expire before those commands finish.
# The test-only launcher checks that the original limits are still requested,
# then waits for the real command. The production detector keeps its limits.
_TEST_RUNNER = r"""
import runpy
import subprocess
import sys

detector, image = sys.argv[1], sys.argv[2]
original_run = subprocess.run

def run_to_completion(args, *pos, **kwargs):
    if isinstance(args, (list, tuple)) and args and args[0] in ("ffmpeg", "ffprobe", "tesseract"):
        timeout = kwargs.get("timeout")
        if timeout not in (30, 60):
            raise RuntimeError("unexpected detector command timeout: %r" % (timeout,))
        kwargs["timeout"] = None
        if args[0] == "tesseract":
            import os
            env = dict(os.environ if kwargs.get("env") is None else kwargs["env"])
            env["OMP_THREAD_LIMIT"] = "1"
            kwargs["env"] = env
    return original_run(args, *pos, **kwargs)

subprocess.run = run_to_completion
sys.argv = [detector, image]
runpy.run_path(detector, run_name="__main__")
"""


def run_detector(image: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-B", "-c", _TEST_RUNNER, str(DET), str(image)],
        capture_output=True, text=True, check=True,
    )


def classify(rel: str) -> dict:
    proc = run_detector(ART / rel)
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
def test_stock_no_bootable_device_detected(engine: str) -> None:
    d = classify(f"vm-install-report-{engine}/vm-baseline/screenshots/shot_120.ppm")
    assert d["screen"] == "no-bootable-device", d["ocr"]


def test_stock_boot_prompt_detected() -> None:
    from importlib.util import module_from_spec, spec_from_file_location
    spec = spec_from_file_location("detector", DET)
    det = module_from_spec(spec)
    spec.loader.exec_module(det)
    d = det.classify("Press any key to boot from CD or DVD......")
    assert d["screen"] == "boot-prompt"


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
        proc = run_detector(p)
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
    proc = run_detector(black_png)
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
        proc = run_detector(p)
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
    proc = run_detector(p)
    d = json.loads(proc.stdout)
    assert d["screen"] == "guest-crash", d
    assert "SYSTEM_SERVICE_EXCEPTION" in (d.get("stop_code") or ""), d
def _load_det():
    import importlib.util
    spec = importlib.util.spec_from_file_location("detect_setup_screen_r7", str(DET))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_taskbar_clock_and_search_detects_desktop_over_wallpaper() -> None:
    mod = _load_det()
    out = mod.classify("some spotlight wallpaper caption text", taskbar_text="60°F Sunny  Search  5:59 PM 12/31/2026")
    assert out["screen"] == "desktop"


def test_taskbar_clock_and_date_alone_detects_desktop() -> None:
    mod = _load_det()
    out = mod.classify("", taskbar_text="11:42 AM 12/31/2026")
    assert out["screen"] == "desktop"


def test_real_9a95d72_xorriso_shot_final_is_desktop() -> None:
    shot = Path("/workspace/isokit-ci/9a95d72/art-53002027612/vm-install-report-xorriso/vm-kit/screenshots/shot_final.png")
    if not shot.is_file():
        pytest.skip("9a95d72 xorriso shot_final.png not present locally")
    proc = run_detector(shot)
    out = json.loads(proc.stdout)
    assert out["screen"] == "desktop", out


def test_real_9a95d72_genisoimage_shot_final_is_desktop() -> None:
    shot = Path("/workspace/isokit-ci/9a95d72/art-53002027612/vm-install-report-genisoimage/vm-kit/screenshots/shot_final.png")
    if not shot.is_file():
        pytest.skip("9a95d72 genisoimage shot_final.png not present locally")
    proc = run_detector(shot)
    out = json.loads(proc.stdout)
    assert out["screen"] == "desktop", out


def test_real_c13cd4b_shot_final_is_black_screen() -> None:
    shot = Path("/workspace/isokit-ci/c13cd4b/art-52951918009/vm-install-report-xorriso/vm-kit/screenshots/shot_final.png")
    if not shot.is_file():
        pytest.skip("c13cd4b shot_final.png not present locally")
    proc = run_detector(shot)
    out = json.loads(proc.stdout)
    assert out["screen"] == "black-screen", out


@pytest.mark.parametrize("timed_out_stage", ["ocr", "taskbar", "oobe"])
def test_detector_timeout_remains_bounded_and_fails_closed(tmp_path, monkeypatch, capsys, timed_out_stage):
    mod = _load_det()
    shot = tmp_path / "screen.png"
    shot.write_bytes(b"test image")
    seen = []

    def fake_run(args, *pos, **kwargs):
        seen.append((tuple(args), kwargs.get("timeout")))
        if args[0] == "ffprobe":
            return subprocess.CompletedProcess(args, 0, stdout="1280,800", stderr="")
        if args[0] == "ffmpeg":
            if "rawvideo" in args:
                return subprocess.CompletedProcess(args, 0, stdout=bytes([255]) * 16000, stderr=b"")
            Path(args[-1]).write_bytes(b"image")
            return subprocess.CompletedProcess(args, 0, stdout=b"", stderr=b"")
        assert args[0] == "tesseract"
        name = Path(args[1]).name
        if ((timed_out_stage == "ocr" and name == "ocr.png")
                or (timed_out_stage == "taskbar" and name == "taskbar.png")
                or (timed_out_stage == "oobe" and name == "up.png")):
            raise subprocess.TimeoutExpired(args, kwargs["timeout"])
        text = "Choose privacy settings for your device\nLocation Yes\nDiagnostic data\nNext"
        return subprocess.CompletedProcess(args, 0, stdout=text, stderr="")

    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(sys, "argv", [str(DET), str(shot)])
    assert mod.main() == 0
    out = json.loads(capsys.readouterr().out)
    limits = {(args[0], Path(args[1]).name): timeout for args, timeout in seen if args[0] == "tesseract"}
    assert all(timeout in (30, 60) for _, timeout in seen)
    assert limits[("tesseract", "ocr.png")] == 60
    if timed_out_stage == "ocr":
        assert out["screen"] == "other"
        assert "timed out after 60 seconds" in out["error"]
    elif timed_out_stage == "taskbar":
        assert limits[("tesseract", "taskbar.png")] == 30
        assert "taskbar_ocr" not in out
    else:
        assert out["screen"] == "oobe-privacy"
        assert limits[("tesseract", "up.png")] == 60
        assert out["oobe_targets"]["toggles"] == []
        assert "timed out after 60 seconds" in out["oobe_targets"]["error"]
