"""Hardened pure-ASGI security middleware: Host, Origin, Auth, Body Cap, Rate Limit."""

from __future__ import annotations

import json
import math
import threading
import time
from collections import deque
from typing import Any

from starlette.types import ASGIApp, Message, Receive, Scope, Send

from .auth import verify_bearer_header
from .config import AgentConfig

HEAVY_ENDPOINTS = frozenset({
    "/api/v1/shell/exec",
    "/api/v1/screen/capture",
    "/api/v1/approval",
})


class SlidingWindowRateLimiter:
    """Thread-safe per-client sliding-window rate limiter (60-second window)."""

    def __init__(self, normal_limit: int = 120, heavy_limit: int = 20, window_s: float = 60.0) -> None:
        self.normal_limit = normal_limit
        self.heavy_limit = heavy_limit
        self.window_s = window_s
        self._lock = threading.Lock()
        self._buckets: dict[tuple[str, str], deque[float]] = {}

    def check(self, client_ip: str, is_heavy: bool) -> tuple[bool, int]:
        now = time.monotonic()
        bucket_kind = "heavy" if is_heavy else "normal"
        limit = self.heavy_limit if is_heavy else self.normal_limit
        key = (client_ip, bucket_kind)
        cutoff = now - self.window_s

        with self._lock:
            dq = self._buckets.get(key)
            if dq is None:
                dq = deque()
                self._buckets[key] = dq
            while dq and dq[0] <= cutoff:
                dq.popleft()
            if len(dq) >= limit:
                retry_after = max(1, int(math.ceil(self.window_s - (now - dq[0]))))
                return False, retry_after
            dq.append(now)
            return True, 0


class _BodyTooLargeError(Exception):
    pass


async def _send_json(send: Send, status: int, body: dict[str, Any], extra_headers: list[tuple[bytes, bytes]] | None = None) -> None:
    payload = json.dumps(body).encode("utf-8")
    headers: list[tuple[bytes, bytes]] = [
        (b"content-type", b"application/json"),
        (b"content-length", str(len(payload)).encode("ascii")),
        (b"x-content-type-options", b"nosniff"),
    ]
    if extra_headers:
        headers.extend(extra_headers)
    await send({"type": "http.response.start", "status": status, "headers": headers})
    await send({"type": "http.response.body", "body": payload})


class SecurityMiddleware:
    """Enforces Host allowlist, Origin rejection, Bearer auth, 413 body cap, and 429 rate limits."""

    def __init__(self, app: ASGIApp, config: AgentConfig, token: str) -> None:
        self.app = app
        self.config = config
        self.token = token
        self.allowed_hosts = config.effective_allowed_hosts()
        self.allowed_origins = config.effective_allowed_origins()
        self.limiter = SlidingWindowRateLimiter(
            normal_limit=config.rate_limit_per_min,
            heavy_limit=config.heavy_rate_limit_per_min,
        )

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        headers = {k.lower(): v.decode("latin-1") for k, v in scope.get("headers", [])}
        path = scope.get("path", "")
        client = scope.get("client")
        client_ip = client[0] if client else "127.0.0.1"

        # 1. Host header allowlist (DNS-rebinding defense)
        host = headers.get(b"host", "").strip().lower()
        if not host or host not in self.allowed_hosts:
            await _send_json(send, 403, {"error": "forbidden_host"})
            return

        # 2. Origin check (strict no cross-origin, never emit Access-Control-Allow-Origin: *)
        origin = headers.get(b"origin", "").strip()
        if origin and origin.lower() not in self.allowed_origins:
            await _send_json(send, 403, {"error": "forbidden_origin"})
            return

        # 3. Constant-time Bearer token auth
        auth_header = headers.get(b"authorization")
        if not verify_bearer_header(auth_header, self.token):
            await _send_json(
                send,
                401,
                {"error": "unauthorized"},
                extra_headers=[(b"www-authenticate", b"Bearer")],
            )
            return

        # 4. Content-Length pre-check (413 Payload Too Large)
        content_length_raw = headers.get(b"content-length")
        if content_length_raw is not None:
            try:
                content_length = int(content_length_raw.strip())
            except ValueError:
                await _send_json(send, 400, {"error": "invalid_content_length"})
                return
            if content_length < 0:
                await _send_json(send, 400, {"error": "invalid_content_length"})
                return
            if content_length > self.config.max_body_bytes:
                await _send_json(send, 413, {"error": "payload_too_large"})
                return

        # 5. Sliding-window rate limit (normal vs heavy)
        is_heavy = path in HEAVY_ENDPOINTS
        allowed, retry_after = self.limiter.check(client_ip, is_heavy=is_heavy)
        if not allowed:
            await _send_json(
                send,
                429,
                {"error": "rate_limit_exceeded"},
                extra_headers=[(b"retry-after", str(retry_after).encode("ascii"))],
            )
            return

        # 6. Streaming body-size enforcement (guards chunked transfer without Content-Length)
        total_bytes = 0
        max_bytes = self.config.max_body_bytes
        response_started = False

        async def guarded_receive() -> Message:
            nonlocal total_bytes
            message = await receive()
            if message["type"] == "http.request":
                chunk = message.get("body", b"")
                total_bytes += len(chunk)
                if total_bytes > max_bytes:
                    raise _BodyTooLargeError()
            return message

        async def tracking_send(message: Message) -> None:
            nonlocal response_started
            if message["type"] == "http.response.start":
                response_started = True
            await send(message)

        try:
            await self.app(scope, guarded_receive, tracking_send)
        except _BodyTooLargeError:
            if not response_started:
                await _send_json(send, 413, {"error": "payload_too_large"})
