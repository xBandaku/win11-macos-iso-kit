"""Pydantic schemas shared by REST endpoints and MCP tools."""

from __future__ import annotations

from typing import Any, Literal

from pydantic import BaseModel, Field, field_validator


def _reject_nul(value: str) -> str:
    if "\x00" in value:
        raise ValueError("NUL bytes are not allowed")
    return value


class ShellExecRequest(BaseModel):
    shell: Literal["powershell", "cmd"] = "powershell"
    command: str = Field(..., min_length=1, max_length=65536)
    elevated: bool = False
    timeout: float = Field(default=30.0, gt=0.0, le=300.0)
    cwd: str | None = None

    @field_validator("command")
    @classmethod
    def _clean_cmd(cls, v: str) -> str:
        return _reject_nul(v)

    @field_validator("cwd")
    @classmethod
    def _clean_cwd(cls, v: str | None) -> str | None:
        return _reject_nul(v) if v is not None else None


class ShellExecResponse(BaseModel):
    exit_code: int
    stdout: str
    stderr: str
    timed_out: bool = False


class MouseRequest(BaseModel):
    action: Literal["move", "click", "double_click", "right_click", "drag", "scroll"]
    x: int | None = None
    y: int | None = None
    to_x: int | None = None
    to_y: int | None = None
    button: Literal["left", "right", "middle"] = "left"
    clicks: int = Field(default=1, ge=1, le=5)
    delta: int = 0


class KeyboardRequest(BaseModel):
    action: Literal["type", "hotkey", "press"]
    text: str | None = Field(default=None, max_length=16384)
    keys: list[str] | None = Field(default=None, max_length=16)

    @field_validator("text")
    @classmethod
    def _clean_text(cls, v: str | None) -> str | None:
        return _reject_nul(v) if v is not None else None


class WindowFocusRequest(BaseModel):
    window_id: str = Field(..., min_length=1, max_length=256)


class WindowResizeRequest(BaseModel):
    window_id: str = Field(..., min_length=1, max_length=256)
    width: int = Field(..., ge=1, le=16384)
    height: int = Field(..., ge=1, le=16384)


class WindowMoveRequest(BaseModel):
    window_id: str = Field(..., min_length=1, max_length=256)
    x: int = Field(..., ge=-32768, le=32768)
    y: int = Field(..., ge=-32768, le=32768)


class UiaInvokeRequest(BaseModel):
    element_id: str = Field(..., min_length=1, max_length=512)
    action: Literal["click", "invoke", "focus", "set_value", "toggle"] = "invoke"
    value: str | None = Field(default=None, max_length=16384)


class FsWriteRequest(BaseModel):
    path: str = Field(..., min_length=1, max_length=4096)
    content: str = Field(..., max_length=2 * 1024 * 1024)
    encoding: Literal["utf-8", "base64"] = "utf-8"
    create_parents: bool = False

    @field_validator("path")
    @classmethod
    def _clean_path(cls, v: str) -> str:
        return _reject_nul(v)


class ProcessStartRequest(BaseModel):
    executable: str = Field(..., min_length=1, max_length=4096)
    args: list[str] = Field(default_factory=list, max_length=64)
    cwd: str | None = None

    @field_validator("executable")
    @classmethod
    def _clean_exe(cls, v: str) -> str:
        return _reject_nul(v)

    @field_validator("cwd")
    @classmethod
    def _clean_cwd(cls, v: str | None) -> str | None:
        return _reject_nul(v) if v is not None else None


class ProcessKillRequest(BaseModel):
    pid: int = Field(..., ge=1)
    force: bool = True


class ServiceControlRequest(BaseModel):
    name: str = Field(..., min_length=1, max_length=256)

    @field_validator("name")
    @classmethod
    def _clean_name(cls, v: str) -> str:
        v = _reject_nul(v).strip()
        if not v:
            raise ValueError("Service name cannot be empty")
        return v


class RegistryWriteRequest(BaseModel):
    hive: Literal["HKCU", "HKLM"]
    path: str = Field(..., min_length=1, max_length=1024)
    name: str = Field(default="", max_length=256)
    value: Any
    value_type: Literal["REG_SZ", "REG_EXPAND_SZ", "REG_DWORD", "REG_QWORD", "REG_MULTI_SZ", "REG_BINARY"] = "REG_SZ"

    @field_validator("path", "name")
    @classmethod
    def _clean_reg(cls, v: str) -> str:
        return _reject_nul(v)


class RegistryDeleteRequest(BaseModel):
    hive: Literal["HKCU", "HKLM"]
    path: str = Field(..., min_length=1, max_length=1024)
    name: str | None = Field(default=None, max_length=256)

    @field_validator("path")
    @classmethod
    def _clean_reg_path(cls, v: str) -> str:
        return _reject_nul(v)

    @field_validator("name")
    @classmethod
    def _clean_reg_name(cls, v: str | None) -> str | None:
        return _reject_nul(v) if v is not None else None


class NotifyRequest(BaseModel):
    title: str = Field(..., min_length=1, max_length=120)
    message: str = Field(..., min_length=1, max_length=1000)
    level: Literal["info", "success", "warning", "error"] = "info"
    sound: bool = False


class ApprovalRequest(BaseModel):
    title: str = Field(..., min_length=1, max_length=120)
    message: str = Field(..., min_length=1, max_length=1000)
    action_summary: str = Field(..., min_length=1, max_length=500)
    timeout_seconds: float = Field(default=60.0, ge=1.0, le=300.0)


class ApprovalDecisionInput(BaseModel):
    decision: Literal["approved", "denied"]
