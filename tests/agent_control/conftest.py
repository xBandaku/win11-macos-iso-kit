"""Pytest configuration for agent_control functional, security, and stress tests."""

from __future__ import annotations

import sys
from pathlib import Path

KIT_ROOT = Path(__file__).resolve().parents[2]
AGENT_CONTROL_ROOT = KIT_ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "agent-control"

if str(AGENT_CONTROL_ROOT) not in sys.path:
    sys.path.insert(0, str(AGENT_CONTROL_ROOT))
