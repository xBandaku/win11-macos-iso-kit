"""Windows hot corners helper. Uses only the Python standard library."""

from __future__ import annotations

import json
import logging
import os
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from corner_logic import MAX_CONFIG_BYTES, CornerState, HotCornerDetector, MonitorRect, Sample, load_corner_state, read_config_file, rects_cover_monitor  # noqa: E402

POLL_SECONDS = 0.030
SHIPPED_CONFIG_PATH = HERE / "config.json"


def user_agent_dir() -> Path:
    local = os.environ.get("LOCALAPPDATA")
    if local:
        return Path(local) / "WinMacOS-Agent"
    return Path.home() / "WinMacOS-Agent"


def user_hotcorners_dir() -> Path:
    return user_agent_dir() / "hotcorners"


CONFIG_PATH = user_hotcorners_dir() / "config.json"


def _is_link(path: Path) -> bool:
    try:
        return path.is_symlink() or bool(getattr(path.lstat(), "st_file_attributes", 0) & 0x400)
    except OSError:
        return False


def migrate_hotcorners_config() -> None:
    """Copy the shipped config once when the per-user config is absent. Never follow links."""
    destination = CONFIG_PATH
    if destination.exists() or destination.is_symlink():
        return
    source = SHIPPED_CONFIG_PATH
    if _is_link(source) or not source.is_file():
        logging.warning("Hot corners config was not migrated because the shipped config is missing or a link: %s", source)
        return
    parent = destination.parent
    current = parent
    while True:
        if current.exists() and _is_link(current):
            logging.warning("Hot corners config was not migrated because a user folder is a link: %s", current)
            return
        if current.parent == current:
            break
        current = current.parent
    parent.mkdir(parents=True, exist_ok=True)
    if _is_link(parent):
        logging.warning("Hot corners config was not migrated because the user folder is a link: %s", parent)
        return
    data = source.read_bytes()
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(destination, flags, 0o600)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)
    logging.info("Migrated hot corners config from %s to %s", source, destination)

VK_LWIN = 0x5B
VK_TAB = 0x09
VK_D = 0x44
SHORTCUTS = {
    "task_view": (VK_LWIN, VK_TAB),
    "show_desktop": (VK_LWIN, VK_D),
}


def load_config(path: Path = CONFIG_PATH) -> dict:
    return read_config_file(path)


def config_signature(path: Path = CONFIG_PATH):
    """Return a bounded snapshot used to detect configuration changes."""
    try:
        with open(path, "rb") as stream:
            return stream.read(MAX_CONFIG_BYTES + 1)
    except OSError as exc:
        return ("error", type(exc).__name__, str(exc))


class WindowsDesktop:
    """Thin ctypes wrapper around the required Win32 APIs."""

    def __init__(self) -> None:
        if sys.platform != "win32":
            raise RuntimeError("Hot corners can only run on Windows")

        import ctypes
        from ctypes import wintypes

        self.ctypes = ctypes
        self.wintypes = wintypes
        user32 = ctypes.WinDLL("user32", use_last_error=True)
        self.user32 = user32

        class MOUSEINPUT(ctypes.Structure):
            _fields_ = [
                ("dx", wintypes.LONG),
                ("dy", wintypes.LONG),
                ("mouseData", wintypes.DWORD),
                ("dwFlags", wintypes.DWORD),
                ("time", wintypes.DWORD),
                ("dwExtraInfo", ctypes.c_size_t),
            ]

        class KEYBDINPUT(ctypes.Structure):
            _fields_ = [
                ("wVk", wintypes.WORD),
                ("wScan", wintypes.WORD),
                ("dwFlags", wintypes.DWORD),
                ("time", wintypes.DWORD),
                ("dwExtraInfo", ctypes.c_size_t),
            ]

        class HARDWAREINPUT(ctypes.Structure):
            _fields_ = [
                ("uMsg", wintypes.DWORD),
                ("wParamL", wintypes.WORD),
                ("wParamH", wintypes.WORD),
            ]

        class INPUTUNION(ctypes.Union):
            _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]

        class INPUT(ctypes.Structure):
            _fields_ = [("type", wintypes.DWORD), ("union", INPUTUNION)]

        class MONITORINFO(ctypes.Structure):
            _fields_ = [
                ("cbSize", wintypes.DWORD),
                ("rcMonitor", wintypes.RECT),
                ("rcWork", wintypes.RECT),
                ("dwFlags", wintypes.DWORD),
            ]

        self.INPUT = INPUT
        self.MONITORINFO = MONITORINFO

        user32.GetCursorPos.argtypes = [ctypes.POINTER(wintypes.POINT)]
        user32.GetCursorPos.restype = wintypes.BOOL
        user32.GetAsyncKeyState.argtypes = [ctypes.c_int]
        user32.GetAsyncKeyState.restype = ctypes.c_short
        user32.GetForegroundWindow.argtypes = []
        user32.GetForegroundWindow.restype = wintypes.HWND
        user32.GetDesktopWindow.argtypes = []
        user32.GetDesktopWindow.restype = wintypes.HWND
        user32.GetShellWindow.argtypes = []
        user32.GetShellWindow.restype = wintypes.HWND
        user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
        user32.GetWindowRect.restype = wintypes.BOOL
        user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
        user32.GetClassNameW.restype = ctypes.c_int
        user32.MonitorFromWindow.argtypes = [wintypes.HWND, wintypes.DWORD]
        user32.MonitorFromWindow.restype = wintypes.HANDLE
        user32.MonitorFromPoint.argtypes = [wintypes.POINT, wintypes.DWORD]
        user32.MonitorFromPoint.restype = wintypes.HANDLE
        user32.GetMonitorInfoW.argtypes = [wintypes.HANDLE, ctypes.POINTER(MONITORINFO)]
        user32.GetMonitorInfoW.restype = wintypes.BOOL
        user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.GetWindowLongW.restype = ctypes.c_long
        user32.IsZoomed.argtypes = [wintypes.HWND]
        user32.IsZoomed.restype = wintypes.BOOL
        user32.SendInput.argtypes = [wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int]
        user32.SendInput.restype = wintypes.UINT

        try:
            # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
            fn = user32.SetProcessDpiAwarenessContext
            fn.argtypes = [ctypes.c_void_p]
            fn.restype = wintypes.BOOL
            if not fn(ctypes.c_void_p(-4)):
                user32.SetProcessDPIAware()
        except (AttributeError, OSError):
            try:
                user32.SetProcessDPIAware()
            except (AttributeError, OSError):
                pass

        self._mutex = None

    def acquire_single_instance(self) -> bool:
        ctypes = self.ctypes
        wintypes = self.wintypes
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
        kernel32.CreateMutexW.restype = wintypes.HANDLE
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle.restype = wintypes.BOOL
        ctypes.set_last_error(0)
        handle = kernel32.CreateMutexW(None, False, "Local\\Win11MacOS-HotCorners")
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())
        if ctypes.get_last_error() == 183:  # ERROR_ALREADY_EXISTS
            kernel32.CloseHandle(handle)
            return False
        self._mutex = handle
        return True

    def session_id(self) -> int:
        ctypes = self.ctypes
        wintypes = self.wintypes
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.ProcessIdToSessionId.argtypes = [wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
        kernel32.ProcessIdToSessionId.restype = wintypes.BOOL
        sid = wintypes.DWORD()
        if not kernel32.ProcessIdToSessionId(os.getpid(), ctypes.byref(sid)):
            raise ctypes.WinError(ctypes.get_last_error())
        return int(sid.value)

    def _monitor_rect(self, monitor) -> MonitorRect:
        info = self.MONITORINFO()
        info.cbSize = self.ctypes.sizeof(info)
        if not monitor or not self.user32.GetMonitorInfoW(monitor, self.ctypes.byref(info)):
            raise self.ctypes.WinError(self.ctypes.get_last_error())
        r = info.rcMonitor
        return MonitorRect(r.left, r.top, r.right, r.bottom)

    def primary_monitor(self) -> MonitorRect:
        monitor = self.user32.MonitorFromPoint(self.wintypes.POINT(0, 0), 1)  # MONITOR_DEFAULTTOPRIMARY
        return self._monitor_rect(monitor)

    def fullscreen(self) -> bool:
        hwnd = self.user32.GetForegroundWindow()
        if not hwnd:
            return False
        if hwnd == self.user32.GetDesktopWindow() or hwnd == self.user32.GetShellWindow():
            return False
        name = self.ctypes.create_unicode_buffer(256)
        self.user32.GetClassNameW(hwnd, name, len(name))
        if name.value in ("Progman", "WorkerW", "XamlExplorerHostIslandWindow", "MultitaskingViewFrame", "TaskSwitcherWnd"):
            return False
        rect = self.wintypes.RECT()
        if not self.user32.GetWindowRect(hwnd, self.ctypes.byref(rect)):
            return False
        # Maximized windows and windows with a normal caption are not fullscreen.
        style = self.user32.GetWindowLongW(hwnd, -16) & 0xFFFFFFFF  # GWL_STYLE
        if self.user32.IsZoomed(hwnd) or (style & 0x00C00000) == 0x00C00000:
            return False  # WS_CAPTION
        monitor = self.user32.MonitorFromWindow(hwnd, 2)  # MONITOR_DEFAULTTONEAREST
        m = self._monitor_rect(monitor)
        return rects_cover_monitor(
            (rect.left, rect.top, rect.right, rect.bottom),
            (m.left, m.top, m.right, m.bottom),
        )

    def cached_fullscreen(self, now: float) -> bool:
        last = getattr(self, "_fullscreen_checked", None)
        if last is None or now - last >= 0.250 or now < last:
            self._fullscreen_cached = self.fullscreen()
            self._fullscreen_checked = now
        return self._fullscreen_cached

    def sample(self) -> Sample:
        point = self.wintypes.POINT()
        if not self.user32.GetCursorPos(self.ctypes.byref(point)):
            raise OSError("cursor position is unavailable")
        # Left, right, middle, X1 and X2 mouse buttons.
        held = any(self.user32.GetAsyncKeyState(vk) & 0x8000 for vk in (0x01, 0x02, 0x04, 0x05, 0x06))
        now = time.monotonic()
        return Sample(
            now=now,
            x=int(point.x),
            y=int(point.y),
            button_held=bool(held),
            fullscreen=self.cached_fullscreen(now),
        )

    def send_action(self, action: str) -> None:
        keys = SHORTCUTS[action]
        events = [(key, 0) for key in keys] + [(key, 0x0002) for key in reversed(keys)]
        array = (self.INPUT * len(events))()
        for index, (key, flags) in enumerate(events):
            array[index].type = 1  # INPUT_KEYBOARD
            array[index].union.ki.wVk = key
            if key == VK_LWIN:
                flags |= 0x0001  # KEYEVENTF_EXTENDEDKEY
            array[index].union.ki.dwFlags = flags
        size = self.ctypes.sizeof(self.INPUT)
        sent = self.user32.SendInput(len(events), array, size)
        if sent != len(events):
            # Release keys if Windows accepted only part of the sequence.
            release = (self.INPUT * len(keys))()
            for index, key in enumerate(reversed(keys)):
                release[index].type = 1
                release[index].union.ki.wVk = key
                release[index].union.ki.dwFlags = 0x0002 | (0x0001 if key == VK_LWIN else 0)
            self.user32.SendInput(len(keys), release, size)
            logging.warning("SendInput sent %s of %s events", sent, len(events))


def main() -> int:
    if sys.platform != "win32":
        print("Hot corners can only run on Windows.", file=sys.stderr)
        return 1

    log_dir = user_hotcorners_dir()
    try:
        if log_dir.exists() and _is_link(log_dir):
            raise OSError("refusing linked hot corners log directory")
        log_dir.mkdir(parents=True, exist_ok=True)
        from logging.handlers import RotatingFileHandler

        handler = RotatingFileHandler(str(log_dir / "hotcorners.log"), maxBytes=256 * 1024, backupCount=1, encoding="utf-8")
        logging.basicConfig(level=logging.INFO, handlers=[handler], format="%(asctime)s %(levelname)s %(message)s")
    except OSError:
        logging.basicConfig(level=logging.INFO)

    try:
        migrate_hotcorners_config()
    except OSError as exc:
        logging.warning("Hot corners config migration failed: %s", exc)

    desktop = WindowsDesktop()
    if desktop.session_id() == 0:
        logging.error("Refusing to run hot corners in Session 0")
        return 1
    if not desktop.acquire_single_instance():
        return 0

    last_signature = config_signature()
    monitor = desktop.primary_monitor()
    state = load_corner_state(CONFIG_PATH, monitor)
    last_check = time.monotonic()

    logging.info("Hot corners started")
    try:
        while True:
            started = time.monotonic()
            try:
                if started - last_check >= 1.0:
                    last_check = started
                    new_monitor = desktop.primary_monitor()
                    signature = config_signature()
                    if signature != last_signature:
                        replacement = load_corner_state(CONFIG_PATH, new_monitor)
                        # Publish the validated configuration and detector together.
                        state = replacement
                        monitor = new_monitor
                        last_signature = signature
                    elif new_monitor != monitor:
                        new_config = dict(state.config)
                        new_detector = HotCornerDetector.from_config(new_config, new_monitor)
                        state = CornerState(config=new_config, detector=new_detector)
                        monitor = new_monitor

                if state.config["enabled"]:
                    event = state.detector.update(desktop.sample())
                    if event is not None:
                        desktop.send_action(event.action)
                else:
                    state.detector.reset()
            except OSError:
                # The secure desktop (lock screen or UAC) is temporarily unavailable.
                state.detector.reset()
            time.sleep(max(0.0, state.poll_seconds - (time.monotonic() - started)))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
