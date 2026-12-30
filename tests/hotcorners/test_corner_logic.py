"""Unit tests for the pure hot-corner detector."""

from __future__ import annotations

import importlib.util
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HOT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "hotcorners"

spec = importlib.util.spec_from_file_location("win11macos_corner_logic", HOT / "corner_logic.py")
assert spec and spec.loader
logic = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = logic
spec.loader.exec_module(logic)

MonitorRect = logic.MonitorRect
Sample = logic.Sample
CornerEvent = logic.CornerEvent
Detector = logic.HotCornerDetector

MONITOR = MonitorRect(0, 0, 1920, 1080)
ALL = {
    "top_left": "task_view",
    "top_right": "show_desktop",
    "bottom_left": "task_view",
    "bottom_right": "show_desktop",
}
CENTER = (960, 540)
TOP_LEFT = (0, 0)


def detector(**kwargs):
    return Detector(MONITOR, dict(ALL), **kwargs)


def at(d, now, point=TOP_LEFT, **kwargs):
    return d.update(Sample(now=now, x=point[0], y=point[1], **kwargs))


@pytest.mark.parametrize("point,corner", [
    ((0, 0), "top_left"),
    ((1919, 0), "top_right"),
    ((0, 1079), "bottom_left"),
    ((1919, 1079), "bottom_right"),
    (CENTER, None),
    ((960, 0), None),
    ((0, 540), None),
    ((-1, 0), None),
    ((1920, 0), None),
    ((0, 1080), None),
    ((0, -1), None),
])
def test_detect_corners(point, corner):
    assert detector().detect(*point) == corner


def test_detect_on_monitor_with_negative_offset():
    d = Detector(MonitorRect(-1280, -200, 0, 824), dict(ALL))
    assert d.detect(-1280, -200) == "top_left"
    assert d.detect(-1, -200) == "top_right"
    assert d.detect(-1280, 823) == "bottom_left"
    assert d.detect(-1, 823) == "bottom_right"
    assert d.detect(0, 0) is None


def test_unconfigured_corner_is_ignored():
    cfg = json.loads((HOT / "config.json").read_text(encoding="utf-8"))
    d = Detector.from_config(cfg, MONITOR)
    points = {
        "top_left": (0, 0), "top_right": (1919, 0),
        "bottom_left": (0, 1079), "bottom_right": (1919, 1079),
    }
    for i, (corner, point) in enumerate(points.items()):
        base = i * 10.0
        at(d, base, CENTER)
        first = at(d, base + 1, point)
        second = at(d, base + 2, point)
        if corner in cfg["corners"]:
            assert first is None or cfg["dwell_ms"] == 0
            assert (first or second) == CornerEvent(corner, cfg["corners"][corner])
        else:
            assert first is None and second is None


@pytest.mark.parametrize("inside,outside", [
    ((3, 3), (4, 3)),
    ((3, 3), (3, 4)),
    ((1916, 0), (1915, 0)),
    ((0, 1076), (0, 1075)),
    ((1916, 1076), (1915, 1076)),
    ((1916, 1076), (1916, 1075)),
])
def test_corner_threshold(inside, outside):
    d = detector(threshold_px=4, dwell_ms=250)
    assert d.detect(*inside) is not None
    assert d.detect(*outside) is None
    assert at(d, 0, outside) is None
    assert at(d, 1, outside) is None


def test_custom_threshold():
    d = detector(threshold_px=1)
    assert d.detect(0, 0) == "top_left"
    assert d.detect(1, 0) is None
    d = detector(threshold_px=10)
    assert d.detect(9, 9) == "top_left"
    assert d.detect(10, 9) is None


def test_dwell_time_and_interruption():
    d = detector(dwell_ms=250)
    assert at(d, 10.0) is None
    assert at(d, 10.1) is None
    assert at(d, 10.249) is None
    assert at(d, 10.250) == CornerEvent("top_left", "task_view")

    d = detector(dwell_ms=250)
    assert at(d, 0.0) is None
    assert at(d, 0.2, CENTER) is None
    assert at(d, 0.3) is None
    assert at(d, 0.5) is None
    assert at(d, 0.55) == CornerEvent("top_left", "task_view")


def test_switching_corners_restarts_dwell():
    d = detector(dwell_ms=250)
    assert at(d, 0.0, (0, 0)) is None
    assert at(d, 0.2, (1919, 1079)) is None
    assert at(d, 0.4, (1919, 1079)) is None
    assert at(d, 0.45, (1919, 1079)) == CornerEvent("bottom_right", "show_desktop")


def test_zero_dwell_fires_immediately_once():
    d = detector(dwell_ms=0)
    assert at(d, 0) == CornerEvent("top_left", "task_view")
    assert at(d, 1) is None


def test_rearm_only_after_leaving_corner():
    d = detector()
    assert at(d, 0) is None
    assert at(d, 0.25) == CornerEvent("top_left", "task_view")
    assert at(d, 0.5, (1, 1)) is None
    assert at(d, 10) is None
    assert at(d, 11, (4, 0)) is None
    assert at(d, 12) is None
    assert at(d, 12.25) == CornerEvent("top_left", "task_view")


@pytest.mark.parametrize("flag", ["button_held", "fullscreen"])
@pytest.mark.parametrize("phase", ["entry", "during_dwell", "at_trigger"])
def test_mouse_and_fullscreen_suppression(flag, phase):
    d = detector(dwell_ms=250)
    if phase == "entry":
        assert at(d, 0, **{flag: True}) is None
    else:
        assert at(d, 0) is None
        moment = 0.1 if phase == "during_dwell" else 0.25
        assert at(d, moment, **{flag: True}) is None
    assert at(d, 0.5) is None
    assert at(d, 5) is None
    assert at(d, 6, CENTER) is None
    assert at(d, 7) is None
    assert at(d, 7.25) == CornerEvent("top_left", "task_view")


def test_fullscreen_window_coverage():
    monitor = (0, 0, 1920, 1080)
    assert logic.rects_cover_monitor((0, 0, 1920, 1080), monitor)
    assert logic.rects_cover_monitor((-10, -10, 1930, 1090), monitor)
    assert not logic.rects_cover_monitor((0, 0, 1920, 1040), monitor)
    assert not logic.rects_cover_monitor((1, 0, 1920, 1080), monitor)


def test_disabled_config():
    cfg = json.loads((HOT / "config.json").read_text(encoding="utf-8"))
    cfg["enabled"] = False
    d = Detector.from_config(cfg, MONITOR)
    for i, point in enumerate([(0, 0), (1919, 0), (0, 1079), (1919, 1079), CENTER]):
        assert at(d, i * 10.0, point) is None
        assert at(d, i * 10.0 + 5, point) is None

    cfg["enabled"] = True
    enabled = Detector.from_config(cfg, MONITOR)
    assert at(enabled, 0) is None
    assert at(enabled, cfg["dwell_ms"] / 1000) == CornerEvent("top_left", cfg["corners"]["top_left"])


@pytest.mark.parametrize("kwargs", [
    {"threshold_px": 0},
    {"dwell_ms": -1},
    {"corners": {"middle": "task_view"}},
    {"corners": {"top_left": "unknown"}},
])
def test_invalid_detector_configuration(kwargs):
    args = {"monitor": MONITOR, "corners": dict(ALL)}
    args.update(kwargs)
    with pytest.raises(ValueError):
        Detector(**args)
