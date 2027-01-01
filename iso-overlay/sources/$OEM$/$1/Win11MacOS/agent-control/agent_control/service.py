"""Shared service layer invoked by both REST endpoints and MCP tools."""

from __future__ import annotations

import asyncio
import base64
import time
import uuid
from typing import Any

from .audit import AuditLogger
from .backends.protocol import BackendProtocol
from .config import AgentConfig
from .notify import TooManyPendingApprovalsError, run_approval, send_notification
from .schemas import (
    ApprovalRequest,
    FsWriteRequest,
    KeyboardRequest,
    MouseRequest,
    NotifyRequest,
    ProcessKillRequest,
    ProcessStartRequest,
    RegistryDeleteRequest,
    RegistryWriteRequest,
    ServiceControlRequest,
    ShellExecRequest,
    UiaInvokeRequest,
    WindowFocusRequest,
    WindowMoveRequest,
    WindowResizeRequest,
)
from .state import AgentStateManager


class ServiceError(Exception):
    def __init__(self, status_code: int, error: str, detail: str | None = None) -> None:
        super().__init__(detail or error)
        self.status_code = status_code
        self.error = error
        self.detail = detail


class AgentService:
    """Single source of truth for pause enforcement, elevation checks, and audit logging."""

    def __init__(
        self,
        *,
        config: AgentConfig,
        backend: BackendProtocol,
        state: AgentStateManager,
        audit: AuditLogger,
    ) -> None:
        self.config = config
        self.backend = backend
        self.state = state
        self.audit = audit

    def _require_not_paused(self) -> None:
        if self.state.is_paused:
            raise ServiceError(423, "agent_paused", "Agent is paused")
        if self.state.is_stopped:
            raise ServiceError(503, "agent_stopped", "Agent is stopped")

    def _validate_path(self, path: str) -> str:
        if not path or "\x00" in path:
            raise ServiceError(422, "invalid_path", "Path must be non-empty and contain no NUL bytes")
        return path

    def _validate_hive(self, hive: str) -> str:
        if hive not in ("HKCU", "HKLM"):
            raise ServiceError(422, "invalid_hive", "Registry hive must be HKCU or HKLM")
        return hive

    async def _run_audited(
        self,
        *,
        endpoint: str,
        args: dict[str, Any],
        client_ip: str,
        mutating: bool,
        fn: Any,
    ) -> Any:
        req_id = str(uuid.uuid4())
        t0 = time.monotonic()
        if mutating:
            self._require_not_paused()
        self.state.begin_action(endpoint)
        status: int | str = 200
        exit_code: int | None = None
        try:
            res = await fn()
            if isinstance(res, dict) and "exit_code" in res and isinstance(res["exit_code"], int):
                exit_code = res["exit_code"]
            return res
        except ServiceError as exc:
            status = exc.status_code
            raise
        except TooManyPendingApprovalsError as exc:
            status = 429
            raise ServiceError(429, "too_many_pending_approvals", str(exc)) from exc
        except FileNotFoundError as exc:
            status = 404
            raise ServiceError(404, "not_found", str(exc)) from exc
        except KeyError as exc:
            status = 404
            raise ServiceError(404, "not_found", str(exc)) from exc
        except ValueError as exc:
            status = 422
            raise ServiceError(422, "validation_error", str(exc)) from exc
        except Exception as exc:
            status = 500
            raise ServiceError(500, "internal_error", str(exc)) from exc
        finally:
            self.state.end_action()
            duration_ms = (time.monotonic() - t0) * 1000.0
            self.audit.record(
                request_id=req_id,
                client_ip=client_ip,
                endpoint=endpoint,
                args=args,
                status=status,
                duration_ms=duration_ms,
                exit_code=exit_code,
            )

    # --- Status & Control ---
    async def status(self, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return self.state.status_snapshot()

    async def pause(self, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        t0 = time.monotonic()
        res = self.state.pause()
        self.audit.record(
            request_id=str(uuid.uuid4()),
            client_ip=client_ip,
            endpoint="control.pause",
            args={},
            status=200,
            duration_ms=(time.monotonic() - t0) * 1000.0,
        )
        return res

    async def resume(self, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        t0 = time.monotonic()
        res = self.state.resume()
        self.audit.record(
            request_id=str(uuid.uuid4()),
            client_ip=client_ip,
            endpoint="control.resume",
            args={},
            status=200,
            duration_ms=(time.monotonic() - t0) * 1000.0,
        )
        return res

    async def kill(self, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        t0 = time.monotonic()
        self.audit.record(
            request_id=str(uuid.uuid4()),
            client_ip=client_ip,
            endpoint="control.kill",
            args={},
            status=200,
            duration_ms=(time.monotonic() - t0) * 1000.0,
        )
        return self.state.kill()

    # --- Shell ---
    async def shell_exec(self, req: ShellExecRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        async def _op() -> dict[str, Any]:
            if not self.config.shell_exec_enabled:
                raise ServiceError(
                    403,
                    "shell_exec_disabled",
                    "Shell execution is disabled by default; set shell_exec_enabled=true in config.json to opt in",
                )
            if req.elevated:
                raise ServiceError(
                    403,
                    "elevation_not_allowed",
                    "Agent Control runs at Limited privilege and never executes elevated commands",
                )
            timeout = min(req.timeout, self.config.max_command_timeout)
            tracked: list[int] = []

            def _on_pid(pid: int) -> None:
                tracked.append(pid)
                self.state.track_pid(pid)

            try:
                res = await asyncio.to_thread(
                    self.backend.shell_exec,
                    req.shell,
                    req.command,
                    req.elevated,
                    timeout,
                    req.cwd,
                    _on_pid,
                )
            finally:
                for pid in tracked:
                    self.state.untrack_pid(pid)
            return {
                "exit_code": res.exit_code,
                "stdout": res.stdout,
                "stderr": res.stderr,
                "timed_out": res.timed_out,
            }

        return await self._run_audited(
            endpoint="shell_exec",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=_op,
        )

    # --- Screen ---
    async def screen_capture(self, window_id: str | None = None, fmt: str = "base64", client_ip: str = "127.0.0.1") -> Any:
        if fmt not in ("png", "base64"):
            raise ServiceError(422, "invalid_format", "format must be png or base64")

        async def _op() -> Any:
            raw = await asyncio.to_thread(self.backend.screenshot, window_id)
            if fmt == "png":
                return raw
            return {"format": "png", "base64": base64.b64encode(raw).decode("ascii")}

        return await self._run_audited(
            endpoint="screen_capture",
            args={"window_id": window_id, "format": fmt},
            client_ip=client_ip,
            mutating=False,
            fn=_op,
        )

    # --- Input ---
    async def mouse(self, req: MouseRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="mouse_control",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.mouse,
                req.action,
                x=req.x,
                y=req.y,
                to_x=req.to_x,
                to_y=req.to_y,
                button=req.button,
                clicks=req.clicks,
                delta=req.delta,
            ),
        )

    async def keyboard(self, req: KeyboardRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="keyboard_control",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.keyboard,
                req.action,
                text=req.text,
                keys=req.keys,
            ),
        )

    # --- Windows & UIA ---
    async def window_list(self, client_ip: str = "127.0.0.1") -> list[dict[str, Any]]:
        return await self._run_audited(
            endpoint="window_list",
            args={},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.windows, "list"),
        )

    async def window_focus(self, req: WindowFocusRequest, client_ip: str = "127.0.0.1") -> Any:
        return await self._run_audited(
            endpoint="window_focus",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(self.backend.windows, "focus", window_id=req.window_id),
        )

    async def window_resize(self, req: WindowResizeRequest, client_ip: str = "127.0.0.1") -> Any:
        return await self._run_audited(
            endpoint="window_resize",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.windows, "resize", window_id=req.window_id, width=req.width, height=req.height
            ),
        )

    async def window_move(self, req: WindowMoveRequest, client_ip: str = "127.0.0.1") -> Any:
        return await self._run_audited(
            endpoint="window_move",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.windows, "move", window_id=req.window_id, x=req.x, y=req.y
            ),
        )

    async def uia_tree(self, window_id: str, depth: int = 3, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="uia_tree",
            args={"window_id": window_id, "depth": depth},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.uia_tree, window_id, depth),
        )

    async def uia_invoke(self, req: UiaInvokeRequest, client_ip: str = "127.0.0.1") -> Any:
        return await self._run_audited(
            endpoint="uia_invoke",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(self.backend.uia_invoke, req.element_id, req.action, req.value),
        )

    # --- Filesystem ---
    async def fs_read(self, path: str, max_bytes: int = 1048576, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        clean = self._validate_path(path)
        return await self._run_audited(
            endpoint="fs_read",
            args={"path": clean, "max_bytes": max_bytes},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.fs_read, clean, min(max_bytes, 2 * 1024 * 1024)),
        )

    async def fs_list(self, path: str, client_ip: str = "127.0.0.1") -> list[dict[str, Any]]:
        clean = self._validate_path(path)
        return await self._run_audited(
            endpoint="fs_list",
            args={"path": clean},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.fs_list, clean),
        )

    async def fs_search(self, root: str, pattern: str = "*", max_results: int = 100, client_ip: str = "127.0.0.1") -> list[str]:
        clean = self._validate_path(root)
        if "\x00" in pattern:
            raise ServiceError(422, "invalid_pattern", "NUL bytes not allowed in pattern")
        return await self._run_audited(
            endpoint="fs_search",
            args={"root": clean, "pattern": pattern, "max_results": max_results},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.fs_search, clean, pattern, min(max_results, 1000)),
        )

    async def fs_write(self, req: FsWriteRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="fs_write",
            args={"path": req.path, "encoding": req.encoding, "bytes": len(req.content)},
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.fs_write, req.path, req.content, req.encoding, req.create_parents
            ),
        )

    async def fs_delete(self, path: str, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        clean = self._validate_path(path)
        return await self._run_audited(
            endpoint="fs_delete",
            args={"path": clean},
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(self.backend.fs_delete, clean),
        )

    # --- Processes & Services ---
    async def process_list(self, client_ip: str = "127.0.0.1") -> list[dict[str, Any]]:
        return await self._run_audited(
            endpoint="process_list",
            args={},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.processes, "list"),
        )

    async def process_start(self, req: ProcessStartRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="process_start",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(
                self.backend.processes, "start", executable=req.executable, args=req.args, cwd=req.cwd
            ),
        )

    async def process_kill(self, req: ProcessKillRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="process_kill",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: asyncio.to_thread(self.backend.processes, "kill", pid=req.pid, force=req.force),
        )

    async def service_list(self, client_ip: str = "127.0.0.1") -> list[dict[str, Any]]:
        return await self._run_audited(
            endpoint="service_list",
            args={},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(self.backend.services, "list"),
        )

    async def service_control(self, action: str, req: ServiceControlRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        if action not in ("start", "stop"):
            raise ServiceError(422, "invalid_action", "Service action must be start or stop")

        async def _op() -> dict[str, Any]:
            if not self.config.service_control_enabled:
                raise ServiceError(
                    403,
                    "service_control_disabled",
                    "Service control requires administrator privileges and is disabled by default",
                )
            if not self.backend.is_elevated():
                raise ServiceError(
                    403,
                    "elevation_required",
                    "Service control requires administrator privileges; Agent Control runs at Limited privilege",
                )
            return await asyncio.to_thread(self.backend.services, action, name=req.name)

        return await self._run_audited(
            endpoint=f"service_{action}",
            args={"action": action, "name": req.name},
            client_ip=client_ip,
            mutating=True,
            fn=_op,
        )

    # --- Registry ---
    async def registry_read(self, hive: str, path: str, name: str = "", client_ip: str = "127.0.0.1") -> dict[str, Any]:
        clean_hive = self._validate_hive(hive)
        clean_path = self._validate_path(path)
        if "\x00" in name:
            raise ServiceError(422, "invalid_name", "NUL bytes not allowed in registry name")
        return await self._run_audited(
            endpoint="registry_read",
            args={"hive": clean_hive, "path": clean_path, "name": name},
            client_ip=client_ip,
            mutating=False,
            fn=lambda: asyncio.to_thread(
                self.backend.registry, "read", hive=clean_hive, path=clean_path, name=name
            ),
        )

    async def registry_write(self, req: RegistryWriteRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        clean_hive = self._validate_hive(req.hive)

        async def _op() -> dict[str, Any]:
            if clean_hive != "HKCU":
                raise ServiceError(
                    403,
                    "elevation_required",
                    f"Modifying registry hive '{clean_hive}' requires administrator privileges; Agent Control runs at Limited privilege and only permits HKCU modifications",
                )
            return await asyncio.to_thread(
                self.backend.registry,
                "write",
                hive=clean_hive,
                path=req.path,
                name=req.name,
                value=req.value,
                value_type=req.value_type,
            )

        return await self._run_audited(
            endpoint="registry_write",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=_op,
        )

    async def registry_delete(self, req: RegistryDeleteRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        clean_hive = self._validate_hive(req.hive)

        async def _op() -> dict[str, Any]:
            if clean_hive != "HKCU":
                raise ServiceError(
                    403,
                    "elevation_required",
                    f"Deleting from registry hive '{clean_hive}' requires administrator privileges; Agent Control runs at Limited privilege and only permits HKCU modifications",
                )
            return await asyncio.to_thread(
                self.backend.registry, "delete", hive=clean_hive, path=req.path, name=req.name
            )

        return await self._run_audited(
            endpoint="registry_delete",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=_op,
        )

    # --- Notify & Approval ---
    async def notify(self, req: NotifyRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="agent_notify",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: send_notification(
                backend=self.backend,
                title=req.title,
                message=req.message,
                level=req.level,
                sound=req.sound,
                webhook_url=self.config.webhook_url,
            ),
        )

    async def approval(self, req: ApprovalRequest, client_ip: str = "127.0.0.1") -> dict[str, Any]:
        return await self._run_audited(
            endpoint="agent_request_approval",
            args=req.model_dump(),
            client_ip=client_ip,
            mutating=True,
            fn=lambda: run_approval(
                backend=self.backend,
                state=self.state,
                title=req.title,
                message=req.message,
                action_summary=req.action_summary,
                timeout_seconds=req.timeout_seconds,
                webhook_url=self.config.webhook_url,
            ),
        )
