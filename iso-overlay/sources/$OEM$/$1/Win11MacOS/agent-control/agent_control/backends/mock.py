"""Deterministic MockBackend for Linux CI, security, and stress testing."""

from __future__ import annotations

import base64
import fnmatch
import threading
import time
from typing import Any, Callable

import psutil

from .protocol import ExecResult

# Valid minimal 1x1 transparent PNG
SAMPLE_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
)


class MockBackend:
    """Deterministic in-memory backend that records all calls and never spawns a shell."""

    def __init__(
        self,
        *,
        elevated: bool = True,
        approval_decision: str = "approved",
        approval_delay: float = 0.0,
    ) -> None:
        self._lock = threading.RLock()
        self._elevated = elevated
        self.approval_decision = approval_decision
        self.approval_delay = approval_delay
        self.calls: list[dict[str, Any]] = []
        self.shell_invocations: int = 0
        self._files: dict[str, bytes] = {
            "/mock/hello.txt": b"hello world",
        }
        self._registry: dict[tuple[str, str, str], dict[str, Any]] = {
            ("HKCU", r"Software\Win11MacOS", "Theme"): {"value": "dark", "type": "REG_SZ"},
        }
        self._windows: list[dict[str, Any]] = [
            {"window_id": "win-1", "title": "Windows Terminal", "x": 100, "y": 100, "width": 1200, "height": 800},
            {"window_id": "win-2", "title": "Files", "x": 200, "y": 150, "width": 1000, "height": 700},
        ]
        self._services: dict[str, str] = {
            "sshd": "running",
            "Everything": "running",
        }

    def _record(self, method: str, **kwargs: Any) -> None:
        with self._lock:
            self.calls.append({"method": method, "args": kwargs, "ts": time.time()})

    def is_elevated(self) -> bool:
        return self._elevated

    def shell_exec(
        self,
        shell: str,
        command: str,
        elevated: bool,
        timeout: float,
        cwd: str | None = None,
        on_pid: Callable[[int], None] | None = None,
    ) -> ExecResult:
        with self._lock:
            self.shell_invocations += 1
        self._record("shell_exec", shell=shell, command=command, elevated=elevated, timeout=timeout, cwd=cwd)
        if "__SLEEP__" in command:
            # Simulates a timed-out command deterministically
            time.sleep(min(timeout, 0.2))
            return ExecResult(exit_code=-1, stdout="", stderr="Command timed out", timed_out=True)
        return ExecResult(exit_code=0, stdout=f"mock:{shell}:{command}", stderr="", timed_out=False)

    def screenshot(self, window_id: str | None = None) -> bytes:
        self._record("screenshot", window_id=window_id)
        return SAMPLE_PNG

    def mouse(self, action: str, **kw: Any) -> dict[str, Any]:
        self._record("mouse", action=action, **kw)
        return {"ok": True, "action": action, **kw}

    def keyboard(self, action: str, **kw: Any) -> dict[str, Any]:
        self._record("keyboard", action=action, **kw)
        return {"ok": True, "action": action}

    def windows(self, action: str, **kw: Any) -> Any:
        self._record("windows", action=action, **kw)
        with self._lock:
            if action == "list":
                return list(self._windows)
            wid = kw.get("window_id")
            for w in self._windows:
                if w["window_id"] == wid:
                    if action == "resize":
                        w["width"] = kw["width"]
                        w["height"] = kw["height"]
                    elif action == "move":
                        w["x"] = kw["x"]
                        w["y"] = kw["y"]
                    return {"ok": True, "window": dict(w)}
            return {"ok": True, "window_id": wid, "action": action}

    def uia_tree(self, window_id: str, depth: int = 3) -> dict[str, Any]:
        self._record("uia_tree", window_id=window_id, depth=depth)
        return {
            "window_id": window_id,
            "control_type": "Window",
            "name": "Mock Window",
            "children": [
                {"element_id": f"{window_id}:btn-ok", "control_type": "Button", "name": "OK", "children": []}
            ],
        }

    def uia_invoke(self, element_id: str, action: str, value: str | None = None) -> Any:
        self._record("uia_invoke", element_id=element_id, action=action, value=value)
        return {"ok": True, "element_id": element_id, "action": action}

    def fs_read(self, path: str, max_bytes: int = 1048576) -> dict[str, Any]:
        self._record("fs_read", path=path, max_bytes=max_bytes)
        with self._lock:
            if path not in self._files:
                raise FileNotFoundError(f"Mock file not found: {path}")
            raw = self._files[path][:max_bytes]
            return {"path": path, "size": len(raw), "content": raw.decode("utf-8", errors="replace")}

    def fs_write(self, path: str, content: str, encoding: str = "utf-8", create_parents: bool = False) -> dict[str, Any]:
        self._record("fs_write", path=path, encoding=encoding, create_parents=create_parents)
        raw = base64.b64decode(content) if encoding == "base64" else content.encode("utf-8")
        with self._lock:
            self._files[path] = raw
        return {"path": path, "bytes_written": len(raw)}

    def fs_list(self, path: str) -> list[dict[str, Any]]:
        self._record("fs_list", path=path)
        prefix = path.rstrip("/") + "/"
        with self._lock:
            return [
                {"path": p, "size": len(data), "is_dir": False}
                for p, data in sorted(self._files.items())
                if p.startswith(prefix) or path in ("/", "")
            ]

    def fs_search(self, root: str, pattern: str, max_results: int = 100) -> list[str]:
        self._record("fs_search", root=root, pattern=pattern, max_results=max_results)
        with self._lock:
            matches = [
                p for p in sorted(self._files.keys())
                if p.startswith(root.rstrip("/")) and fnmatch.fnmatch(p.rsplit("/", 1)[-1], pattern)
            ]
            return matches[:max_results]

    def fs_delete(self, path: str) -> dict[str, Any]:
        self._record("fs_delete", path=path)
        with self._lock:
            existed = self._files.pop(path, None) is not None
        if not existed:
            raise FileNotFoundError(f"Mock file not found: {path}")
        return {"deleted": True, "path": path}

    def processes(self, action: str, **kw: Any) -> Any:
        self._record("processes", action=action, **kw)
        if action == "list":
            return [{"pid": 1000, "name": "python.exe", "status": "running"}]
        if action == "start":
            return {"pid": 4242, "executable": kw.get("executable")}
        if action == "kill":
            return {"killed": True, "pid": kw.get("pid")}
        raise ValueError(f"Unknown process action: {action}")

    def services(self, action: str, **kw: Any) -> Any:
        self._record("services", action=action, **kw)
        with self._lock:
            if action == "list":
                return [{"name": k, "status": v} for k, v in sorted(self._services.items())]
            name = kw["name"]
            if action == "start":
                self._services[name] = "running"
                return {"name": name, "status": "running"}
            if action == "stop":
                self._services[name] = "stopped"
                return {"name": name, "status": "stopped"}
            raise ValueError(f"Unknown service action: {action}")

    def registry(self, action: str, **kw: Any) -> Any:
        self._record("registry", action=action, **kw)
        key = (kw["hive"], kw["path"], kw.get("name") or "")
        with self._lock:
            if action == "read":
                if key not in self._registry:
                    raise KeyError(f"Registry value not found: {key}")
                return {"hive": kw["hive"], "path": kw["path"], "name": kw.get("name") or "", **self._registry[key]}
            if action == "write":
                self._registry[key] = {"value": kw["value"], "type": kw.get("value_type", "REG_SZ")}
                return {"ok": True, "hive": kw["hive"], "path": kw["path"], "name": kw.get("name") or ""}
            if action == "delete":
                self._registry.pop(key, None)
                return {"deleted": True, "hive": kw["hive"], "path": kw["path"], "name": kw.get("name")}
            raise ValueError(f"Unknown registry action: {action}")

    def notify(self, title: str, message: str, level: str = "info", sound: bool = False) -> None:
        self._record("notify", title=title, message=message, level=level, sound=sound)

    def request_approval(self, title: str, message: str, action_summary: str, timeout: float = 60.0) -> str:
        self._record("request_approval", title=title, message=message, action_summary=action_summary, timeout=timeout)
        if self.approval_delay > 0:
            time.sleep(min(self.approval_delay, timeout + 0.1))
            if self.approval_delay >= timeout:
                return "timeout"
        return self.approval_decision

    def metrics(self) -> dict[str, float]:
        return {
            "cpu_percent": round(float(psutil.cpu_percent(interval=None)), 1),
            "ram_percent": round(float(psutil.virtual_memory().percent), 1),
            "net_up_kbps": 0.0,
            "net_down_kbps": 0.0,
        }
