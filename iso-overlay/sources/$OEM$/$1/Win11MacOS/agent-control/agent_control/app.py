"""FastAPI application factory wiring REST API, MCP Streamable HTTP, and SecurityMiddleware."""

from __future__ import annotations

from contextlib import asynccontextmanager
from typing import Any, Callable

from fastapi import FastAPI, Query, Request
from fastapi.responses import JSONResponse, Response
from mcp.server.transport_security import TransportSecuritySettings
from starlette.types import Receive, Scope, Send

from . import __version__
from .audit import AuditLogger
from .auth import generate_token, load_token
from .backends import BackendProtocol, create_backend
from .config import AgentConfig, load_config
from .mcp_server import build_mcp_server
from .middleware import SecurityMiddleware
from .schemas import (
    ApprovalDecisionInput,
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
from .service import AgentService, ServiceError
from .state import AgentStateManager


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "127.0.0.1"


def create_app(
    *,
    config: AgentConfig | None = None,
    backend: BackendProtocol | None = None,
    token: str | None = None,
    shutdown_callback: Callable[[], None] | None = None,
) -> FastAPI:
    cfg = config or load_config()
    resolved_token = token
    if resolved_token is None:
        try:
            resolved_token = load_token(cfg.token_path)
        except FileNotFoundError:
            resolved_token = generate_token()

    be = backend or create_backend(cfg.backend)
    state = AgentStateManager(lan_enabled=cfg.lan_enabled, shutdown_callback=shutdown_callback)
    audit = AuditLogger(
        log_path=cfg.audit_log_path,
        max_bytes=cfg.audit_max_bytes,
        backup_count=cfg.audit_backup_count,
        active_token=resolved_token,
    )
    service = AgentService(config=cfg, backend=be, state=state, audit=audit)
    mcp = build_mcp_server(service)

    # Our SecurityMiddleware already enforces Host & Origin allowlists; disable duplicate check in MCP app
    mcp_asgi = mcp.streamable_http_app(
        streamable_http_path="/mcp",
        json_response=True,
        stateless_http=True,
        transport_security=TransportSecuritySettings(enable_dns_rebinding_protection=False),
    )

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        async with mcp.session_manager.run():
            yield
        audit.close()

    app = FastAPI(
        title="Win11 macOS AI Agent OS Control",
        version=__version__,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        lifespan=lifespan,
    )

    # Expose internals for tests & __main__
    app.state.config = cfg
    app.state.backend = be
    app.state.agent_state = state
    app.state.audit = audit
    app.state.service = service
    app.state.mcp = mcp
    app.state.token = resolved_token

    @app.exception_handler(ServiceError)
    async def _handle_service_error(_req: Request, exc: ServiceError) -> JSONResponse:
        body: dict[str, Any] = {"error": exc.error}
        if exc.detail and exc.detail != exc.error:
            body["detail"] = exc.detail
        return JSONResponse(status_code=exc.status_code, content=body)

    # --- Status & Control ---
    @app.get("/api/v1/status")
    async def get_status(request: Request) -> dict[str, Any]:
        return await service.status(client_ip=_client_ip(request))

    @app.post("/api/v1/control/pause")
    async def post_pause(request: Request) -> dict[str, Any]:
        return await service.pause(client_ip=_client_ip(request))

    @app.post("/api/v1/control/resume")
    async def post_resume(request: Request) -> dict[str, Any]:
        return await service.resume(client_ip=_client_ip(request))

    @app.post("/api/v1/control/kill")
    async def post_kill(request: Request) -> dict[str, Any]:
        return await service.kill(client_ip=_client_ip(request))

    # --- Shell ---
    @app.post("/api/v1/shell/exec")
    async def post_shell_exec(req: ShellExecRequest, request: Request) -> dict[str, Any]:
        return await service.shell_exec(req, client_ip=_client_ip(request))

    # --- Screen ---
    @app.get("/api/v1/screen/capture")
    async def get_screen_capture(
        request: Request,
        window_id: str | None = Query(default=None),
        format: str = Query(default="base64"),
    ) -> Any:
        result = await service.screen_capture(window_id=window_id, fmt=format, client_ip=_client_ip(request))
        if format == "png":
            return Response(content=result, media_type="image/png")
        return result

    # --- Mouse & Keyboard ---
    @app.post("/api/v1/input/mouse")
    async def post_mouse(req: MouseRequest, request: Request) -> dict[str, Any]:
        return await service.mouse(req, client_ip=_client_ip(request))

    @app.post("/api/v1/input/keyboard")
    async def post_keyboard(req: KeyboardRequest, request: Request) -> dict[str, Any]:
        return await service.keyboard(req, client_ip=_client_ip(request))

    # --- Windows & UIA ---
    @app.get("/api/v1/windows")
    async def get_windows(request: Request) -> list[dict[str, Any]]:
        return await service.window_list(client_ip=_client_ip(request))

    @app.post("/api/v1/windows/focus")
    async def post_window_focus(req: WindowFocusRequest, request: Request) -> Any:
        return await service.window_focus(req, client_ip=_client_ip(request))

    @app.post("/api/v1/windows/resize")
    async def post_window_resize(req: WindowResizeRequest, request: Request) -> Any:
        return await service.window_resize(req, client_ip=_client_ip(request))

    @app.post("/api/v1/windows/move")
    async def post_window_move(req: WindowMoveRequest, request: Request) -> Any:
        return await service.window_move(req, client_ip=_client_ip(request))

    @app.get("/api/v1/uia/tree")
    async def get_uia_tree(
        request: Request,
        window_id: str = Query(..., min_length=1),
        depth: int = Query(default=3, ge=0, le=6),
    ) -> dict[str, Any]:
        return await service.uia_tree(window_id=window_id, depth=depth, client_ip=_client_ip(request))

    @app.post("/api/v1/uia/invoke")
    async def post_uia_invoke(req: UiaInvokeRequest, request: Request) -> Any:
        return await service.uia_invoke(req, client_ip=_client_ip(request))

    # --- Filesystem ---
    @app.get("/api/v1/fs/read")
    async def get_fs_read(
        request: Request,
        path: str = Query(..., min_length=1),
        max_bytes: int = Query(default=1048576, ge=1, le=2097152),
    ) -> dict[str, Any]:
        return await service.fs_read(path=path, max_bytes=max_bytes, client_ip=_client_ip(request))

    @app.get("/api/v1/fs/list")
    async def get_fs_list(request: Request, path: str = Query(..., min_length=1)) -> list[dict[str, Any]]:
        return await service.fs_list(path=path, client_ip=_client_ip(request))

    @app.get("/api/v1/fs/search")
    async def get_fs_search(
        request: Request,
        root: str = Query(..., min_length=1),
        pattern: str = Query(default="*"),
        max_results: int = Query(default=100, ge=1, le=1000),
    ) -> list[str]:
        return await service.fs_search(root=root, pattern=pattern, max_results=max_results, client_ip=_client_ip(request))

    @app.put("/api/v1/fs/write")
    async def put_fs_write(req: FsWriteRequest, request: Request) -> dict[str, Any]:
        return await service.fs_write(req, client_ip=_client_ip(request))

    @app.delete("/api/v1/fs/delete")
    async def delete_fs(request: Request, path: str = Query(..., min_length=1)) -> dict[str, Any]:
        return await service.fs_delete(path=path, client_ip=_client_ip(request))

    # --- Processes & Services ---
    @app.get("/api/v1/processes")
    async def get_processes(request: Request) -> list[dict[str, Any]]:
        return await service.process_list(client_ip=_client_ip(request))

    @app.post("/api/v1/processes/start")
    async def post_process_start(req: ProcessStartRequest, request: Request) -> dict[str, Any]:
        return await service.process_start(req, client_ip=_client_ip(request))

    @app.post("/api/v1/processes/kill")
    async def post_process_kill(req: ProcessKillRequest, request: Request) -> dict[str, Any]:
        return await service.process_kill(req, client_ip=_client_ip(request))

    @app.get("/api/v1/services")
    async def get_services(request: Request) -> list[dict[str, Any]]:
        return await service.service_list(client_ip=_client_ip(request))

    @app.post("/api/v1/services/start")
    async def post_service_start(req: ServiceControlRequest, request: Request) -> dict[str, Any]:
        return await service.service_control("start", req, client_ip=_client_ip(request))

    @app.post("/api/v1/services/stop")
    async def post_service_stop(req: ServiceControlRequest, request: Request) -> dict[str, Any]:
        return await service.service_control("stop", req, client_ip=_client_ip(request))

    # --- Registry ---
    @app.get("/api/v1/registry/read")
    async def get_registry_read(
        request: Request,
        hive: str = Query(...),
        path: str = Query(..., min_length=1),
        name: str = Query(default=""),
    ) -> dict[str, Any]:
        return await service.registry_read(hive=hive, path=path, name=name, client_ip=_client_ip(request))

    @app.post("/api/v1/registry/write")
    async def post_registry_write(req: RegistryWriteRequest, request: Request) -> dict[str, Any]:
        return await service.registry_write(req, client_ip=_client_ip(request))

    @app.post("/api/v1/registry/delete")
    async def post_registry_delete(req: RegistryDeleteRequest, request: Request) -> dict[str, Any]:
        return await service.registry_delete(req, client_ip=_client_ip(request))

    # --- Notify & Approval ---
    @app.post("/api/v1/notify", status_code=202)
    async def post_notify(req: NotifyRequest, request: Request) -> dict[str, Any]:
        return await service.notify(req, client_ip=_client_ip(request))

    @app.post("/api/v1/approval")
    async def post_approval(req: ApprovalRequest, request: Request) -> dict[str, Any]:
        return await service.approval(req, client_ip=_client_ip(request))

    @app.get("/api/v1/approvals/pending")
    async def get_pending_approvals() -> list[dict[str, Any]]:
        return state.list_pending_approvals()

    @app.post("/api/v1/approvals/{request_id}/decision")
    async def post_approval_decision(request_id: str, body: ApprovalDecisionInput) -> dict[str, Any]:
        raise ServiceError(
            403,
            "approval_decision_forbidden",
            "Approvals cannot be decided via the HTTP API; use the local desktop approval dialog",
        )

    # --- Mount MCP Streamable HTTP directly at /mcp without 307 redirect ---
    from starlette.routing import BaseRoute, Match

    class _DirectMcpRoute(BaseRoute):
        def matches(self, scope: Scope) -> tuple[Match, Scope]:
            if scope["type"] == "http" and scope.get("path") in ("/mcp", "/mcp/"):
                return Match.FULL, {"endpoint": mcp_asgi}
            return Match.NONE, {}

        async def handle(self, scope: Scope, receive: Receive, send: Send) -> None:
            patched_scope = dict(scope, path="/mcp")
            await mcp_asgi(patched_scope, receive, send)

    app.router.routes.append(_DirectMcpRoute())
    app.add_middleware(SecurityMiddleware, config=cfg, token=resolved_token)
    return app
