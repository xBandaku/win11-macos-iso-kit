"""Backend factory (AGENT_CONTROL_BACKEND=auto|windows|mock|crossfs)."""

from __future__ import annotations

import sys

from .crossfs import CrossPlatformFSBackend
from .mock import MockBackend
from .protocol import BackendProtocol
from .windows import WindowsBackend


def create_backend(name: str = "auto") -> BackendProtocol:
    key = (name or "auto").strip().lower()
    if key == "auto":
        key = "windows" if sys.platform == "win32" else "mock"
    if key == "windows":
        return WindowsBackend()
    if key == "mock":
        return MockBackend()
    if key == "crossfs":
        return CrossPlatformFSBackend()
    raise ValueError(f"Unknown backend: {name}")


__all__ = [
    "BackendProtocol",
    "CrossPlatformFSBackend",
    "MockBackend",
    "WindowsBackend",
    "create_backend",
]
