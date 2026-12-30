"""Windows interactive-session backend with lazy GUI/Win32 imports (Linux-import-safe)."""

from __future__ import annotations

import base64
import fnmatch
import io
import os
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable

import psutil

from ..state import kill_process_tree
from .protocol import ExecResult


class WindowsBackend:
    """Real Windows 11 backend for interactive desktop sessions (no Session 0)."""

    def is_elevated(self) -> bool:
        if sys.platform != "win32":
            return False
        try:
            import ctypes
            return bool(ctypes.windll.shell32.IsUserAnAdmin())
        except Exception:
            return False

    def shell_exec(
        self,
        shell: str,
        command: str,
        elevated: bool,
        timeout: float,
        cwd: str | None = None,
        on_pid: Callable[[int], None] | None = None,
    ) -> ExecResult:
        if shell == "powershell":
            argv = ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command]
        elif shell == "cmd":
            argv = ["cmd.exe", "/d", "/s", "/c", command]
        else:
            raise ValueError(f"Unsupported shell: {shell}")

        creationflags = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        proc = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=cwd,
            shell=False,
            creationflags=creationflags,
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
            return ExecResult(exit_code=-1, stdout=stdout, stderr=stderr or "Command timed out", timed_out=True)

    def screenshot(self, window_id: str | None = None) -> bytes:
        import mss
        from PIL import Image

        with mss.mss() as sct:
            if window_id:
                import pywinauto
                app = pywinauto.Desktop(backend="uia")
                win = app.window(handle=int(window_id))
                rect = win.rectangle()
                monitor = {
                    "left": rect.left,
                    "top": rect.top,
                    "width": max(1, rect.right - rect.left),
                    "height": max(1, rect.bottom - rect.top),
                }
            else:
                monitor = sct.monitors[1]
            raw = sct.grab(monitor)
            img = Image.frombytes("RGB", raw.size, raw.rgb)
            buf = io.BytesIO()
            img.save(buf, format="PNG")
            return buf.getvalue()

    def mouse(self, action: str, **kw: Any) -> dict[str, Any]:
        import pyautogui
        pyautogui.FAILSAFE = False
        x, y = kw.get("x"), kw.get("y")
        if action == "move":
            pyautogui.moveTo(x, y)
        elif action == "click":
            pyautogui.click(x=x, y=y, clicks=kw.get("clicks", 1), button=kw.get("button", "left"))
        elif action == "double_click":
            pyautogui.doubleClick(x=x, y=y, button=kw.get("button", "left"))
        elif action == "right_click":
            pyautogui.rightClick(x=x, y=y)
        elif action == "drag":
            if x is not None and y is not None:
                pyautogui.moveTo(x, y)
            pyautogui.dragTo(kw.get("to_x"), kw.get("to_y"), button=kw.get("button", "left"))
        elif action == "scroll":
            pyautogui.scroll(int(kw.get("delta", 0)), x=x, y=y)
        else:
            raise ValueError(f"Unsupported mouse action: {action}")
        return {"ok": True, "action": action}

    def keyboard(self, action: str, **kw: Any) -> dict[str, Any]:
        import pyautogui
        pyautogui.FAILSAFE = False
        if action == "type":
            pyautogui.write(kw.get("text") or "", interval=0.01)
        elif action == "press":
            for k in kw.get("keys") or []:
                pyautogui.press(k)
        elif action == "hotkey":
            keys = kw.get("keys") or []
            if keys:
                pyautogui.hotkey(*keys)
        else:
            raise ValueError(f"Unsupported keyboard action: {action}")
        return {"ok": True, "action": action}

    def windows(self, action: str, **kw: Any) -> Any:
        import pywinauto
        desktop = pywinauto.Desktop(backend="uia")
        if action == "list":
            out = []
            for w in desktop.windows():
                try:
                    rect = w.rectangle()
                    out.append({
                        "window_id": str(w.handle),
                        "title": w.window_text(),
                        "x": rect.left,
                        "y": rect.top,
                        "width": rect.width(),
                        "height": rect.height(),
                    })
                except Exception:
                    continue
            return out
        handle = int(kw["window_id"])
        win = desktop.window(handle=handle)
        if action == "focus":
            win.set_focus()
        elif action == "resize":
            rect = win.rectangle()
            win.move_window(rect.left, rect.top, width=int(kw["width"]), height=int(kw["height"]), repaint=True)
        elif action == "move":
            rect = win.rectangle()
            win.move_window(int(kw["x"]), int(kw["y"]), width=rect.width(), height=rect.height(), repaint=True)
        else:
            raise ValueError(f"Unsupported window action: {action}")
        return {"ok": True, "window_id": str(handle), "action": action}

    def uia_tree(self, window_id: str, depth: int = 3) -> dict[str, Any]:
        import pywinauto
        desktop = pywinauto.Desktop(backend="uia")
        win = desktop.window(handle=int(window_id))

        def _walk(ctrl: Any, d: int, idx: str) -> dict[str, Any]:
            node: dict[str, Any] = {
                "element_id": idx,
                "control_type": getattr(ctrl.element_info, "control_type", ""),
                "name": getattr(ctrl.element_info, "name", ""),
                "children": [],
            }
            if d > 0:
                try:
                    for i, child in enumerate(ctrl.children()[:50]):
                        node["children"].append(_walk(child, d - 1, f"{idx}.{i}"))
                except Exception:
                    pass
            return node

        return _walk(win, min(max(depth, 0), 6), str(window_id))

    def uia_invoke(self, element_id: str, action: str, value: str | None = None) -> Any:
        import pywinauto
        parts = element_id.split(".")
        desktop = pywinauto.Desktop(backend="uia")
        ctrl: Any = desktop.window(handle=int(parts[0]))
        for idx in parts[1:]:
            ctrl = ctrl.children()[int(idx)]
        if action in ("click", "invoke"):
            ctrl.click_input()
        elif action == "focus":
            ctrl.set_focus()
        elif action == "set_value":
            ctrl.set_edit_text(value or "")
        elif action == "toggle":
            ctrl.toggle()
        return {"ok": True, "element_id": element_id, "action": action}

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
        out = []
        for child in sorted(p.iterdir(), key=lambda c: c.name):
            try:
                st = child.stat()
                out.append({"name": child.name, "path": str(child), "size": st.st_size, "is_dir": child.is_dir()})
            except OSError:
                continue
        return out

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
            proc = subprocess.Popen(argv, cwd=kw.get("cwd"), shell=False)
            return {"pid": proc.pid, "executable": kw["executable"]}
        if action == "kill":
            kill_process_tree(int(kw["pid"]))
            return {"killed": True, "pid": int(kw["pid"])}
        raise ValueError(f"Unknown process action: {action}")

    def services(self, action: str, **kw: Any) -> Any:
        if action == "list":
            out = []
            for svc in psutil.win_service_iter():
                try:
                    out.append({"name": svc.name(), "display_name": svc.display_name(), "status": svc.status()})
                except Exception:
                    continue
            return out
        name = kw["name"]
        if action == "start":
            subprocess.run(["sc.exe", "start", name], shell=False, check=True, timeout=30)
            return {"name": name, "status": "starting"}
        if action == "stop":
            subprocess.run(["sc.exe", "stop", name], shell=False, check=True, timeout=30)
            return {"name": name, "status": "stopping"}
        raise ValueError(f"Unknown service action: {action}")

    def registry(self, action: str, **kw: Any) -> Any:
        import winreg
        hive_map = {"HKCU": winreg.HKEY_CURRENT_USER, "HKLM": winreg.HKEY_LOCAL_MACHINE}
        hive_key = hive_map[kw["hive"]]
        subkey = kw["path"]
        name = kw.get("name") or ""

        if action == "read":
            with winreg.OpenKey(hive_key, subkey, 0, winreg.KEY_READ) as k:
                val, vtype = winreg.QueryValueEx(k, name)
                return {"hive": kw["hive"], "path": subkey, "name": name, "value": val, "type": vtype}
        if action == "write":
            type_map = {
                "REG_SZ": winreg.REG_SZ,
                "REG_EXPAND_SZ": winreg.REG_EXPAND_SZ,
                "REG_DWORD": winreg.REG_DWORD,
                "REG_QWORD": winreg.REG_QWORD,
                "REG_MULTI_SZ": winreg.REG_MULTI_SZ,
                "REG_BINARY": winreg.REG_BINARY,
            }
            with winreg.CreateKeyEx(hive_key, subkey, 0, winreg.KEY_SET_VALUE) as k:
                winreg.SetValueEx(k, name, 0, type_map[kw.get("value_type", "REG_SZ")], kw["value"])
            return {"ok": True, "hive": kw["hive"], "path": subkey, "name": name}
        if action == "delete":
            with winreg.OpenKey(hive_key, subkey, 0, winreg.KEY_SET_VALUE) as k:
                winreg.DeleteValue(k, name)
            return {"deleted": True, "hive": kw["hive"], "path": subkey, "name": name}
        raise ValueError(f"Unknown registry action: {action}")

    def notify(self, title: str, message: str, level: str = "info", sound: bool = False) -> None:
        if sound:
            try:
                import winsound
                wav = r"C:\Win11MacOS\assets\sounds\alert.wav" if level in ("warning", "error") else r"C:\Win11MacOS\assets\sounds\chime.wav"
                if os.path.isfile(wav):
                    winsound.PlaySound(wav, winsound.SND_FILENAME | winsound.SND_ASYNC)
            except Exception:
                pass
        # Tk lightweight toast fallback if WinRT is unavailable
        try:
            import tkinter as tk
            root = tk.Tk()
            root.overrideredirect(True)
            root.attributes("-topmost", True)
            tk.Label(root, text=f"{title}\n{message}", padx=16, pady=10, bg="#1e1e24", fg="#ffffff").pack()
            root.after(3500, root.destroy)
            root.mainloop()
        except Exception:
            pass

    def request_approval(self, title: str, message: str, action_summary: str, timeout: float = 60.0) -> str:
        # Interactive modal dialog; fail-closed ("denied" on UI failure, "timeout" on expiry)
        try:
            import tkinter as tk
            decision = ["timeout"]
            root = tk.Tk()
            root.title(f"Agent Approval: {title}")
            root.attributes("-topmost", True)
            tk.Label(root, text=title, font=("Segoe UI", 12, "bold"), padx=16, pady=8).pack()
            tk.Label(root, text=message, wraplength=420, padx=16, pady=4).pack()
            tk.Label(root, text=f"Action: {action_summary}", fg="#b45309", wraplength=420, padx=16, pady=6).pack()

            def _choose(val: str) -> None:
                decision[0] = val
                root.destroy()

            frame = tk.Frame(root, pady=12)
            frame.pack()
            tk.Button(frame, text="Approve", width=12, command=lambda: _choose("approved")).pack(side="left", padx=8)
            tk.Button(frame, text="Deny", width=12, command=lambda: _choose("denied")).pack(side="left", padx=8)
            root.protocol("WM_DELETE_WINDOW", lambda: _choose("denied"))
            root.after(int(timeout * 1000), lambda: _choose("timeout"))
            root.mainloop()
            return decision[0]
        except Exception:
            return "denied"

    def metrics(self) -> dict[str, float]:
        return {
            "cpu_percent": round(float(psutil.cpu_percent(interval=None)), 1),
            "ram_percent": round(float(psutil.virtual_memory().percent), 1),
            "net_up_kbps": 0.0,
            "net_down_kbps": 0.0,
        }
