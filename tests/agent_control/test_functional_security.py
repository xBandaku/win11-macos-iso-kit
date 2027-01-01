"""Suite 5: Agent Control Functional + Security + HUD + Zip Package Test Suite."""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import re
import socket
import subprocess
import time
import zipfile
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

import httpx
import pytest

from agent_control.app import create_app
from agent_control.backends.crossfs import CrossPlatformFSBackend
from agent_control.backends.mock import MockBackend
from agent_control.config import AgentConfig
from agent_control.webhook import WebhookSSRRError, dispatch_webhook, validate_webhook_url
from hud.hud_state import (
    AgentState,
    SystemMetrics,
    buttons_for_state,
    compute_net_rates_kbps,
    format_metrics,
    parse_status_payload,
)

KIT_ROOT = Path(__file__).resolve().parents[2]
TEST_TOKEN = "qa-test-secret-token-256bit-hex-0123456789abcdef0123456789abcdef"
VALID_HOST = "127.0.0.1:8765"

EXPECTED_MCP_TOOLS = {
    "agent_status",
    "agent_pause",
    "agent_resume",
    "agent_kill",
    "shell_exec",
    "screen_capture",
    "mouse_control",
    "keyboard_control",
    "window_list",
    "window_focus",
    "window_resize",
    "uia_tree",
    "uia_invoke",
    "fs_read",
    "fs_list",
    "fs_search",
    "fs_write",
    "fs_delete",
    "process_list",
    "process_start",
    "process_kill",
    "service_list",
    "service_control",
    "registry_read",
    "registry_write",
    "registry_delete",
    "agent_notify",
    "agent_request_approval",
}


def make_config(tmp_path: Path, **overrides) -> AgentConfig:
    defaults = dict(
        host="127.0.0.1",
        port=8765,
        lan_enabled=False,
        token_path=str(tmp_path / "token"),
        audit_log_path=str(tmp_path / "audit.jsonl"),
        audit_max_bytes=1048576,
        audit_backup_count=3,
        max_body_bytes=1048576,
        rate_limit_per_min=600,
        heavy_rate_limit_per_min=120,
        backend="mock",
    )
    defaults.update(overrides)
    return AgentConfig(**defaults)


def auth_headers(token: str = TEST_TOKEN, **extra) -> dict[str, str]:
    h = {"Host": VALID_HOST, "Authorization": f"Bearer {token}"}
    h.update(extra)
    return h


async def _run_with_client(app, fn):
    async with app.router.lifespan_context(app):
        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url=f"http://{VALID_HOST}") as client:
            return await fn(client)


# ---------------------------------------------------------------------------
# 1. Auth, Host, Origin, Body Cap, Rate Limit, Localhost Default
# ---------------------------------------------------------------------------


def test_localhost_default_bind():
    cfg = AgentConfig()
    assert cfg.host == "127.0.0.1"
    assert cfg.lan_enabled is False
    assert "127.0.0.1:8765" in cfg.effective_allowed_hosts()
    assert "0.0.0.0:8765" not in cfg.effective_allowed_hosts()


@pytest.mark.asyncio
async def test_auth_host_origin_and_headers(tmp_path: Path):
    app = create_app(config=make_config(tmp_path), backend=MockBackend(), token=TEST_TOKEN)

    async def check(client: httpx.AsyncClient):
        # Missing token -> 401 + WWW-Authenticate: Bearer
        r = await client.get("/api/v1/status", headers={"Host": VALID_HOST})
        assert r.status_code == 401
        assert "bearer" in r.headers.get("www-authenticate", "").lower()

        # Wrong token -> 401 + WWW-Authenticate: Bearer
        r = await client.get("/api/v1/status", headers=auth_headers(token="wrong-token"))
        assert r.status_code == 401
        assert "bearer" in r.headers.get("www-authenticate", "").lower()

        # Valid token + valid Host -> 200
        r = await client.get("/api/v1/status", headers=auth_headers())
        assert r.status_code == 200
        data = r.json()
        assert "system_metrics" in data
        assert "cpu_percent" in data["system_metrics"]
        assert "ram_percent" in data["system_metrics"]
        assert r.headers.get("access-control-allow-origin") != "*"

        # Bad Host -> 403
        r = await client.get("/api/v1/status", headers={"Host": "evil.example.com", "Authorization": f"Bearer {TEST_TOKEN}"})
        assert r.status_code == 403
        assert r.json()["error"] == "forbidden_host"

        # Cross-origin Origin -> 403 and NO Access-Control-Allow-Origin: *
        r = await client.get("/api/v1/status", headers=auth_headers(Origin="https://evil.example.com"))
        assert r.status_code == 403
        assert r.json()["error"] == "forbidden_origin"
        assert "access-control-allow-origin" not in {k.lower() for k in r.headers}

    await _run_with_client(app, check)


@pytest.mark.asyncio
async def test_malformed_input_and_oversized_body_413(tmp_path: Path):
    app = create_app(
        config=make_config(tmp_path, max_body_bytes=2048),
        backend=MockBackend(),
        token=TEST_TOKEN,
    )

    async def check(client: httpx.AsyncClient):
        # Malformed JSON -> 400 or 422
        r = await client.post(
            "/api/v1/notify",
            content=b"{not-valid-json",
            headers=auth_headers(**{"Content-Type": "application/json"}),
        )
        assert r.status_code in (400, 422)

        # Oversized body -> 413
        big_payload = json.dumps({"title": "Big", "message": "A" * 4096}).encode("utf-8")
        r = await client.post(
            "/api/v1/notify",
            content=big_payload,
            headers=auth_headers(**{"Content-Type": "application/json"}),
        )
        assert r.status_code == 413

    await _run_with_client(app, check)


@pytest.mark.asyncio
async def test_rate_limit_429_and_retry_after(tmp_path: Path):
    app = create_app(
        config=make_config(tmp_path, rate_limit_per_min=5, heavy_rate_limit_per_min=2),
        backend=MockBackend(),
        token=TEST_TOKEN,
    )

    async def check(client: httpx.AsyncClient):
        statuses = []
        retry_after = None
        for _ in range(7):
            r = await client.get("/api/v1/windows", headers=auth_headers())
            statuses.append(r.status_code)
            if r.status_code == 429:
                retry_after = r.headers.get("retry-after")
        assert statuses[:5] == [200] * 5
        assert 429 in statuses[5:]
        assert retry_after is not None and int(retry_after) >= 1

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------
# 2. Input Validation (Registry Hive, NUL Paths) & No-Shell-Spawn Invariant
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_invalid_registry_hive_and_nul_path_422(tmp_path: Path):
    app = create_app(config=make_config(tmp_path), backend=MockBackend(), token=TEST_TOKEN)

    async def check(client: httpx.AsyncClient):
        # Invalid registry hive -> 422
        r = await client.post(
            "/api/v1/registry/write",
            json={"hive": "HKCR", "path": "Software\\Test", "name": "k", "value": "v"},
            headers=auth_headers(),
        )
        assert r.status_code == 422

        # NUL byte in fs path -> 422
        r = await client.put(
            "/api/v1/fs/write",
            json={"path": "/tmp/bad\x00path.txt", "content": "hi"},
            headers=auth_headers(),
        )
        assert r.status_code == 422

        # NUL byte in registry path -> 422
        r = await client.post(
            "/api/v1/registry/write",
            json={"hive": "HKCU", "path": "Software\\Bad\x00Key", "name": "k", "value": "v"},
            headers=auth_headers(),
        )
        assert r.status_code == 422

    await _run_with_client(app, check)


@pytest.mark.asyncio
async def test_non_shell_endpoints_never_spawn_shell(tmp_path: Path):
    fs_root = tmp_path / "fs_sandbox"
    fs_root.mkdir()
    target_file = fs_root / "hello.txt"

    app = create_app(
        config=make_config(tmp_path, backend="crossfs"),
        backend=CrossPlatformFSBackend(),
        token=TEST_TOKEN,
    )

    def _forbid(*args, **kwargs):
        raise AssertionError(f"Non-shell endpoint spawned a subprocess/shell: {args} {kwargs}")

    async def check(client: httpx.AsyncClient):
        with (
            patch("subprocess.Popen", side_effect=_forbid),
            patch("subprocess.run", side_effect=_forbid),
            patch("os.system", side_effect=_forbid),
            patch("asyncio.create_subprocess_shell", side_effect=_forbid),
        ):
            r = await client.get("/api/v1/status", headers=auth_headers())
            assert r.status_code == 200

            r = await client.put(
                "/api/v1/fs/write",
                json={"path": str(target_file), "content": "safe-content", "create_parents": True},
                headers=auth_headers(),
            )
            assert r.status_code == 200

            r = await client.get("/api/v1/fs/read", params={"path": str(target_file)}, headers=auth_headers())
            assert r.status_code == 200
            assert r.json()["content"] == "safe-content"

            r = await client.get("/api/v1/fs/list", params={"path": str(fs_root)}, headers=auth_headers())
            assert r.status_code == 200
            assert any(e["name"] == "hello.txt" for e in r.json())

            r = await client.get("/api/v1/fs/search", params={"root": str(fs_root), "pattern": "*.txt"}, headers=auth_headers())
            assert r.status_code == 200
            assert str(target_file) in r.json()

            r = await client.delete("/api/v1/fs/delete", params={"path": str(target_file)}, headers=auth_headers())
            assert r.status_code == 200
            assert not target_file.exists()

            r = await client.get("/api/v1/windows", headers=auth_headers())
            assert r.status_code == 200

            r = await client.get("/api/v1/services", headers=auth_headers())
            assert r.status_code == 200

            r = await client.post(
                "/api/v1/notify",
                json={"title": "Test", "message": "No shell", "level": "info"},
                headers=auth_headers(),
            )
            assert r.status_code == 202

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------
# 3. Command Timeout Tree-Kill (Real Linux Subprocess via CrossPlatformFSBackend)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_command_timeout_tree_kill(tmp_path: Path):
    pid_file = tmp_path / "child.pid"
    app = create_app(
        config=make_config(tmp_path, backend="crossfs", shell_exec_enabled=True),
        backend=CrossPlatformFSBackend(),
        token=TEST_TOKEN,
    )

    async def check(client: httpx.AsyncClient):
        cmd = f"sleep 30 & echo $! > {pid_file}; sleep 30"
        t0 = time.monotonic()
        r = await client.post(
            "/api/v1/shell/exec",
            json={"command": cmd, "shell": "powershell", "timeout": 1.0},
            headers=auth_headers(),
        )
        elapsed = time.monotonic() - t0
        assert r.status_code == 200
        body = r.json()
        assert body["timed_out"] is True
        assert elapsed < 5.0

        # Give OS a brief moment to reap and verify child process is dead
        await asyncio.sleep(0.15)
        if pid_file.is_file():
            child_pid = int(pid_file.read_text().strip())
            alive = True
            try:
                os.kill(child_pid, 0)
            except ProcessLookupError:
                alive = False
            assert not alive, f"Child process {child_pid} survived timeout tree-kill!"

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_h1_shell_exec_disabled_by_default_and_never_elevated(tmp_path: Path):
    # Default config: shell_exec_enabled is False -> 403 shell_exec_disabled
    app_default = create_app(config=make_config(tmp_path / "def"), backend=MockBackend(), token=TEST_TOKEN)

    async def check_default(client: httpx.AsyncClient):
        r = await client.post(
            "/api/v1/shell/exec",
            json={"command": "echo hi", "shell": "powershell"},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "shell_exec_disabled"

    await _run_with_client(app_default, check_default)

    # Even when opted in (shell_exec_enabled=True), elevated=True is ALWAYS refused
    app_optin = create_app(
        config=make_config(tmp_path / "optin", shell_exec_enabled=True),
        backend=MockBackend(),
        token=TEST_TOKEN,
    )

    async def check_optin(client: httpx.AsyncClient):
        r = await client.post(
            "/api/v1/shell/exec",
            json={"command": "whoami", "shell": "powershell", "elevated": True},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "elevation_not_allowed"

        r_ok = await client.post(
            "/api/v1/shell/exec",
            json={"command": "echo ok", "shell": "powershell", "elevated": False},
            headers=auth_headers(),
        )
        assert r_ok.status_code == 200

    await _run_with_client(app_optin, check_optin)


@pytest.mark.asyncio
async def test_h1_hklm_writes_service_control_and_self_approval_blocked(tmp_path: Path):
    app = create_app(config=make_config(tmp_path), backend=MockBackend(), token=TEST_TOKEN)

    async def check(client: httpx.AsyncClient):
        # HKLM write -> 403 elevation_required
        r = await client.post(
            "/api/v1/registry/write",
            json={"hive": "HKLM", "path": "Software\\Win11MacOS", "name": "k", "value": "v"},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "elevation_required"

        # HKLM delete -> 403 elevation_required
        r = await client.post(
            "/api/v1/registry/delete",
            json={"hive": "HKLM", "path": "Software\\Win11MacOS", "name": "k"},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "elevation_required"

        # HKCU write still succeeds
        r = await client.post(
            "/api/v1/registry/write",
            json={"hive": "HKCU", "path": "Software\\Win11MacOS", "name": "k", "value": "v"},
            headers=auth_headers(),
        )
        assert r.status_code == 200

        # Service stop/start disabled by default -> 403 service_control_disabled
        r = await client.post(
            "/api/v1/services/stop",
            json={"name": "WinDefend"},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "service_control_disabled"

        # HTTP API self-approval decision is forbidden -> 403 approval_decision_forbidden
        r = await client.post(
            "/api/v1/approvals/fake-req-id/decision",
            json={"decision": "approved"},
            headers=auth_headers(),
        )
        assert r.status_code == 403
        assert r.json()["error"] == "approval_decision_forbidden"

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------
# 4. Rotating JSONL Audit + Token / Authorization Redaction
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_rotating_jsonl_audit_and_redaction(tmp_path: Path):
    audit_path = tmp_path / "audit.jsonl"
    app = create_app(
        config=make_config(tmp_path, audit_log_path=str(audit_path), audit_max_bytes=1024, audit_backup_count=2),
        backend=MockBackend(),
        token=TEST_TOKEN,
    )

    async def check(client: httpx.AsyncClient):
        # Generate enough audited calls (including token-like strings) to trigger rotation
        for i in range(25):
            r = await client.post(
                "/api/v1/notify",
                json={
                    "title": f"Audit-{i}",
                    "message": f"Authorization: Bearer {TEST_TOKEN} secret={TEST_TOKEN}",
                    "level": "info",
                },
                headers=auth_headers(),
            )
            assert r.status_code == 202

    await _run_with_client(app, check)

    log_files = sorted(tmp_path.glob("audit.jsonl*"))
    assert len(log_files) >= 2, f"Expected log rotation to create backup files, got {log_files}"

    total_entries = 0
    for lf in log_files:
        raw = lf.read_text(encoding="utf-8")
        assert TEST_TOKEN not in raw, f"Raw token leaked into audit log {lf}"
        for line in raw.splitlines():
            if not line.strip():
                continue
            rec = json.loads(line)
            assert "ts" in rec and "request_id" in rec and "endpoint" in rec and "status" in rec and "duration_ms" in rec
            total_entries += 1
    assert len(log_files) <= 3
    assert total_entries >= 5


# ---------------------------------------------------------------------------
# 5. Pause (423 Fail-Closed), Resume, Kill Switch
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_pause_resume_and_kill_switch(tmp_path: Path):
    shutdown_called = {"count": 0}
    app = create_app(
        config=make_config(tmp_path),
        backend=MockBackend(),
        token=TEST_TOKEN,
        shutdown_callback=lambda: shutdown_called.__setitem__("count", shutdown_called["count"] + 1),
    )

    async def check(client: httpx.AsyncClient):
        # Pause
        r = await client.post("/api/v1/control/pause", headers=auth_headers())
        assert r.status_code == 200
        assert r.json()["state"] == "paused"

        # Status stays reachable while paused
        r = await client.get("/api/v1/status", headers=auth_headers())
        assert r.status_code == 200
        assert r.json()["state"] == "paused"

        # Mutating endpoints + /notify + /approval fail closed with 423 agent_paused
        paused_calls = [
            client.post("/api/v1/shell/exec", json={"command": "echo hi"}, headers=auth_headers()),
            client.put("/api/v1/fs/write", json={"path": "/tmp/x", "content": "x"}, headers=auth_headers()),
            client.post("/api/v1/notify", json={"title": "T", "message": "M", "level": "info"}, headers=auth_headers()),
            client.post(
                "/api/v1/approval",
                json={"title": "A", "message": "M", "action_summary": "S", "timeout_seconds": 2.0},
                headers=auth_headers(),
            ),
        ]
        for coro in paused_calls:
            resp = await coro
            assert resp.status_code == 423
            assert resp.json()["error"] == "agent_paused"

        # Resume restores operations
        r = await client.post("/api/v1/control/resume", headers=auth_headers())
        assert r.status_code == 200
        assert r.json()["state"] in ("idle", "connected", "active")

        r = await client.post("/api/v1/notify", json={"title": "T", "message": "Resumed", "level": "success"}, headers=auth_headers())
        assert r.status_code == 202

        # Kill switch triggers shutdown_callback and marks state stopped
        r = await client.post("/api/v1/control/kill", headers=auth_headers())
        assert r.status_code == 200
        assert r.json()["state"] == "stopped"
        assert shutdown_called["count"] == 1

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------
# 6. Notify & Approval (Approved, Denied, Fail-Closed Timeout)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_notify_and_approval_decisions(tmp_path: Path):
    # Approved
    app_ok = create_app(
        config=make_config(tmp_path / "ok"),
        backend=MockBackend(approval_decision="approved"),
        token=TEST_TOKEN,
    )

    async def check_ok(client: httpx.AsyncClient):
        for lvl in ("info", "success", "warning", "error"):
            r = await client.post("/api/v1/notify", json={"title": "T", "message": "M", "level": lvl}, headers=auth_headers())
            assert r.status_code == 202
        r = await client.post("/api/v1/notify", json={"title": "T", "message": "M", "level": "critical"}, headers=auth_headers())
        assert r.status_code == 422

        r = await client.post(
            "/api/v1/approval",
            json={"title": "Confirm", "message": "Run?", "action_summary": "test", "timeout_seconds": 5.0},
            headers=auth_headers(),
        )
        assert r.status_code == 200
        assert r.json()["decision"] == "approved"

    await _run_with_client(app_ok, check_ok)

    # Denied
    app_deny = create_app(
        config=make_config(tmp_path / "deny"),
        backend=MockBackend(approval_decision="denied"),
        token=TEST_TOKEN,
    )

    async def check_deny(client: httpx.AsyncClient):
        r = await client.post(
            "/api/v1/approval",
            json={"title": "Confirm", "message": "Run?", "action_summary": "test", "timeout_seconds": 5.0},
            headers=auth_headers(),
        )
        assert r.status_code == 200
        assert r.json()["decision"] == "denied"

    await _run_with_client(app_deny, check_deny)

    # Timeout -> fail-closed "timeout"
    app_to = create_app(
        config=make_config(tmp_path / "timeout"),
        backend=MockBackend(approval_decision="approved", approval_delay=3.0),
        token=TEST_TOKEN,
    )

    async def check_timeout(client: httpx.AsyncClient):
        r = await client.post(
            "/api/v1/approval",
            json={"title": "Confirm", "message": "Slow?", "action_summary": "test", "timeout_seconds": 1.0},
            headers=auth_headers(),
        )
        assert r.status_code == 200
        assert r.json()["decision"] == "timeout"

    await _run_with_client(app_to, check_timeout)


# ---------------------------------------------------------------------------
# 7. MCP Protocol (/mcp initialize, tools/list 28 tools, tools/call parity & auth)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_mcp_protocol_initialize_list_call_and_auth(tmp_path: Path):
    app = create_app(config=make_config(tmp_path), backend=MockBackend(), token=TEST_TOKEN)

    mcp_headers = auth_headers(Accept="application/json, text/event-stream", **{"Content-Type": "application/json"})

    async def check(client: httpx.AsyncClient):
        # Auth enforced on /mcp
        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "qa", "version": "1"}}},
            headers={"Host": VALID_HOST, "Accept": "application/json, text/event-stream"},
        )
        assert r.status_code == 401

        # Initialize
        r = await client.post(
            "/mcp",
            json={
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "qa-suite", "version": "1.0"},
                },
            },
            headers=mcp_headers,
        )
        assert r.status_code == 200
        init_body = r.json()
        assert "result" in init_body

        # tools/list -> all 28 tools
        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            headers=mcp_headers,
        )
        assert r.status_code == 200
        tools = r.json()["result"]["tools"]
        tool_names = {t["name"] for t in tools}
        assert len(tool_names) == 28, f"Expected 28 MCP tools, got {len(tool_names)}: {sorted(tool_names)}"
        assert tool_names == EXPECTED_MCP_TOOLS

        # tools/call parity: agent_status
        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "agent_status", "arguments": {}}},
            headers=mcp_headers,
        )
        assert r.status_code == 200
        call_res = r.json()["result"]
        assert not call_res.get("isError", False)

        # tools/call parity: pause -> mutating tool returns error/paused, resume restores
        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "agent_pause", "arguments": {}}},
            headers=mcp_headers,
        )
        assert r.status_code == 200
        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "shell_exec", "arguments": {"command": "echo hi"}}},
            headers=mcp_headers,
        )
        assert r.status_code == 200
        assert r.json()["result"].get("isError") is True or "agent_paused" in json.dumps(r.json())

        r = await client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "agent_resume", "arguments": {}}},
            headers=mcp_headers,
        )
        assert r.status_code == 200

    await _run_with_client(app, check)


# ---------------------------------------------------------------------------
# 8. Webhook SSRF Guard
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "bad_url",
    [
        "http://example.com/hook",
        "https://127.0.0.1/hook",
        "https://169.254.169.254/latest/meta-data/",
        "https://10.0.0.1/hook",
        "https://192.168.1.1/hook",
        "https://100.64.0.1/hook",
        "https://[::1]/hook",
        "https://[fe80::1]/hook",
        "https://[fc00::1]/hook",
        "https://[::ffff:127.0.0.1]/hook",
        "https://user:pass@example.com/hook",
    ],
)
def test_webhook_ssrf_blocked_urls(bad_url: str):
    with pytest.raises(WebhookSSRRError):
        validate_webhook_url(bad_url)


@pytest.mark.asyncio
async def test_webhook_blocks_redirect_to_private_and_disables_redirects():
    fake_addr = [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 443))]
    captured_init_kwargs = {}

    class FakeAsyncClient:
        def __init__(self, **kwargs):
            captured_init_kwargs.update(kwargs)

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def post(self, url, **kwargs):
            # Simulate a 302 redirect to AWS metadata / loopback
            resp = MagicMock()
            resp.status_code = 302
            resp.headers = {"Location": "http://169.254.169.254/latest/meta-data/"}
            # Ensure local bearer token is never in headers
            hdrs = {k.lower(): v for k, v in kwargs.get("headers", {}).items()}
            assert "authorization" not in hdrs
            return resp

    with (
        patch("agent_control.webhook.socket.getaddrinfo", return_value=fake_addr),
        patch("agent_control.webhook.httpx.AsyncClient", FakeAsyncClient),
    ):
        ok = await dispatch_webhook("https://hooks.example.com/notify", {"event": "test"})
        assert ok is False  # 302 is NOT followed and NOT 2xx
        assert captured_init_kwargs.get("follow_redirects") is False


# ---------------------------------------------------------------------------
# 9. HUD State Machine & Metrics Formatting
# ---------------------------------------------------------------------------


def test_hud_state_all_6_states_and_metrics():
    # All 6 states
    for st in (
        AgentState.IDLE,
        AgentState.CONNECTED,
        AgentState.ACTIVE,
        AgentState.PAUSED,
        AgentState.STOPPED,
        AgentState.UNREACHABLE,
    ):
        view = parse_status_payload(
            {
                "state": st.value,
                "active_action": "shell_exec" if st == AgentState.ACTIVE else None,
                "system_metrics": {
                    "cpu_percent": 37.4,
                    "ram_percent": 62.1,
                    "ram_used_gb": 9.9,
                    "ram_total_gb": 16.0,
                    "net_up_kbps": 128.5,
                    "net_down_kbps": 2048.0,
                },
            }
        )
        assert view.state == st
        assert view.color.startswith("#")
        btns = buttons_for_state(st)
        if st in (AgentState.IDLE, AgentState.CONNECTED, AgentState.ACTIVE):
            assert btns.pause_action == "pause" and btns.pause_enabled and btns.kill_enabled
        elif st == AgentState.PAUSED:
            assert btns.pause_action == "resume" and btns.pause_enabled and btns.kill_enabled
        else:
            assert btns.pause_action is None and not btns.pause_enabled and not btns.kill_enabled

    # Transport error -> UNREACHABLE
    err_view = parse_status_payload(None, error="connection refused")
    assert err_view.state == AgentState.UNREACHABLE

    # Metrics formatting
    m = SystemMetrics(cpu_percent=42.0, ram_percent=55.0, ram_used_gb=8.8, ram_total_gb=16.0, net_up_kbps=50.0, net_down_kbps=1536.0)
    full = format_metrics(m, compact=False)
    compact = format_metrics(m, compact=True)
    assert "CPU 42%" in full and "RAM 55%" in full and "8.8/16G" in full and "↑" in full and "↓" in full
    assert "CPU 42%" in compact and "RAM 55%" in compact and "↑" not in compact

    up_kbps, down_kbps = compute_net_rates_kbps(1024, 2048, 3072, 6144, 2.0)
    assert up_kbps == 1.0 and down_kbps == 2.0


# ---------------------------------------------------------------------------
# 10. Zip Package Verification (entries, checksums.sha256, zero secrets)
# ---------------------------------------------------------------------------


def test_zip_package_verification():
    zip_path = KIT_ROOT / "artifacts" / "win11-macos-iso-kit.zip"
    zip_sha_path = KIT_ROOT / "artifacts" / "win11-macos-iso-kit.zip.sha256"
    checksums_path = KIT_ROOT / "checksums.sha256"

    assert zip_path.is_file(), f"Missing {zip_path}"
    assert zip_sha_path.is_file(), f"Missing {zip_sha_path}"
    assert checksums_path.is_file(), f"Missing {checksums_path}"

    # Verify zip sha256 file
    expected_zip_sha = zip_sha_path.read_text(encoding="utf-8").strip().split()[0].lower()
    actual_zip_sha = hashlib.sha256(zip_path.read_bytes()).hexdigest().lower()
    assert actual_zip_sha == expected_zip_sha

    # Parse checksums.sha256
    expected_entries: dict[str, str] = {}
    for line in checksums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        sha, rel = line.split(None, 1)
        expected_entries[rel.strip()] = sha.lower()

    assert len(expected_entries) >= 100

    secret_re = re.compile(
        r"(-----BEGIN [A-Z ]+ PRIVATE KEY-----|ghp_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})"
    )

    with zipfile.ZipFile(zip_path, "r") as zf:
        names = [n for n in zf.namelist() if not n.endswith("/")]
        non_manifest = [n for n in names if n != "checksums.sha256"]
        assert "checksums.sha256" in names
        assert len(non_manifest) == len(expected_entries), f"Zip entries ({len(non_manifest)}) != checksums.sha256 ({len(expected_entries)})"

        for rel, exp_sha in expected_entries.items():
            # Allow either exact rel or single top-level prefix folder
            matched = rel if rel in names else next((n for n in names if n.endswith("/" + rel)), None)
            assert matched is not None, f"Missing entry in zip: {rel}"
            data = zf.read(matched)
            assert hashlib.sha256(data).hexdigest().lower() == exp_sha, f"Checksum mismatch in zip for {rel}"

            # Check no secret/token files or leaked private keys
            assert not matched.endswith((".pem", ".key", ".pfx", ".p12"))
            assert "/token" not in matched and not matched.endswith("token")
            if len(data) < 2_000_000:
                text = data.decode("utf-8", errors="ignore")
                assert not secret_re.search(text), f"Potential secret found in zip entry {matched}"



# Phase 2: reuse the behavioral PowerShell checks in the agent-control suite.
import importlib.util as _phase2_importlib
import sys as _phase2_sys


def _phase2_load():
    directory = KIT_ROOT / "tests" / "desktop_extras"
    inserted = str(directory) not in _phase2_sys.path
    if inserted:
        _phase2_sys.path.insert(0, str(directory))
    try:
        spec = _phase2_importlib.spec_from_file_location(
            "phase2_conditional_security", directory / "test_conditional_security.py")
        module = _phase2_importlib.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    finally:
        if inserted:
            _phase2_sys.path.remove(str(directory))


_phase2 = _phase2_load()



@pytest.mark.parametrize("script", ["Install-AgentControl.ps1", "Toggle-AgentControl.ps1"])
def test_phase2_agent_token_label_enforced(tmp_path, script):
    if os.name == "nt":
        pytest.skip("uses POSIX mock tools")
    _phase2.test_token_requires_verified_high_integrity(tmp_path, script, "medium-label", 0, 0, "Medium", 0)


@pytest.mark.parametrize("script", ["Install-AgentControl.ps1", "Toggle-AgentControl.ps1"])
def test_phase2_agent_token_icacls_error_enforced(tmp_path, script):
    if os.name == "nt":
        pytest.skip("uses POSIX mock tools")
    _phase2.test_token_requires_verified_high_integrity(tmp_path, script, "set-failed", 5, 0, "High", 0)


def test_phase2_agent_purge_elevated_preserves_profile(tmp_path):
    _phase2.test_purge_browser_profile_respects_elevation(tmp_path, "elevated")


def test_phase2_agent_purge_standard_user_deletes_profile(tmp_path):
    _phase2.test_purge_browser_profile_respects_elevation(tmp_path, "standard")


def test_phase2_agent_files_signer_exact(tmp_path):
    _phase2.test_files_requires_exact_publisher_and_certificate(tmp_path, "partial-subject")


def test_phase2_agent_cursor_report_actual_result(tmp_path):
    _phase2.test_cursor_trust_report_uses_actual_verification(tmp_path, "mismatch")


def test_phase2_agent_trust_report_logs_path(tmp_path):
    _phase2.test_first_logon_rejects_wrong_or_missing_trust_report(tmp_path, "report-wrong-path")
