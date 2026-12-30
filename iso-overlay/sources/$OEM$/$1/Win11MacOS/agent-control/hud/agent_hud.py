"""Lightweight translucent macOS-style floating top-bar Agent HUD (tkinter + Win32).

Displays live Agent Control state (Idle / Connected / Active / Paused / Stopped / Unreachable),
iStat Menus-style CPU %, RAM %, and Network up/down meters, plus one-click Pause/Resume and
Kill-Switch controls.

Safe to import on Linux (tkinter and Win32 ctypes are only used when launching the GUI).
"""

from __future__ import annotations

import argparse
import signal
import sys
import threading
from typing import Any

from .hud_client import HudClient
from .hud_state import HudStateMachine, HudView

# macOS dark-glass pill palette
BG_PILL = "#1C1E26"
BG_BUTTON = "#2C2F3D"
BG_BUTTON_HOVER = "#3A3F52"
BG_KILL = "#4A1E24"
BG_KILL_HOVER = "#7A242E"
FG_PRIMARY = "#F2F4F8"
FG_MUTED = "#A0A6B8"
FG_DISABLED = "#5A6072"
BORDER_SUBTLE = "#323646"


def _apply_win32_toolwindow_style(root: Any) -> None:
    """Apply WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE and Win11 rounded corners on Windows."""
    if sys.platform != "win32":
        return
    try:
        import ctypes

        hwnd = ctypes.windll.user32.GetParent(root.winfo_id()) or root.winfo_id()
        GWL_EXSTYLE = -20
        WS_EX_TOOLWINDOW = 0x00000080
        WS_EX_TOPMOST = 0x00000008
        style = ctypes.windll.user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
        ctypes.windll.user32.SetWindowLongW(
            hwnd, GWL_EXSTYLE, style | WS_EX_TOOLWINDOW | WS_EX_TOPMOST
        )

        # Windows 11 DWM rounded corners (DWMWCP_ROUND = 2)
        DWMWA_WINDOW_CORNER_PREFERENCE = 33
        pref = ctypes.c_int(2)
        ctypes.windll.dwmapi.DwmSetWindowAttribute(
            hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ctypes.byref(pref), ctypes.sizeof(pref)
        )
    except Exception:
        # Best-effort native polish; tkinter pill still functions without it
        pass


class AgentHud:
    """Floating translucent macOS-style top-bar HUD pill."""

    def __init__(
        self,
        *,
        client: HudClient | None = None,
        poll_interval_ms: int = 1500,
        alpha: float = 0.90,
    ) -> None:
        import tkinter as tk

        self._tk = tk
        self.client = client or HudClient()
        self.poll_interval_ms = max(500, poll_interval_ms)
        self.machine = HudStateMachine(compact=False)
        self._stop_event = threading.Event()
        self._drag_offset = (0, 0)
        self._busy_control = False

        self.root = tk.Tk()
        self.root.title("Win11MacOS Agent HUD")
        self.root.overrideredirect(True)
        self.root.attributes("-topmost", True)
        try:
            self.root.attributes("-alpha", max(0.5, min(1.0, alpha)))
        except tk.TclError:
            pass
        self.root.configure(bg=BORDER_SUBTLE)

        self._build_widgets()
        self._position_top_center()
        self.root.update_idletasks()
        _apply_win32_toolwindow_style(self.root)

        self.root.protocol("WM_DELETE_WINDOW", self.close)
        self._render(self.machine.view)

    def _build_widgets(self) -> None:
        tk = self._tk

        self.container = tk.Frame(
            self.root,
            bg=BG_PILL,
            padx=10,
            pady=4,
            highlightthickness=1,
            highlightbackground=BORDER_SUBTLE,
        )
        self.container.pack(fill="both", expand=True)

        # Status dot canvas
        self.dot_canvas = tk.Canvas(
            self.container,
            width=10,
            height=10,
            bg=BG_PILL,
            highlightthickness=0,
        )
        self.dot_id = self.dot_canvas.create_oval(1, 1, 9, 9, fill="#8E8E93", outline="")
        self.dot_canvas.pack(side="left", padx=(0, 6))

        # Status label
        self.status_label = tk.Label(
            self.container,
            text="Unreachable",
            fg=FG_PRIMARY,
            bg=BG_PILL,
            font=("Segoe UI Variable", 9, "bold"),
        )
        self.status_label.pack(side="left", padx=(0, 10))

        # Pending approvals badge (hidden when 0)
        self.approval_label = tk.Label(
            self.container,
            text="",
            fg="#1C1E26",
            bg="#FF9F0A",
            font=("Segoe UI Variable", 8, "bold"),
            padx=5,
            pady=1,
        )

        # iStat-style system metrics label
        self.metrics_label = tk.Label(
            self.container,
            text="CPU --  RAM --  ↑--  ↓--",
            fg=FG_MUTED,
            bg=BG_PILL,
            font=("Consolas", 8),
        )
        self.metrics_label.pack(side="left", padx=(0, 10))

        # Compact toggle button
        self.compact_btn = tk.Button(
            self.container,
            text="−",
            command=self._toggle_compact,
            fg=FG_MUTED,
            bg=BG_BUTTON,
            activeforeground=FG_PRIMARY,
            activebackground=BG_BUTTON_HOVER,
            relief="flat",
            bd=0,
            padx=6,
            pady=1,
            font=("Segoe UI Variable", 8, "bold"),
            cursor="hand2",
        )
        self.compact_btn.pack(side="left", padx=(0, 4))

        # Pause / Resume button
        self.pause_btn = tk.Button(
            self.container,
            text="Pause",
            command=self._on_pause_resume,
            fg=FG_PRIMARY,
            bg=BG_BUTTON,
            activeforeground=FG_PRIMARY,
            activebackground=BG_BUTTON_HOVER,
            disabledforeground=FG_DISABLED,
            relief="flat",
            bd=0,
            padx=8,
            pady=1,
            font=("Segoe UI Variable", 8, "bold"),
            cursor="hand2",
        )
        self.pause_btn.pack(side="left", padx=(0, 4))

        # Kill-Switch button
        self.kill_btn = tk.Button(
            self.container,
            text="Kill",
            command=self._on_kill,
            fg="#FFD6D6",
            bg=BG_KILL,
            activeforeground="#FFFFFF",
            activebackground=BG_KILL_HOVER,
            disabledforeground=FG_DISABLED,
            relief="flat",
            bd=0,
            padx=8,
            pady=1,
            font=("Segoe UI Variable", 8, "bold"),
            cursor="hand2",
        )
        self.kill_btn.pack(side="left")

        # Make the pill draggable from background/labels
        for widget in (self.container, self.dot_canvas, self.status_label, self.metrics_label):
            widget.bind("<ButtonPress-1>", self._start_drag)
            widget.bind("<B1-Motion>", self._on_drag)

    def _position_top_center(self) -> None:
        self.root.update_idletasks()
        screen_w = self.root.winfo_screenwidth()
        win_w = max(360, self.root.winfo_reqwidth())
        x = max(0, (screen_w - win_w) // 2)
        y = 34  # Just below Seelen 30px top menu bar
        self.root.geometry(f"+{x}+{y}")

    def _start_drag(self, event: Any) -> None:
        self._drag_offset = (event.x_root - self.root.winfo_x(), event.y_root - self.root.winfo_y())

    def _on_drag(self, event: Any) -> None:
        x = event.x_root - self._drag_offset[0]
        y = max(0, event.y_root - self._drag_offset[1])
        self.root.geometry(f"+{x}+{y}")

    def _toggle_compact(self) -> None:
        view = self.machine.set_compact(not self.machine.compact)
        self.compact_btn.configure(text="+" if self.machine.compact else "−")
        self._render(view)

    def _render(self, view: HudView) -> None:
        self.dot_canvas.itemconfig(self.dot_id, fill=view.color)
        self.status_label.configure(text=view.label)
        self.metrics_label.configure(text=view.metrics_text)

        if view.pending_approvals > 0:
            self.approval_label.configure(text=f"Approve ({view.pending_approvals})")
            if not self.approval_label.winfo_ismapped():
                self.approval_label.pack(side="left", padx=(0, 8), before=self.metrics_label)
        elif self.approval_label.winfo_ismapped():
            self.approval_label.pack_forget()

        self.pause_btn.configure(
            text=view.buttons.pause_label,
            state="normal" if (view.buttons.pause_enabled and not self._busy_control) else "disabled",
        )
        self.kill_btn.configure(
            state="normal" if (view.buttons.kill_enabled and not self._busy_control) else "disabled",
        )

    def _poll_loop(self) -> None:
        while not self._stop_event.is_set():
            view = self.client.fetch_status(compact=self.machine.compact)
            self.machine.view = view
            if not self._stop_event.is_set():
                try:
                    self.root.after(0, self._render, view)
                except Exception:
                    break
            self._stop_event.wait(self.poll_interval_ms / 1000.0)

    def _run_control_async(self, action: str) -> None:
        if self._busy_control:
            return
        self._busy_control = True
        self._render(self.machine.view)

        def _worker() -> None:
            if action == "pause":
                ok, detail = self.client.pause()
            elif action == "resume":
                ok, detail = self.client.resume()
            else:
                ok, detail = self.client.kill()

            next_view = self.machine.apply_control_result(action, ok, None if ok else detail)

            def _finish() -> None:
                self._busy_control = False
                self._render(next_view)

            if not self._stop_event.is_set():
                try:
                    self.root.after(0, _finish)
                except Exception:
                    pass

        threading.Thread(target=_worker, name=f"hud-{action}", daemon=True).start()

    def _on_pause_resume(self) -> None:
        action = self.machine.view.buttons.pause_action
        if action in ("pause", "resume"):
            self._run_control_async(action)

    def _on_kill(self) -> None:
        from tkinter import messagebox

        confirmed = messagebox.askyesno(
            "Kill Agent Control?",
            "Stop the AI Agent Control server and cancel any running tasks?",
            parent=self.root,
        )
        if confirmed:
            self._run_control_async("kill")

    def run(self) -> None:
        poller = threading.Thread(target=self._poll_loop, name="hud-poller", daemon=True)
        poller.start()
        try:
            self.root.mainloop()
        finally:
            self._stop_event.set()

    def close(self) -> None:
        self._stop_event.set()
        try:
            self.root.destroy()
        except Exception:
            pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Win11 macOS-Edition Live Agent HUD")
    parser.add_argument("--url", default=None, help="Agent Control base URL (default: http://127.0.0.1:8765)")
    parser.add_argument("--token-path", default=None, help="Path to ACL-locked bearer token file")
    parser.add_argument("--poll-ms", type=int, default=1500, help="Status poll interval in ms (default: 1500)")
    parser.add_argument("--alpha", type=float, default=0.90, help="Window opacity 0.5..1.0 (default: 0.90)")
    args = parser.parse_args(argv)

    client = HudClient(base_url=args.url, token_path=args.token_path)
    hud = AgentHud(client=client, poll_interval_ms=args.poll_ms, alpha=args.alpha)

    def _handle_signal(_sig: int, _frame: Any) -> None:
        hud.close()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, _handle_signal)
        except (ValueError, OSError):
            pass

    hud.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
