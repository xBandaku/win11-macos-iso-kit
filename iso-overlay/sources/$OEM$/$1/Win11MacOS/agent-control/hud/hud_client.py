"""HTTP client for the Live Agent HUD (stdlib-only, bearer-token authenticated)."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

from .hud_state import HudView, parse_status_payload

DEFAULT_BASE_URL = "http://127.0.0.1:8765"
DEFAULT_TOKEN_PATH = r"C:\Win11MacOS\agent-control\secrets\token"


class HudClient:
    """Polls GET /api/v1/status and sends POST /api/v1/control/{pause,resume,kill}."""

    def __init__(
        self,
        *,
        base_url: str | None = None,
        token_path: str | Path | None = None,
        token: str | None = None,
        timeout_s: float = 2.0,
    ) -> None:
        raw_url = base_url or os.environ.get("WIN11MACOS_AGENT_URL") or DEFAULT_BASE_URL
        self.base_url = raw_url.rstrip("/")
        self.timeout_s = timeout_s
        self._explicit_token = token or os.environ.get("WIN11MACOS_AGENT_TOKEN")
        env_path = os.environ.get("WIN11MACOS_AGENT_TOKEN_PATH")
        self.token_path = Path(token_path or env_path or DEFAULT_TOKEN_PATH)
        self._cached_token: str | None = None
        self._cached_mtime: float | None = None

        parsed = urlparse(self.base_url)
        self._host_header = parsed.netloc or "127.0.0.1:8765"

    def load_token(self) -> str | None:
        """Read the ACL-locked bearer token, reloading automatically if rotated."""
        if self._explicit_token:
            return self._explicit_token.strip()
        try:
            stat = self.token_path.stat()
            if self._cached_token is not None and self._cached_mtime == stat.st_mtime:
                return self._cached_token
            token = self.token_path.read_text(encoding="utf-8").strip()
            if not token:
                return None
            self._cached_token = token
            self._cached_mtime = stat.st_mtime
            return token
        except OSError:
            return None

    def _headers(self) -> dict[str, str]:
        headers = {
            "Accept": "application/json",
            "Host": self._host_header,
        }
        token = self.load_token()
        if token:
            headers["Authorization"] = f"Bearer {token}"
        return headers

    def fetch_status(self, *, compact: bool = False) -> HudView:
        """Poll GET /api/v1/status and return a HudView (never raises)."""
        req = Request(
            f"{self.base_url}/api/v1/status",
            headers=self._headers(),
            method="GET",
        )
        try:
            with urlopen(req, timeout=self.timeout_s) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                payload: Any = json.loads(raw)
                return parse_status_payload(payload, compact=compact)
        except HTTPError as exc:
            if exc.code == 401:
                # Force token re-read on next poll in case of rotation
                self._cached_mtime = None
                return parse_status_payload(None, error="unauthorized_401", compact=compact)
            return parse_status_payload(None, error=f"http_{exc.code}", compact=compact)
        except (URLError, TimeoutError, OSError, json.JSONDecodeError) as exc:
            return parse_status_payload(None, error=type(exc).__name__, compact=compact)

    def _post_control(self, action: str) -> tuple[bool, str]:
        if action not in ("pause", "resume", "kill"):
            return (False, "invalid_action")
        headers = self._headers()
        headers["Content-Type"] = "application/json"
        req = Request(
            f"{self.base_url}/api/v1/control/{action}",
            data=b"{}",
            headers=headers,
            method="POST",
        )
        try:
            with urlopen(req, timeout=self.timeout_s) as resp:
                return (200 <= resp.status < 300, f"http_{resp.status}")
        except HTTPError as exc:
            return (False, f"http_{exc.code}")
        except (URLError, TimeoutError, OSError) as exc:
            return (False, type(exc).__name__)

    def pause(self) -> tuple[bool, str]:
        return self._post_control("pause")

    def resume(self) -> tuple[bool, str]:
        return self._post_control("resume")

    def kill(self) -> tuple[bool, str]:
        return self._post_control("kill")
