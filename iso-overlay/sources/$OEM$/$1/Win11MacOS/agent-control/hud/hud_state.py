"""Pure-Python state machine and iStat-style metrics formatting for the Live Agent HUD.

Deliberately has ZERO tkinter or Win32 imports so Linux pytest suites can import
and exercise every state transition and formatter deterministically.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
import math
from typing import Any, Mapping


class AgentState(str, Enum):
    IDLE = "idle"
    CONNECTED = "connected"
    ACTIVE = "active"
    PAUSED = "paused"
    STOPPED = "stopped"
    UNREACHABLE = "unreachable"


# macOS-aligned status indicator colors (DESIGN.md Section 6.5)
STATE_COLORS: dict[AgentState, str] = {
    AgentState.IDLE: "#8E8E93",         # macOS systemGray
    AgentState.CONNECTED: "#0A84FF",    # macOS systemBlue
    AgentState.ACTIVE: "#30D158",       # macOS systemGreen
    AgentState.PAUSED: "#FF9F0A",       # macOS systemOrange / amber
    AgentState.STOPPED: "#FF453A",      # macOS systemRed
    AgentState.UNREACHABLE: "#FF453A",  # macOS systemRed
}

STATE_LABELS: dict[AgentState, str] = {
    AgentState.IDLE: "Idle",
    AgentState.CONNECTED: "Connected",
    AgentState.ACTIVE: "Active",
    AgentState.PAUSED: "Paused",
    AgentState.STOPPED: "Stopped",
    AgentState.UNREACHABLE: "Unreachable",
}


@dataclass(frozen=True)
class SystemMetrics:
    cpu_percent: float | None = None
    ram_percent: float | None = None
    net_up_kbps: float | None = None
    net_down_kbps: float | None = None
    ram_used_gb: float | None = None
    ram_total_gb: float | None = None


@dataclass(frozen=True)
class ButtonState:
    pause_label: str
    pause_enabled: bool
    pause_action: str | None  # "pause" | "resume" | None
    kill_enabled: bool


@dataclass(frozen=True)
class HudView:
    state: AgentState
    label: str
    color: str
    metrics: SystemMetrics
    metrics_text: str
    buttons: ButtonState
    active_action: str | None = None
    pending_approvals: int = 0
    connected_clients: int = 0
    lan_enabled: bool = False
    uptime_s: float | None = None
    version: str | None = None
    error: str | None = None


def _safe_float(value: Any) -> float | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        num = float(value)
    except (TypeError, ValueError):
        return None
    if math.isnan(num) or math.isinf(num):
        return None
    return num


def _safe_int(value: Any, default: int = 0) -> int:
    if value is None or isinstance(value, bool):
        return default
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def format_bytes_rate(bytes_per_sec: float | None) -> str:
    """Format a bytes/sec rate as B/s, KB/s, MB/s, or GB/s."""
    val = _safe_float(bytes_per_sec)
    if val is None or val < 0:
        return "--"
    if val < 1024.0:
        return f"{val:.0f} B/s"
    kb = val / 1024.0
    if kb < 1024.0:
        return f"{kb:.1f} KB/s"
    mb = kb / 1024.0
    if mb < 1024.0:
        return f"{mb:.1f} MB/s"
    gb = mb / 1024.0
    return f"{gb:.2f} GB/s"


def format_rate_kbps(kbps: float | None) -> str:
    """Format a kilobytes-per-second (KB/s) metric from /api/v1/status."""
    val = _safe_float(kbps)
    if val is None or val < 0:
        return "--"
    return format_bytes_rate(val * 1024.0)


def compute_net_rates_kbps(
    prev_bytes_sent: int,
    prev_bytes_recv: int,
    curr_bytes_sent: int,
    curr_bytes_recv: int,
    elapsed_seconds: float,
) -> tuple[float, float]:
    """Compute (net_up_kbps, net_down_kbps) safely from counter deltas."""
    if elapsed_seconds <= 0:
        return (0.0, 0.0)
    up_delta = max(0, curr_bytes_sent - prev_bytes_sent)
    down_delta = max(0, curr_bytes_recv - prev_bytes_recv)
    return (
        round((up_delta / 1024.0) / elapsed_seconds, 2),
        round((down_delta / 1024.0) / elapsed_seconds, 2),
    )


def format_metrics(metrics: SystemMetrics | None, *, compact: bool = False) -> str:
    """Format iStat Menus-style CPU, RAM, and Network up/down meters."""
    if metrics is None:
        return "CPU --  RAM --" if compact else "CPU --  RAM --  ↑--  ↓--"

    cpu_str = f"{max(0.0, min(100.0, metrics.cpu_percent)):.0f}%" if metrics.cpu_percent is not None else "--"
    if metrics.ram_percent is not None:
        ram_clamped = max(0.0, min(100.0, metrics.ram_percent))
        if not compact and metrics.ram_used_gb is not None and metrics.ram_total_gb is not None:
            ram_str = f"{ram_clamped:.0f}% ({metrics.ram_used_gb:.1f}/{metrics.ram_total_gb:.0f}G)"
        else:
            ram_str = f"{ram_clamped:.0f}%"
    else:
        ram_str = "--"

    if compact:
        return f"CPU {cpu_str}  RAM {ram_str}"

    up_str = format_rate_kbps(metrics.net_up_kbps)
    down_str = format_rate_kbps(metrics.net_down_kbps)
    return f"CPU {cpu_str}  RAM {ram_str}  ↑{up_str}  ↓{down_str}"


def buttons_for_state(state: AgentState) -> ButtonState:
    """Determine Pause/Resume and Kill-Switch button states for a given AgentState."""
    if state in (AgentState.IDLE, AgentState.CONNECTED, AgentState.ACTIVE):
        return ButtonState(
            pause_label="Pause",
            pause_enabled=True,
            pause_action="pause",
            kill_enabled=True,
        )
    if state == AgentState.PAUSED:
        return ButtonState(
            pause_label="Resume",
            pause_enabled=True,
            pause_action="resume",
            kill_enabled=True,
        )
    # STOPPED or UNREACHABLE -> controls disabled
    return ButtonState(
        pause_label="Pause",
        pause_enabled=False,
        pause_action=None,
        kill_enabled=False,
    )


def _normalize_state(raw_state: Any) -> AgentState:
    if not isinstance(raw_state, str):
        return AgentState.UNREACHABLE
    key = raw_state.strip().lower()
    for member in AgentState:
        if member.value == key:
            return member
    return AgentState.UNREACHABLE


def build_hud_view(
    state: AgentState,
    *,
    active_action: str | None = None,
    metrics: SystemMetrics | None = None,
    pending_approvals: int = 0,
    connected_clients: int = 0,
    lan_enabled: bool = False,
    uptime_s: float | None = None,
    version: str | None = None,
    error: str | None = None,
    compact: bool = False,
) -> HudView:
    """Construct a complete HudView from normalized fields."""
    clean_action = active_action.strip() if isinstance(active_action, str) and active_action.strip() else None
    if state == AgentState.ACTIVE and clean_action:
        short_action = clean_action if len(clean_action) <= 24 else clean_action[:21] + "..."
        label = f"Active: {short_action}"
    else:
        label = STATE_LABELS[state]

    resolved_metrics = metrics if metrics is not None else SystemMetrics()
    return HudView(
        state=state,
        label=label,
        color=STATE_COLORS[state],
        metrics=resolved_metrics,
        metrics_text=format_metrics(resolved_metrics, compact=compact),
        buttons=buttons_for_state(state),
        active_action=clean_action,
        pending_approvals=max(0, pending_approvals),
        connected_clients=max(0, connected_clients),
        lan_enabled=bool(lan_enabled),
        uptime_s=uptime_s,
        version=version,
        error=error,
    )


def parse_status_payload(
    payload: Mapping[str, Any] | None,
    *,
    error: str | None = None,
    compact: bool = False,
) -> HudView:
    """Parse a GET /api/v1/status JSON payload into a HudView.

    Resilient to missing/partial fields, non-mapping payloads, or transport errors.
    """
    if error or not isinstance(payload, Mapping):
        return build_hud_view(
            AgentState.UNREACHABLE,
            metrics=SystemMetrics(),
            error=error or "invalid_status_payload",
            compact=compact,
        )

    state = _normalize_state(payload.get("state"))
    raw_metrics = payload.get("system_metrics")
    if isinstance(raw_metrics, Mapping):
        metrics = SystemMetrics(
            cpu_percent=_safe_float(raw_metrics.get("cpu_percent")),
            ram_percent=_safe_float(raw_metrics.get("ram_percent")),
            net_up_kbps=_safe_float(raw_metrics.get("net_up_kbps")),
            net_down_kbps=_safe_float(raw_metrics.get("net_down_kbps")),
            ram_used_gb=_safe_float(raw_metrics.get("ram_used_gb")),
            ram_total_gb=_safe_float(raw_metrics.get("ram_total_gb")),
        )
    else:
        metrics = SystemMetrics()

    return build_hud_view(
        state,
        active_action=payload.get("active_action") if isinstance(payload.get("active_action"), str) else None,
        metrics=metrics,
        pending_approvals=_safe_int(payload.get("pending_approvals"), 0),
        connected_clients=_safe_int(payload.get("connected_clients"), 0),
        lan_enabled=bool(payload.get("lan_enabled", False)),
        uptime_s=_safe_float(payload.get("uptime_s")),
        version=str(payload["version"]) if payload.get("version") is not None else None,
        error=None,
        compact=compact,
    )


@dataclass
class HudStateMachine:
    """Tracks HUD state transitions across status polls and user control actions."""

    compact: bool = False
    view: HudView = field(default_factory=lambda: build_hud_view(AgentState.UNREACHABLE))
    previous_state: AgentState | None = None
    consecutive_errors: int = 0

    def update_from_payload(self, payload: Mapping[str, Any] | None) -> HudView:
        next_view = parse_status_payload(payload, compact=self.compact)
        self.previous_state = self.view.state
        self.view = next_view
        if next_view.state == AgentState.UNREACHABLE:
            self.consecutive_errors += 1
        else:
            self.consecutive_errors = 0
        return self.view

    def mark_unreachable(self, error: str = "connection_failed") -> HudView:
        self.previous_state = self.view.state
        self.consecutive_errors += 1
        self.view = build_hud_view(
            AgentState.UNREACHABLE,
            metrics=SystemMetrics(),
            error=error,
            compact=self.compact,
        )
        return self.view

    def apply_control_result(self, action: str, ok: bool, error: str | None = None) -> HudView:
        """Optimistically reflect a successful pause/resume/kill control call."""
        if not ok:
            return self.view
        self.previous_state = self.view.state
        if action == "pause":
            next_state = AgentState.PAUSED
        elif action == "resume":
            next_state = AgentState.CONNECTED if self.view.connected_clients > 0 else AgentState.IDLE
        elif action == "kill":
            next_state = AgentState.STOPPED
        else:
            return self.view

        self.view = build_hud_view(
            next_state,
            metrics=self.view.metrics,
            pending_approvals=0 if next_state == AgentState.STOPPED else self.view.pending_approvals,
            connected_clients=0 if next_state == AgentState.STOPPED else self.view.connected_clients,
            lan_enabled=self.view.lan_enabled,
            uptime_s=self.view.uptime_s,
            version=self.view.version,
            error=error,
            compact=self.compact,
        )
        return self.view

    def set_compact(self, compact: bool) -> HudView:
        self.compact = compact
        self.view = build_hud_view(
            self.view.state,
            active_action=self.view.active_action,
            metrics=self.view.metrics,
            pending_approvals=self.view.pending_approvals,
            connected_clients=self.view.connected_clients,
            lan_enabled=self.view.lan_enabled,
            uptime_s=self.view.uptime_s,
            version=self.view.version,
            error=self.view.error,
            compact=self.compact,
        )
        return self.view
