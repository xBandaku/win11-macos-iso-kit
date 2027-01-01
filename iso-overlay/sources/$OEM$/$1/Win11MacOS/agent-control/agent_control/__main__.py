"""CLI entrypoint: runs Uvicorn HTTP+MCP server (default) or MCP stdio (--stdio)."""

from __future__ import annotations

import argparse
import io
from logging.handlers import RotatingFileHandler
import os
import stat
import sys
import traceback
from pathlib import Path


def _agent_log_path() -> Path:
    local = os.environ.get("LOCALAPPDATA")
    base = Path(local) if local else Path.home()
    return base / "WinMacOS-Agent" / "audit" / "agent-server.log"


_AGENT_LOG_MAX_BYTES = 1024 * 1024
_AGENT_LOG_BACKUPS = 2


def _check_agent_log_path(path: Path) -> None:
    paths = [path.parent.parent, path.parent, path]
    paths.extend(
        Path(f"{path}.{index}") for index in range(1, _AGENT_LOG_BACKUPS + 1)
    )
    for part in paths:
        try:
            attrs = part.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(attrs.st_mode) or (
            getattr(attrs, "st_file_attributes", 0) & 0x400
        ):
            raise OSError("refusing to write agent log through a link")
        if part not in (path.parent.parent, path.parent) and not stat.S_ISREG(attrs.st_mode):
            raise OSError("refusing to write agent log to a non-regular file")


class _AgentRotatingHandler(RotatingFileHandler):
    def __init__(self, path: Path):
        self.path = path
        _check_agent_log_path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        super().__init__(
            str(path),
            mode="a",
            maxBytes=_AGENT_LOG_MAX_BYTES,
            backupCount=_AGENT_LOG_BACKUPS,
            encoding="utf-8",
            delay=False,
        )

    def close(self) -> None:
        # Uvicorn reconfigures logging and closes existing handlers.
        # This handler lives as long as the stdout/stderr stream that owns it.
        if getattr(self, "_owner_closing", False):
            super().close()
        else:
            self.flush()

    def close_owned(self) -> None:
        self._owner_closing = True
        self.close()

    def _open(self):
        _check_agent_log_path(self.path)
        flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND
        flags |= getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
        fd = os.open(str(self.path), flags, 0o600)
        try:
            opened = os.fstat(fd)
            current = self.path.lstat()
            _check_agent_log_path(self.path)
            if not stat.S_ISREG(opened.st_mode) or (
                opened.st_dev, opened.st_ino
            ) != (current.st_dev, current.st_ino):
                raise OSError("agent log changed while opening")
            return os.fdopen(fd, "ab", buffering=0)
        except BaseException:
            os.close(fd)
            raise

    def _trim(self, path: Path) -> None:
        _check_agent_log_path(self.path)
        if not path.exists() or path.stat().st_size <= self.maxBytes:
            return
        flags = os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
        fd = os.open(str(path), flags)
        with os.fdopen(fd, "r+b", buffering=0) as stream:
            size = os.fstat(fd).st_size
            stream.seek(max(0, size - self.maxBytes // 2))
            tail = stream.read(self.maxBytes // 2)
            stream.seek(0)
            stream.write(tail)
            stream.truncate(len(tail))

    def doRollover(self) -> None:
        _check_agent_log_path(self.path)
        if self.stream:
            self.stream.flush()
            self.stream.close()
            self.stream = None
        self._trim(self.path)
        for index in range(1, self.backupCount + 1):
            self._trim(Path(f"{self.path}.{index}"))
        for index in range(self.backupCount - 1, 0, -1):
            source = Path(f"{self.path}.{index}")
            if source.exists():
                os.replace(str(source), f"{self.path}.{index + 1}")
        if self.path.exists():
            os.replace(str(self.path), f"{self.path}.1")
        self.stream = self._open()

    def write_bytes(self, data: bytes) -> None:
        offset = 0
        while offset < len(data):
            _check_agent_log_path(self.path)
            if self.stream is None:
                raise OSError("agent log is closed")
            size = os.fstat(self.stream.fileno()).st_size
            chunk = data[offset:offset + self.maxBytes]
            if size and size + len(chunk) > self.maxBytes:
                self.doRollover()
                continue
            if size >= self.maxBytes:
                self.doRollover()
                continue
            written = self.stream.write(chunk)
            if written != len(chunk):
                raise OSError("could not write the complete agent log entry")
            offset += len(chunk)


class _AgentLogStream(io.TextIOBase):
    """Text stream for pythonw stdout/stderr, backed by a rotating handler."""

    def __init__(self, path: Path):
        super().__init__()
        self._handler = _AgentRotatingHandler(path)
        self._failed = False
        self.name = str(path)
        try:
            if os.fstat(self._handler.stream.fileno()).st_size >= _AGENT_LOG_MAX_BYTES:
                self._handler.doRollover()
            for index in range(1, _AGENT_LOG_BACKUPS + 1):
                self._handler._trim(Path(f"{path}.{index}"))
        except BaseException:
            self._handler.close_owned()
            raise

    @property
    def encoding(self):
        return "utf-8"

    @property
    def errors(self):
        return "backslashreplace"

    def writable(self):
        return True

    def isatty(self):
        return False

    def write(self, text: str) -> int:
        if self.closed:
            raise ValueError("I/O operation on closed file")
        handler = self._handler
        handler.acquire()
        try:
            if not self._failed:
                try:
                    handler.write_bytes(text.encode("utf-8", errors="backslashreplace"))
                except OSError:
                    # Stop logging rather than following a link or growing without a bound.
                    self._failed = True
                    if handler.stream is not None:
                        try:
                            handler.stream.close()
                        except OSError:
                            pass
                        handler.stream = None
        finally:
            handler.release()
        return len(text)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def flush(self):
        handler = getattr(self, "_handler", None)
        if handler is not None and not self.closed:
            handler.acquire()
            try:
                if handler.stream is not None:
                    handler.stream.flush()
            finally:
                handler.release()

    def close(self):
        if not self.closed:
            try:
                handler = getattr(self, "_handler", None)
                if handler is not None:
                    handler.close_owned()
            finally:
                super().close()


def _open_agent_log():
    """Open a per-user log for pythonw.exe, which provides no standard streams."""
    try:
        return _AgentLogStream(_agent_log_path())
    except OSError:
        return open(os.devnull, "w", encoding="utf-8")


_bootstrap_log = None
if __name__ == "__main__" and "--stdio" not in sys.argv[1:] and (
    sys.stdout is None or sys.stderr is None
):
    _bootstrap_log = _open_agent_log()
    if sys.stdout is None:
        sys.stdout = _bootstrap_log
    if sys.stderr is None:
        sys.stderr = _bootstrap_log
    print(f"Agent Control starting (pid {os.getpid()})", file=_bootstrap_log)

try:
    import uvicorn

    from .app import create_app
    from .config import load_config
except BaseException:
    if _bootstrap_log is not None:
        traceback.print_exc(file=_bootstrap_log)
    raise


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

    # Support direct calls to main() with missing standard streams.
    owned_log = None
    saved_stdout, saved_stderr = sys.stdout, sys.stderr
    if sys.stdout is None or sys.stderr is None:
        owned_log = _open_agent_log()
        if sys.stdout is None:
            sys.stdout = owned_log
        if sys.stderr is None:
            sys.stderr = owned_log
    try:
        return _run_server(cfg)
    finally:
        if owned_log is not None:
            import logging

            for name in ("uvicorn", "uvicorn.error", "uvicorn.access"):
                logger = logging.getLogger(name)
                for handler in list(logger.handlers):
                    if getattr(handler, "stream", None) is owned_log:
                        logger.removeHandler(handler)
                        handler.close()
            sys.stdout, sys.stderr = saved_stdout, saved_stderr
            owned_log.close()


def _run_server(cfg) -> int:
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
    try:
        exit_code = main()
    except SystemExit:
        raise
    except BaseException:
        if _bootstrap_log is not None:
            traceback.print_exc(file=_bootstrap_log)
        raise
    else:
        sys.exit(exit_code)
