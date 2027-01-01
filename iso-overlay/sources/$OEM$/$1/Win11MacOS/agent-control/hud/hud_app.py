"""Scheduled-task entrypoint for the Live Agent HUD (pythonw.exe -m hud.hud_app)."""

from .agent_hud import AgentHud, main

__all__ = ["AgentHud", "main"]

if __name__ == "__main__":
    raise SystemExit(main())
