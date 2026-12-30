"""Cross-platform filesystem + psutil process backend (for realistic Linux tests)."""

from __future__ import annotations

import base64
import fnmatch
import os
import subprocess
from pathlib import Path
from typing import Any, Callable

import psutil

from ..state import kill_process_tree
from .mock import MockBackend
from .protocol import ExecResult


class CrossPlatformFSBackend(MockBackend):
    """Real filesystem, real psutil processes, and real POSIX subprocesses with process-group timeout kill."""

    def shell_exec(
        self,
        shell: str,
        command: str,
        elevated: bool,
        timeout: float,
        cwd: str | None = None,
        on_pid: Callable[[int], None] | None = None,
    ) -> ExecResult:
        self._record("shell_exec", shell=shell, command=command, elevated=elevated, timeout=timeout, cwd=cwd)
        argv = ["/bin/sh", "-c", command]
        proc = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=cwd,
            start_new_session=True,
        )
        if on_pid:
            on_pid(proc.pid)
        try:
            stdout, stderr = proc.communicate(timeout=timeout)
            return ExecResult(exit_code=proc.returncode or 0, stdout=stdout, stderr=stderr, timed_out=False)
        except subprocess.TimeoutExpired:
            kill_process_tree(proc.pid)
            try:
                stdout, stderr = proc.communicate(timeout=2)
            except Exception:
                stdout, stderr = "", ""
            return ExecResult(exit_code=-1, stdout=stdout, stderr=stderr or "Process timed out", timed_out=True)

    def fs_read(self, path: str, max_bytes: int = 1048576) -> dict[str, Any]:
        p = Path(os.path.normpath(path))
        if not p.is_file():
            raise FileNotFoundError(f"File not found: {p}")
        with p.open("rb") as fh:
            raw = fh.read(max_bytes)
        return {"path": str(p), "size": len(raw), "content": raw.decode("utf-8", errors="replace")}

    def fs_write(self, path: str, content: str, encoding: str = "utf-8", create_parents: bool = False) -> dict[str, Any]:
        p = Path(os.path.normpath(path))
        if create_parents:
            p.parent.mkdir(parents=True, exist_ok=True)
        raw = base64.b64decode(content) if encoding == "base64" else content.encode("utf-8")
        p.write_bytes(raw)
        return {"path": str(p), "bytes_written": len(raw)}

    def fs_list(self, path: str) -> list[dict[str, Any]]:
        p = Path(os.path.normpath(path))
        if not p.is_dir():
            raise FileNotFoundError(f"Directory not found: {p}")
        entries: list[dict[str, Any]] = []
        for child in sorted(p.iterdir(), key=lambda c: c.name):
            try:
                st = child.stat()
                entries.append({"name": child.name, "path": str(child), "size": st.st_size, "is_dir": child.is_dir()})
            except OSError:
                continue
        return entries

    def fs_search(self, root: str, pattern: str, max_results: int = 100) -> list[str]:
        base = Path(os.path.normpath(root))
        if not base.is_dir():
            raise FileNotFoundError(f"Directory not found: {base}")
        matches: list[str] = []
        for dirpath, _, filenames in os.walk(base):
            for fname in filenames:
                if fnmatch.fnmatch(fname, pattern):
                    matches.append(os.path.join(dirpath, fname))
                    if len(matches) >= max_results:
                        return matches
        return matches

    def fs_delete(self, path: str) -> dict[str, Any]:
        p = Path(os.path.normpath(path))
        if not p.exists():
            raise FileNotFoundError(f"Path not found: {p}")
        if p.is_dir():
            p.rmdir()
        else:
            p.unlink()
        return {"deleted": True, "path": str(p)}

    def processes(self, action: str, **kw: Any) -> Any:
        if action == "list":
            out = []
            for proc in psutil.process_iter(["pid", "name", "status"]):
                try:
                    out.append(proc.info)
                except (psutil.NoSuchProcess, psutil.AccessDenied):
                    continue
            return out
        if action == "start":
            argv = [kw["executable"], *kw.get("args", [])]
            proc = subprocess.Popen(argv, cwd=kw.get("cwd"), shell=False, start_new_session=True)
            return {"pid": proc.pid, "executable": kw["executable"]}
        if action == "kill":
            kill_process_tree(int(kw["pid"]))
            return {"killed": True, "pid": int(kw["pid"])}
        raise ValueError(f"Unknown process action: {action}")
