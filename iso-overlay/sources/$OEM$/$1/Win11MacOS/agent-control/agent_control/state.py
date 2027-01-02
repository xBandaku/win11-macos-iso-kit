"""Runtime state, pause/kill control, pending approvals, and system metrics."""

from __future__ import annotations

import asyncio
import os
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from typing import Any, Callable

import psutil

from . import __version__


@dataclass
class PendingApproval:
    request_id: str
    title: str
    message: str
    action_summary: str
    created_at: float = field(default_factory=time.time)
    decision: str | None = None
    event: threading.Event = field(default_factory=threading.Event)

    def resolve(self, decision: str) -> None:
        if self.decision is None:
            self.decision = decision
            self.event.set()


def _same_process(proc: psutil.Process, exe: str, created: float) -> bool:
    try:
        if abs(proc.create_time() - created) > 0.01:
            return False
        current = proc.exe()
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
        return False
    if not exe or not current:
        return False
    if os.path.normcase(os.path.abspath(current)) != os.path.normcase(os.path.abspath(exe)):
        return False
    return True


def kill_process_tree(pid: int) -> None:
    """Terminate a process and its descendants through held process objects."""
    if pid <= 0:
        return
    try:
        parent = psutil.Process(pid)
        created = parent.create_time()
        try:
            exe = parent.exe()
        except (psutil.AccessDenied, psutil.ZombieProcess):
            exe = ""
        children = parent.children(recursive=True)
    except psutil.NoSuchProcess:
        return
    except Exception:
        return
    held = []
    for child in children:
        try:
            held.append((child, child.exe(), child.create_time()))
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
            continue
    for child, child_exe, child_created in held:
        if _same_process(child, child_exe, child_created):
            try:
                child.kill()
            except psutil.NoSuchProcess:
                pass
    if _same_process(parent, exe, created):
        try:
            parent.kill()
        except psutil.NoSuchProcess:
            pass
    try:
        psutil.wait_procs([item[0] for item in held] + [parent], timeout=3)
    except Exception:
        pass


class AgentStateManager:
    """Thread-safe runtime state machine for Agent Control."""

    MAX_PENDING_APPROVALS = 3

    def __init__(self, lan_enabled: bool = False, shutdown_callback: Callable[[], None] | None = None) -> None:
        self._lock = threading.RLock()
        self._state: str = "idle"
        self._prev_state: str = "idle"
        self._active_action: str | None = None
        self._active_count: int = 0
        self._started_at: float = time.monotonic()
        self._connected_clients: int = 0
        self._lan_enabled: bool = lan_enabled
        self._shutdown_callback = shutdown_callback

        self._pending_approvals: dict[str, PendingApproval] = {}
        self._tracked_pids: set[int] = set()
        self._tracked_tasks: set[asyncio.Task[Any]] = set()

        # Network delta sampling for psutil system_metrics
        self._last_net_ts: float = time.monotonic()
        try:
            counters = psutil.net_io_counters()
            self._last_bytes_sent = counters.bytes_sent if counters else 0
            self._last_bytes_recv = counters.bytes_recv if counters else 0
        except Exception:
            self._last_bytes_sent = 0
            self._last_bytes_recv = 0

    @property
    def is_paused(self) -> bool:
        with self._lock:
            return self._state == "paused"

    @property
    def is_stopped(self) -> bool:
        with self._lock:
            return self._state == "stopped"

    def set_shutdown_callback(self, cb: Callable[[], None]) -> None:
        self._shutdown_callback = cb

    def begin_action(self, action_name: str) -> None:
        with self._lock:
            self._active_count += 1
            self._active_action = action_name
            if self._state not in ("paused", "stopped"):
                self._state = "active"

    def end_action(self) -> None:
        with self._lock:
            self._active_count = max(0, self._active_count - 1)
            if self._active_count == 0:
                self._active_action = None
                if self._state == "active":
                    self._state = "connected" if self._connected_clients > 0 else "idle"

    def mark_client_connected(self) -> None:
        with self._lock:
            self._connected_clients += 1
            if self._state == "idle":
                self._state = "connected"

    def mark_client_disconnected(self) -> None:
        with self._lock:
            self._connected_clients = max(0, self._connected_clients - 1)
            if self._connected_clients == 0 and self._state == "connected" and self._active_count == 0:
                self._state = "idle"

    def pause(self) -> dict[str, Any]:
        with self._lock:
            if self._state not in ("paused", "stopped"):
                self._prev_state = self._state
                self._state = "paused"
            return {"state": self._state}

    def resume(self) -> dict[str, Any]:
        with self._lock:
            if self._state == "paused":
                self._state = self._prev_state if self._prev_state in ("idle", "connected", "active") else "idle"
                if self._active_count == 0 and self._state == "active":
                    self._state = "connected" if self._connected_clients > 0 else "idle"
            return {"state": self._state}

    def track_pid(self, pid: int) -> None:
        with self._lock:
            self._tracked_pids.add(pid)

    def untrack_pid(self, pid: int) -> None:
        with self._lock:
            self._tracked_pids.discard(pid)

    def track_task(self, task: asyncio.Task[Any]) -> None:
        with self._lock:
            self._tracked_tasks.add(task)
            task.add_done_callback(lambda t: self._tracked_tasks.discard(t))

    def register_approval(self, approval: PendingApproval) -> bool:
        with self._lock:
            if len(self._pending_approvals) >= self.MAX_PENDING_APPROVALS:
                return False
            self._pending_approvals[approval.request_id] = approval
            return True

    def unregister_approval(self, request_id: str) -> None:
        with self._lock:
            self._pending_approvals.pop(request_id, None)

    def list_pending_approvals(self) -> list[dict[str, Any]]:
        with self._lock:
            return [
                {
                    "request_id": a.request_id,
                    "title": a.title,
                    "message": a.message,
                    "action_summary": a.action_summary,
                    "created_at": a.created_at,
                }
                for a in self._pending_approvals.values()
            ]

    def resolve_approval(self, request_id: str, decision: str) -> bool:
        with self._lock:
            pending = self._pending_approvals.get(request_id)
            if not pending:
                return False
            pending.resolve(decision)
            return True

    def kill(self) -> dict[str, Any]:
        with self._lock:
            self._state = "stopped"
            self._active_action = None
            pids = list(self._tracked_pids)
            self._tracked_pids.clear()
            tasks = list(self._tracked_tasks)
            self._tracked_tasks.clear()
            approvals = list(self._pending_approvals.values())

        for approval in approvals:
            approval.resolve("denied")

        for pid in pids:
            kill_process_tree(pid)

        for task in tasks:
            if not task.done():
                task.cancel()

        if self._shutdown_callback is not None:
            try:
                self._shutdown_callback()
            except Exception:
                pass

        return {"state": "stopped"}

    def sample_metrics(self) -> dict[str, float]:
        with self._lock:
            now = time.monotonic()
            dt = max(now - self._last_net_ts, 0.001)
            try:
                cpu = float(psutil.cpu_percent(interval=None))
            except Exception:
                cpu = 0.0
            try:
                ram = float(psutil.virtual_memory().percent)
            except Exception:
                ram = 0.0
            net_up_kbps = 0.0
            net_down_kbps = 0.0
            try:
                counters = psutil.net_io_counters()
                if counters:
                    sent_delta = max(0, counters.bytes_sent - self._last_bytes_sent)
                    recv_delta = max(0, counters.bytes_recv - self._last_bytes_recv)
                    net_up_kbps = round((sent_delta / 1024.0) / dt, 2)
                    net_down_kbps = round((recv_delta / 1024.0) / dt, 2)
                    self._last_bytes_sent = counters.bytes_sent
                    self._last_bytes_recv = counters.bytes_recv
                    self._last_net_ts = now
            except Exception:
                pass
            return {
                "cpu_percent": round(cpu, 1),
                "ram_percent": round(ram, 1),
                "net_up_kbps": net_up_kbps,
                "net_down_kbps": net_down_kbps,
            }

    def status_snapshot(self, metrics: dict[str, float] | None = None) -> dict[str, Any]:
        with self._lock:
            return {
                "state": self._state,
                "active_action": self._active_action,
                "version": __version__,
                "uptime_s": int(time.monotonic() - self._started_at),
                "connected_clients": self._connected_clients,
                "lan_enabled": self._lan_enabled,
                "pending_approvals": len(self._pending_approvals),
                "system_metrics": metrics if metrics is not None else self.sample_metrics(),
            }
