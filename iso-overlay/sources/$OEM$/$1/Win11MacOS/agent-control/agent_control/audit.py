"""Rotating JSONL audit logger with strict secret/token redaction."""

from __future__ import annotations

import json
import logging
import re
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler
from pathlib import Path
from typing import Any

SENSITIVE_KEY_RE = re.compile(
    r"(?i)(token|secret|password|passwd|authorization|api[_-]?key|private[_-]?key)"
)
BEARER_VALUE_RE = re.compile(r"(?i)(bearer\s+)[A-Za-z0-9._~+/=-]+")
REDACTED = "[REDACTED]"


def sanitize_value(value: Any, active_token: str | None = None, _depth: int = 0) -> Any:
    if _depth > 10:
        return "[TRUNCATED]"
    if isinstance(value, dict):
        out: dict[str, Any] = {}
        for k, v in value.items():
            key_str = str(k)
            if SENSITIVE_KEY_RE.search(key_str):
                out[key_str] = REDACTED
            else:
                out[key_str] = sanitize_value(v, active_token=active_token, _depth=_depth + 1)
        return out
    if isinstance(value, (list, tuple)):
        return [sanitize_value(item, active_token=active_token, _depth=_depth + 1) for item in value[:100]]
    if isinstance(value, str):
        s = BEARER_VALUE_RE.sub(r"\1" + REDACTED, value)
        if active_token and active_token in s:
            s = s.replace(active_token, REDACTED)
        if len(s) > 4096:
            s = s[:4096] + "...[TRUNCATED]"
        return s
    return value


class AuditLogger:
    """Thread-safe rotating JSONL audit log."""

    def __init__(
        self,
        log_path: str | Path,
        max_bytes: int = 10 * 1024 * 1024,
        backup_count: int = 5,
        active_token: str | None = None,
    ) -> None:
        self.log_path = Path(log_path)
        self.active_token = active_token
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        logger_name = f"win11_macos_audit.{id(self)}"
        self._logger = logging.getLogger(logger_name)
        self._logger.setLevel(logging.INFO)
        self._logger.propagate = False
        self._handler = RotatingFileHandler(
            filename=str(self.log_path),
            maxBytes=max_bytes,
            backupCount=backup_count,
            encoding="utf-8",
        )
        self._handler.setFormatter(logging.Formatter("%(message)s"))
        self._logger.addHandler(self._handler)

    def record(
        self,
        *,
        request_id: str,
        client_ip: str,
        endpoint: str,
        args: Any,
        status: int | str,
        duration_ms: float,
        exit_code: int | None = None,
    ) -> dict[str, Any]:
        entry: dict[str, Any] = {
            "ts": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "request_id": request_id,
            "client_ip": client_ip,
            "endpoint": endpoint,
            "args": sanitize_value(args, active_token=self.active_token),
            "status": status,
            "duration_ms": round(duration_ms, 2),
        }
        if exit_code is not None:
            entry["exit_code"] = exit_code
        self._logger.info(json.dumps(entry, separators=(",", ":"), default=str))
        return entry

    def close(self) -> None:
        self._logger.removeHandler(self._handler)
        self._handler.close()
