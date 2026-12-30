"""MCP 2.x Server exposing full parity with the REST API via AgentService."""

from __future__ import annotations

from typing import Any

from mcp.server import MCPServer

from . import __version__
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
    WindowResizeRequest,
)
from .service import AgentService, ServiceError


def _wrap_service_error(exc: ServiceError) -> RuntimeError:
    return RuntimeError(f"{exc.status_code}:{exc.error}: {exc.detail or exc.error}")


def build_mcp_server(service: AgentService) -> MCPServer:
    mcp = MCPServer("win11-macos-agent", version=__version__)

    @mcp.tool()
    async def agent_status() -> dict[str, Any]:
        """Get current agent state, uptime, pending approvals, and system metrics."""
        return await service.status()

    @mcp.tool()
    async def agent_pause() -> dict[str, Any]:
        """Pause all mutating agent actions (returns 423 agent_paused until resumed)."""
        return await service.pause()

    @mcp.tool()
    async def agent_resume() -> dict[str, Any]:
        """Resume mutating agent actions after pause."""
        return await service.resume()

    @mcp.tool()
    async def agent_kill() -> dict[str, Any]:
        """Emergency kill switch: cancel tasks, terminate subprocesses, deny pending approvals, and stop server."""
        return await service.kill()

    @mcp.tool()
    async def shell_exec(
        command: str,
        shell: str = "powershell",
        elevated: bool = False,
        timeout: float = 30.0,
        cwd: str | None = None,
    ) -> dict[str, Any]:
        """Execute a command in powershell or cmd with bounded timeout and process-tree cleanup."""
        try:
            req = ShellExecRequest(shell=shell, command=command, elevated=elevated, timeout=timeout, cwd=cwd)  # type: ignore[arg-type]
            return await service.shell_exec(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def screen_capture(window_id: str | None = None) -> dict[str, Any]:
        """Capture the desktop or a specific window as base64-encoded PNG."""
        try:
            return await service.screen_capture(window_id=window_id, fmt="base64")
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def mouse_control(
        action: str,
        x: int | None = None,
        y: int | None = None,
        to_x: int | None = None,
        to_y: int | None = None,
        button: str = "left",
        clicks: int = 1,
        delta: int = 0,
    ) -> dict[str, Any]:
        """Control the mouse (move, click, double_click, right_click, drag, scroll)."""
        try:
            req = MouseRequest(action=action, x=x, y=y, to_x=to_x, to_y=to_y, button=button, clicks=clicks, delta=delta)  # type: ignore[arg-type]
            return await service.mouse(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def keyboard_control(
        action: str,
        text: str | None = None,
        keys: list[str] | None = None,
    ) -> dict[str, Any]:
        """Control the keyboard (type, hotkey, press)."""
        try:
            req = KeyboardRequest(action=action, text=text, keys=keys)  # type: ignore[arg-type]
            return await service.keyboard(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def window_list() -> list[dict[str, Any]]:
        """List top-level windows."""
        try:
            return await service.window_list()
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def window_focus(window_id: str) -> Any:
        """Focus a window by window_id."""
        try:
            return await service.window_focus(WindowFocusRequest(window_id=window_id))
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def window_resize(window_id: str, width: int, height: int) -> Any:
        """Resize a window by window_id."""
        try:
            return await service.window_resize(WindowResizeRequest(window_id=window_id, width=width, height=height))
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def uia_tree(window_id: str, depth: int = 3) -> dict[str, Any]:
        """Inspect UI Automation element tree for a window."""
        try:
            return await service.uia_tree(window_id=window_id, depth=depth)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def uia_invoke(element_id: str, action: str = "invoke", value: str | None = None) -> Any:
        """Invoke a UI Automation action on an element."""
        try:
            req = UiaInvokeRequest(element_id=element_id, action=action, value=value)  # type: ignore[arg-type]
            return await service.uia_invoke(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def fs_read(path: str, max_bytes: int = 1048576) -> dict[str, Any]:
        """Read a file up to max_bytes."""
        try:
            return await service.fs_read(path=path, max_bytes=max_bytes)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def fs_list(path: str) -> list[dict[str, Any]]:
        """List directory contents."""
        try:
            return await service.fs_list(path=path)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def fs_search(root: str, pattern: str = "*", max_results: int = 100) -> list[str]:
        """Search for files matching glob pattern under root."""
        try:
            return await service.fs_search(root=root, pattern=pattern, max_results=max_results)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def fs_write(path: str, content: str, encoding: str = "utf-8", create_parents: bool = False) -> dict[str, Any]:
        """Write text or base64 content to a file."""
        try:
            req = FsWriteRequest(path=path, content=content, encoding=encoding, create_parents=create_parents)  # type: ignore[arg-type]
            return await service.fs_write(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def fs_delete(path: str) -> dict[str, Any]:
        """Delete a file or empty directory."""
        try:
            return await service.fs_delete(path=path)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def process_list() -> list[dict[str, Any]]:
        """List running processes."""
        try:
            return await service.process_list()
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def process_start(executable: str, args: list[str] | None = None, cwd: str | None = None) -> dict[str, Any]:
        """Start a process directly (no shell)."""
        try:
            req = ProcessStartRequest(executable=executable, args=args or [], cwd=cwd)
            return await service.process_start(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def process_kill(pid: int, force: bool = True) -> dict[str, Any]:
        """Kill a process and its children by PID."""
        try:
            return await service.process_kill(ProcessKillRequest(pid=pid, force=force))
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def service_list() -> list[dict[str, Any]]:
        """List Windows services."""
        try:
            return await service.service_list()
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def service_control(action: str, name: str) -> dict[str, Any]:
        """Start or stop a Windows service."""
        try:
            return await service.service_control(action, ServiceControlRequest(name=name))
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def registry_read(hive: str, path: str, name: str = "") -> dict[str, Any]:
        """Read a Windows registry value (HKCU or HKLM only)."""
        try:
            return await service.registry_read(hive=hive, path=path, name=name)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def registry_write(
        hive: str,
        path: str,
        name: str,
        value: Any,
        value_type: str = "REG_SZ",
    ) -> dict[str, Any]:
        """Write a Windows registry value (HKCU or HKLM only)."""
        try:
            req = RegistryWriteRequest(hive=hive, path=path, name=name, value=value, value_type=value_type)  # type: ignore[arg-type]
            return await service.registry_write(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def registry_delete(hive: str, path: str, name: str | None = None) -> dict[str, Any]:
        """Delete a Windows registry value (HKCU or HKLM only)."""
        try:
            req = RegistryDeleteRequest(hive=hive, path=path, name=name)
            return await service.registry_delete(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def agent_notify(
        title: str,
        message: str,
        level: str = "info",
        sound: bool = False,
    ) -> dict[str, Any]:
        """Display a desktop notification to the user."""
        try:
            req = NotifyRequest(title=title, message=message, level=level, sound=sound)  # type: ignore[arg-type]
            return await service.notify(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    @mcp.tool()
    async def agent_request_approval(
        title: str,
        message: str,
        action_summary: str,
        timeout_seconds: float = 60.0,
    ) -> dict[str, Any]:
        """Request interactive user approval (fail-closed on timeout or UI error)."""
        try:
            req = ApprovalRequest(
                title=title,
                message=message,
                action_summary=action_summary,
                timeout_seconds=timeout_seconds,
            )
            return await service.approval(req)
        except ServiceError as exc:
            raise _wrap_service_error(exc) from exc

    return mcp
