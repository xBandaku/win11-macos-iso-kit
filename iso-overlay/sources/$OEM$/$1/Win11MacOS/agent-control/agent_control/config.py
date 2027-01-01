"""Configuration loading for Win11 macOS Agent Control."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

from pydantic import BaseModel, Field


class AgentConfig(BaseModel):
    host: str = "127.0.0.1"
    port: int = Field(default=8765, ge=1, le=65535)
    lan_enabled: bool = False
    shell_exec_enabled: bool = False
    service_control_enabled: bool = False
    allowed_hosts: list[str] = Field(
        default_factory=lambda: ["127.0.0.1:8765", "localhost:8765", "127.0.0.1", "localhost"]
    )
    max_body_bytes: int = Field(default=2 * 1024 * 1024, ge=1024)
    rate_limit_per_min: int = Field(default=120, ge=1)
    heavy_rate_limit_per_min: int = Field(default=20, ge=1)
    default_command_timeout: float = Field(default=30.0, gt=0, le=300.0)
    max_command_timeout: float = Field(default=300.0, gt=0, le=300.0)
    token_path: str = r"C:\Win11MacOS\agent-control\secrets\token"
    audit_log_path: str = ""
    audit_max_bytes: int = Field(default=10 * 1024 * 1024, ge=1024)
    audit_backup_count: int = Field(default=5, ge=1, le=20)
    webhook_url: str | None = None
    backend: str = "auto"

    def effective_allowed_hosts(self) -> set[str]:
        hosts = {h.lower() for h in self.allowed_hosts}
        hosts.update({
            f"127.0.0.1:{self.port}",
            f"localhost:{self.port}",
            "127.0.0.1",
            "localhost",
            f"[::1]:{self.port}",
            "[::1]",
        })
        return hosts

    def effective_allowed_origins(self) -> set[str]:
        return {
            f"http://127.0.0.1:{self.port}",
            f"http://localhost:{self.port}",
            f"https://127.0.0.1:{self.port}",
            f"https://localhost:{self.port}",
        }


def load_config(config_path: str | Path | None = None) -> AgentConfig:
    data: dict[str, Any] = {}
    env_path = os.environ.get("AGENT_CONTROL_CONFIG")
    candidates: list[Path] = []
    if config_path is not None:
        candidates.append(Path(config_path))
    if env_path:
        candidates.append(Path(env_path))
    candidates.extend([
        Path(__file__).resolve().parent.parent / "config.json",
        Path(__file__).resolve().parent.parent / "config.default.json",
    ])
    for candidate in candidates:
        if candidate.is_file():
            with candidate.open("r", encoding="utf-8-sig") as fh:
                loaded = json.load(fh)
            if isinstance(loaded, dict):
                data.update(loaded)
            break

    if env_backend := os.environ.get("AGENT_CONTROL_BACKEND"):
        data["backend"] = env_backend
    if env_host := os.environ.get("AGENT_CONTROL_HOST"):
        data["host"] = env_host
    if env_port := os.environ.get("AGENT_CONTROL_PORT"):
        data["port"] = int(env_port)
    if env_token := os.environ.get("AGENT_CONTROL_TOKEN_PATH"):
        data["token_path"] = env_token
    if env_audit := os.environ.get("AGENT_CONTROL_AUDIT_LOG"):
        data["audit_log_path"] = env_audit

    data["audit_log_path"] = resolve_audit_log_path(data.get("audit_log_path"))
    return AgentConfig(**data)


LEGACY_AUDIT_LOG = r"C:\Win11MacOS\logs\agent-audit.jsonl"


def default_audit_log_path() -> str:
    local = os.environ.get("LOCALAPPDATA")
    if local:
        return str(Path(local) / "WinMacOS-Agent" / "audit" / "agent-audit.jsonl")
    return str(Path.home() / "WinMacOS-Agent" / "audit" / "agent-audit.jsonl")


def resolve_audit_log_path(value: object) -> str:
    """Keep the Limited server's audit log inside the current user's profile."""
    text = "" if value is None else str(value).strip()
    expanded = os.path.expandvars(text) if text else ""
    legacy = os.path.normcase(os.path.normpath(LEGACY_AUDIT_LOG))
    if not expanded or os.path.normcase(os.path.normpath(expanded)) == legacy:
        return default_audit_log_path()
    normalized = os.path.normcase(os.path.normpath(expanded))
    kit = os.path.normcase(os.path.normpath(r"C:\Win11MacOS"))
    if normalized == kit or normalized.startswith(kit + os.sep):
        return default_audit_log_path()
    return expanded
