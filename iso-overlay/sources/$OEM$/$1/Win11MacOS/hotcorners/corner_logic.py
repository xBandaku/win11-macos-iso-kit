"""Pure hot-corner detection logic. No operating-system calls."""

from __future__ import annotations

import json
import logging
import math

from dataclasses import dataclass
from typing import Dict, Optional, Tuple


CORNERS = ("top_left", "top_right", "bottom_left", "bottom_right")
ACTIONS = ("task_view", "show_desktop")


@dataclass(frozen=True)
class MonitorRect:
    left: int
    top: int
    right: int  # exclusive
    bottom: int  # exclusive


@dataclass(frozen=True)
class Sample:
    now: float  # monotonic seconds
    x: int
    y: int
    button_held: bool = False
    fullscreen: bool = False


@dataclass(frozen=True)
class CornerEvent:
    corner: str
    action: str


MAX_CONFIG_BYTES = 16 * 1024
POLL_KEYS = ("poll_ms", "poll_interval_ms")
CONFIG_KEYS = ("enabled", "corners", "threshold_px", "dwell_ms") + POLL_KEYS


def safe_default_config() -> dict:
    """Return a fresh fallback configuration with hot corners disabled."""
    return {
        "enabled": False,
        "corners": {"top_left": "task_view", "bottom_right": "show_desktop"},
        "threshold_px": 4,
        "dwell_ms": 250,
        "poll_interval_ms": 30,
    }


def _check_finite(value) -> None:
    if isinstance(value, float) and not math.isfinite(value):
        raise ValueError("hot corners config contains a non-finite number")
    if isinstance(value, dict):
        for key, item in value.items():
            if not isinstance(key, str):
                raise ValueError("hot corners config keys must be strings")
            _check_finite(item)
    elif isinstance(value, (list, tuple)):
        for item in value:
            _check_finite(item)


def _check_int(name: str, value, minimum: int, maximum: int) -> int:
    if type(value) is not int:
        raise ValueError(f"{name} must be an integer")
    if not minimum <= value <= maximum:
        raise ValueError(f"{name} must be between {minimum} and {maximum}")
    return value


def validate_config(config) -> dict:
    """Validate a configuration and return an independent normalized copy."""
    if not isinstance(config, dict):
        raise ValueError("hot corners config must be a JSON object")
    _check_finite(config)
    unknown = set(config) - set(CONFIG_KEYS)
    if unknown:
        raise ValueError("unknown hot corners config key(s): " + ", ".join(sorted(unknown)))

    enabled = config.get("enabled", False)
    if type(enabled) is not bool:
        raise ValueError("enabled must be a boolean")

    corners = config.get("corners", {"top_left": "task_view", "bottom_right": "show_desktop"})
    if not isinstance(corners, dict):
        raise ValueError("corners must be an object")
    for corner, action in corners.items():
        if corner not in CORNERS:
            raise ValueError("unknown corner: " + str(corner))
        if not isinstance(action, str) or action not in ACTIONS:
            raise ValueError("unknown hot corner action: " + str(action))

    present_poll = [key for key in POLL_KEYS if key in config]
    if len(present_poll) > 1:
        raise ValueError("specify only one polling interval")
    poll_key = present_poll[0] if present_poll else "poll_interval_ms"
    result = {
        "enabled": enabled,
        "corners": dict(corners),
        "threshold_px": _check_int("threshold_px", config.get("threshold_px", 4), 1, 50),
        "dwell_ms": _check_int("dwell_ms", config.get("dwell_ms", 250), 0, 5000),
    }
    result[poll_key] = _check_int(poll_key, config.get(poll_key, 30), 10, 500)
    return result


def _reject_constant(value: str):
    raise ValueError("non-finite JSON number: " + value)


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate hot corners config key: " + key)
        result[key] = value
    return result


def read_config_file(path) -> dict:
    with open(path, "rb") as stream:
        raw = stream.read(MAX_CONFIG_BYTES + 1)
    if len(raw) > MAX_CONFIG_BYTES:
        raise ValueError(f"hot corners config exceeds {MAX_CONFIG_BYTES} bytes")
    data = json.loads(
        raw.decode("utf-8-sig"),
        parse_constant=_reject_constant,
        object_pairs_hook=_unique_object,
    )
    return validate_config(data)


@dataclass(frozen=True)
class CornerState:
    config: dict
    detector: object

    @property
    def poll_seconds(self) -> float:
        value = self.config.get("poll_interval_ms", self.config.get("poll_ms", 30))
        return value / 1000.0


def load_corner_state(path, monitor) -> CornerState:
    """Build a complete replacement state; on any error return a disabled state."""
    try:
        config = read_config_file(path)
        detector = HotCornerDetector.from_config(config, monitor)
        return CornerState(config=config, detector=detector)
    except Exception as exc:
        logging.warning("Invalid hot corners config %s; hot corners disabled: %s", path, exc)
        config = safe_default_config()
        detector = HotCornerDetector.from_config(config, monitor)
        return CornerState(config=config, detector=detector)


class HotCornerDetector:
    """Fire an action once after the pointer dwells in a configured corner.

    After firing, or after a suppression while inside the same corner, the
    detector re-arms only when the pointer leaves that corner.
    """

    def __init__(
        self,
        monitor: MonitorRect,
        corners: Dict[str, str],
        threshold_px: int = 4,
        dwell_ms: int = 250,
        enabled: bool = True,
    ) -> None:
        if threshold_px < 1:
            raise ValueError("threshold_px must be at least 1")
        if dwell_ms < 0:
            raise ValueError("dwell_ms must not be negative")
        unknown = set(corners) - set(CORNERS)
        if unknown:
            raise ValueError("unknown corner(s): " + ", ".join(sorted(unknown)))
        for action in corners.values():
            if action not in ACTIONS:
                raise ValueError("unknown hot corner action: " + str(action))
        self.monitor = monitor
        self.corners = dict(corners)
        self.threshold_px = int(threshold_px)
        self.dwell_ms = int(dwell_ms)
        self.enabled = bool(enabled)
        self._corner: Optional[str] = None
        self._since: Optional[float] = None
        self._blocked = False

    @classmethod
    def from_config(cls, config: dict, monitor: MonitorRect) -> "HotCornerDetector":
        validated = validate_config(config)
        return cls(
            monitor=monitor,
            corners=validated["corners"],
            threshold_px=validated["threshold_px"],
            dwell_ms=validated["dwell_ms"],
            enabled=validated["enabled"],
        )

    def detect(self, x: int, y: int) -> Optional[str]:
        m = self.monitor
        if not (m.left <= x < m.right and m.top <= y < m.bottom):
            return None
        t = self.threshold_px
        left = x - m.left < t
        right = (m.right - 1) - x < t
        top = y - m.top < t
        bottom = (m.bottom - 1) - y < t
        if top and left:
            corner = "top_left"
        elif top and right:
            corner = "top_right"
        elif bottom and left:
            corner = "bottom_left"
        elif bottom and right:
            corner = "bottom_right"
        else:
            return None
        return corner if corner in self.corners else None

    def reset(self) -> None:
        self._corner = None
        self._since = None
        self._blocked = False

    def update(self, sample: Sample) -> Optional[CornerEvent]:
        corner = self.detect(sample.x, sample.y)
        if corner is None:
            self.reset()
            return None

        if corner != self._corner:
            self._corner = corner
            self._since = sample.now
            self._blocked = False

        if not self.enabled or sample.button_held or sample.fullscreen:
            # Do not trigger later while still inside after a drag or fullscreen
            # state ends. Leaving the corner re-arms the detector.
            self._blocked = True
            self._since = None
            return None

        if self._blocked:
            return None

        if self._since is None:
            self._since = sample.now
        if (sample.now - self._since) * 1000.0 + 1e-6 >= self.dwell_ms:
            self._blocked = True
            self._since = None
            return CornerEvent(corner=corner, action=self.corners[corner])
        return None


def rects_cover_monitor(
    window: Tuple[int, int, int, int],
    monitor: Tuple[int, int, int, int],
) -> bool:
    """Return True when a foreground window completely covers its monitor."""
    wl, wt, wr, wb = window
    ml, mt, mr, mb = monitor
    return wl <= ml and wt <= mt and wr >= mr and wb >= mb
