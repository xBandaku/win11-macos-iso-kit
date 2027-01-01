"""Validation and transactional reload tests for hot corners."""

from __future__ import annotations

import copy
import importlib.util
import json
import logging
import logging.handlers
import math
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[2]
HOT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "hotcorners"


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, HOT / filename)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture
def runtime(monkeypatch, tmp_path):
    saved_path = list(sys.path)
    logic = load_module("corner_logic", "corner_logic.py")
    try:
        helper = load_module("win11macos_hotcorners_runtime", "hotcorners.py")
        yield logic, helper
    finally:
        sys.path[:] = saved_path


@pytest.fixture(autouse=True)
def restore_imports():
    missing = object()
    names = ("corner_logic", "win11macos_hotcorners_runtime")
    old = {name: sys.modules.get(name, missing) for name in names}
    yield
    for name, value in old.items():
        if value is missing:
            sys.modules.pop(name, None)
        else:
            sys.modules[name] = value


BASE = {
    "enabled": True,
    "corners": {"top_left": "task_view", "bottom_right": "show_desktop"},
    "threshold_px": 4,
    "dwell_ms": 250,
}


def changed(**kwargs):
    result = copy.deepcopy(BASE)
    result.update(kwargs)
    return result


def encode(doc):
    return json.dumps(doc).encode("utf-8")


INVALID = []
for field in ("threshold_px", "dwell_ms", "poll_ms", "poll_interval_ms"):
    for value in (True, False):
        INVALID.append(pytest.param(encode(changed(**{field: value})), id=f"{field}-bool-{value}"))
for field, values in {
    "threshold_px": (-1, 0, 51, 1000),
    "dwell_ms": (-1, 5001, 100000),
}.items():
    for value in values:
        INVALID.append(pytest.param(encode(changed(**{field: value})), id=f"{field}-{value}"))
INVALID += [
    pytest.param(encode(changed(unknown=1)), id="unknown-key"),
    pytest.param(encode(changed(corners={"middle": "task_view"})), id="unknown-corner"),
    pytest.param(encode(changed(corners=["top_left", "bottom_right"])), id="corners-list"),
    pytest.param(encode(changed(corners=[])), id="corners-empty-list"),
    pytest.param(b"[]", id="root-list"),
    pytest.param(b"{broken", id="malformed-json"),
    pytest.param(b"\xff\xfe\xff", id="invalid-utf8"),
    pytest.param(encode(BASE) + b" " * (16 * 1024 + 1 - len(encode(BASE))), id="over-16kb"),
]
for field in ("threshold_px", "dwell_ms"):
    for number in ("NaN", "Infinity", "-Infinity", "1e999", "-1e999"):
        text = json.dumps(BASE).replace(f'"{field}": {BASE[field]}', f'"{field}": {number}')
        INVALID.append(pytest.param(text.encode(), id=f"{field}-{number}"))


def assert_consistent(state):
    config, detector = state.config, state.detector
    assert detector.enabled is config["enabled"]
    assert detector.corners == config["corners"]
    assert detector.threshold_px == config["threshold_px"]
    assert detector.dwell_ms == config["dwell_ms"]


def assert_disabled(logic, state):
    assert state.config["enabled"] is False
    assert state.detector.enabled is False
    assert_consistent(state)
    monitor = state.detector.monitor
    for corner_x, corner_y in ((monitor.left, monitor.top), (monitor.right - 1, monitor.bottom - 1)):
        assert state.detector.update(logic.Sample(now=0, x=corner_x, y=corner_y)) is None
        assert state.detector.update(logic.Sample(now=100, x=corner_x, y=corner_y)) is None


@pytest.mark.parametrize("raw", INVALID)
def test_invalid_config_is_rejected_and_disables_hot_corners(runtime, tmp_path, raw):
    logic, helper = runtime
    path = tmp_path / "config.json"
    path.write_bytes(raw)
    with pytest.raises(ValueError):
        logic.read_config_file(path)
    with pytest.raises(ValueError):
        helper.load_config(path)
    state = logic.load_corner_state(path, logic.MonitorRect(0, 0, 1920, 1080))
    assert_disabled(logic, state)


@pytest.mark.parametrize("field", ["threshold_px", "dwell_ms"])
@pytest.mark.parametrize("value", [True, False, 0.5, float("nan"), float("inf"), float("-inf")])
def test_in_memory_invalid_numbers_are_rejected(runtime, field, value):
    logic, _ = runtime
    with pytest.raises(ValueError):
        logic.validate_config(changed(**{field: value}))


def test_nested_nonfinite_value_is_rejected(runtime):
    logic, _ = runtime
    with pytest.raises(ValueError):
        logic.validate_config(changed(corners={"top_left": math.nan}))


@pytest.mark.parametrize("threshold,dwell", [(1, 0), (50, 5000)])
def test_inclusive_config_boundaries_are_accepted(runtime, tmp_path, threshold, dwell):
    logic, _ = runtime
    path = tmp_path / "config.json"
    raw = encode(changed(threshold_px=threshold, dwell_ms=dwell))
    path.write_bytes(raw + b" " * (16 * 1024 - len(raw)))
    state = logic.load_corner_state(path, logic.MonitorRect(0, 0, 1920, 1080))
    assert state.config["enabled"] is True
    assert state.config["threshold_px"] == threshold
    assert state.config["dwell_ms"] == dwell
    assert_consistent(state)


def test_missing_config_disables_hot_corners(runtime, tmp_path):
    logic, _ = runtime
    state = logic.load_corner_state(tmp_path / "missing.json", logic.MonitorRect(0, 0, 1920, 1080))
    assert_disabled(logic, state)


class RuntimeLoop:
    """Drive the real main loop with a fake clock and desktop."""

    def __init__(self, runtime, monkeypatch, tmp_path, initial):
        self.logic, self.helper = runtime
        self.path = tmp_path / "config.json"
        self.path.write_bytes(initial)
        self.clock = 0.0
        self.steps = []
        self.observed = []
        self.actions = []
        loop = self

        class Desktop:
            def session_id(self):
                return 1

            def acquire_single_instance(self):
                return True

            def primary_monitor(self):
                return loop.logic.MonitorRect(0, 0, 1920, 1080)

            def sample(self):
                return loop.logic.Sample(now=loop.clock, x=960, y=540)

            def send_action(self, action):
                loop.actions.append(action)

        def sleep(_):
            loop.observed.append(loop.current())
            if not loop.steps:
                raise KeyboardInterrupt
            action = loop.steps.pop(0)
            if action is None:
                loop.path.unlink(missing_ok=True)
            elif action != b"<unchanged>":
                loop.path.write_bytes(action)
            loop.clock += 2.0

        self.helper.HERE = tmp_path / "kit" / "hotcorners"
        self.helper.CONFIG_PATH = self.path
        # The default argument was bound when the function was defined.
        original_signature = self.helper.config_signature
        self.helper.config_signature = lambda: original_signature(self.path)
        self.helper.WindowsDesktop = Desktop
        self.helper.sys = SimpleNamespace(platform="win32", stderr=sys.stderr)
        self.helper.time = SimpleNamespace(monotonic=lambda: loop.clock, sleep=sleep)
        monkeypatch.setattr(logging.handlers, "RotatingFileHandler", lambda *a, **k: logging.NullHandler())
        monkeypatch.setattr(logging, "basicConfig", lambda *a, **k: None)

    def current(self):
        # Other outer callers may not be available between iterations only;
        # the frame remains alive while main is sleeping.
        frame = sys._getframe()
        while frame is not None:
            if frame.f_code is self.helper.main.__code__ and frame.f_globals is self.helper.__dict__:
                return frame.f_locals.get("state")
            frame = frame.f_back
        return None

    def run(self, steps):
        self.steps = list(steps)
        assert self.helper.main() == 0
        assert not self.steps
        assert all(state is not None for state in self.observed)
        return self.observed


def test_runtime_reload_swaps_config_and_detector_together(runtime, monkeypatch, tmp_path):
    logic, _ = runtime
    loop = RuntimeLoop(runtime, monkeypatch, tmp_path, encode(BASE))
    previous_seen = []
    original_validate = logic.validate_config

    def validate(config):
        active = loop.current()
        if active is not None:
            previous_seen.append((active, copy.deepcopy(active.config), active.detector))
            assert_consistent(active)
        return original_validate(config)

    monkeypatch.setattr(logic, "validate_config", validate)
    second = changed(corners={"top_right": "show_desktop"}, threshold_px=20, dwell_ms=1000)
    states = loop.run([encode(second), b"<unchanged>"])
    first, updated, unchanged = states
    assert first.config == {**BASE, "poll_interval_ms": 30}
    assert updated is not first and updated.detector is not first.detector
    assert updated.config["corners"] == second["corners"]
    assert updated.config["threshold_px"] == 20
    assert updated.config["dwell_ms"] == 1000
    assert unchanged is updated
    for state in states:
        assert_consistent(state)
    assert previous_seen, "Reload never validated the new configuration"
    for active, config, detector in previous_seen:
        assert active is first
        assert active.config == config and active.detector is detector
    # Publishing the replacement must not mutate the previous pair.
    assert first.config["threshold_px"] == 4 and first.detector.threshold_px == 4


@pytest.mark.parametrize("bad", [
    encode(changed(threshold_px=51)),
    encode(changed(dwell_ms=True)),
    encode(changed(unknown="value")),
    encode(changed(corners=[])),
    b'{"enabled": true, "dwell_ms": NaN}',
    b" " * (16 * 1024 + 1),
    None,
], ids=["range", "boolean", "unknown-key", "corners-list", "nan", "oversized", "deleted"])
def test_runtime_bad_reload_is_consistent_and_safe(runtime, monkeypatch, tmp_path, bad):
    """Invalid data never reaches either active object.

    The kit documents that an invalid reload disables hot corners. Verify that
    the previous pair stays unchanged during validation and that the replacement
    is either the previous pair or a fully disabled pair.
    """
    logic, _ = runtime
    loop = RuntimeLoop(runtime, monkeypatch, tmp_path, encode(BASE))
    checks = []
    original_read = logic.read_config_file
    phase = {"reads": 0}

    def read_config(path):
        phase["reads"] += 1
        active = loop.current()
        if active is None:
            return original_read(path)
        before = (copy.deepcopy(active.config), active.detector)
        try:
            return original_read(path)
        finally:
            assert loop.current() is active, "State changed before validation completed"
            assert (active.config, active.detector) == before
            checks.append(active)

    monkeypatch.setattr(logic, "read_config_file", read_config)
    recovered = changed(threshold_px=10)
    initial, after_bad, after_good = loop.run([bad, encode(recovered)])
    assert initial.config["enabled"] is True
    assert len(checks) == 2
    assert_consistent(after_bad)
    # Invalid configuration disables hot corners, as documented by the kit.
    assert_disabled(logic, after_bad)
    assert initial.config["enabled"] is True and initial.detector.enabled is True
    assert initial.config["threshold_px"] == 4
    assert after_good.config["enabled"] is True
    assert after_good.config["threshold_px"] == 10
    assert_consistent(after_good)
    assert not loop.actions


def test_reload_stays_disabled_if_detector_construction_fails(runtime, monkeypatch, tmp_path):
    logic, _ = runtime
    loop = RuntimeLoop(runtime, monkeypatch, tmp_path, encode(BASE))
    original = logic.HotCornerDetector.from_config
    seen = []

    def build(config, monitor):
        if config.get("enabled"):
            seen.append(loop.current())
            raise RuntimeError("detector construction failed")
        return original(config, monitor)

    original_read = logic.read_config_file

    def read_config(path):
        doc = original_read(path)
        if doc["threshold_px"] == 20:
            monkeypatch.setattr(logic.HotCornerDetector, "from_config", staticmethod(build))
        return doc

    monkeypatch.setattr(logic, "read_config_file", read_config)
    initial, failed = loop.run([encode(changed(threshold_px=20))])
    assert initial.config["enabled"] is True
    assert seen == [initial]
    assert_disabled(logic, failed)
