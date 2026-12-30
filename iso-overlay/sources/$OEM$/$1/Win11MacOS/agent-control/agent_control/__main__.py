"""CLI entrypoint: runs Uvicorn HTTP+MCP server (default) or MCP stdio (--stdio)."""

from __future__ import annotations

import argparse
import sys

import uvicorn

from .app import create_app
from .config import load_config


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Win11 macOS AI Agent OS Control")
    parser.add_argument("--config", default=None, help="Path to config.json")
    parser.add_argument("--stdio", action="store_true", help="Run MCP server over stdio instead of HTTP")
    parser.add_argument("--host", default=None, help="Override bind host")
    parser.add_argument("--port", type=int, default=None, help="Override bind port")
    args = parser.parse_args(argv)

    cfg = load_config(args.config)
    if args.host:
        cfg.host = args.host
    if args.port:
        cfg.port = args.port

    # Refuse non-loopback bind unless lan_enabled is explicitly true
    if not cfg.lan_enabled and cfg.host not in ("127.0.0.1", "localhost", "::1"):
        cfg.host = "127.0.0.1"

    if args.stdio:
        app = create_app(config=cfg)
        app.state.mcp.run(transport="stdio")
        return 0

    server_holder: dict[str, uvicorn.Server] = {}

    def _trigger_shutdown() -> None:
        srv = server_holder.get("server")
        if srv is not None:
            srv.should_exit = True

    app = create_app(config=cfg, shutdown_callback=_trigger_shutdown)
    uv_config = uvicorn.Config(
        app=app,
        host=cfg.host,
        port=cfg.port,
        log_level="info",
        access_log=False,
    )
    server = uvicorn.Server(uv_config)
    server_holder["server"] = server
    server.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
