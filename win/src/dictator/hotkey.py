import logging
import threading
import time
from typing import Callable

import ctypes
from ctypes import wintypes

log = logging.getLogger(__name__)

_user32 = ctypes.WinDLL("user32", use_last_error=True)
_GetAsyncKeyState = _user32.GetAsyncKeyState
_GetAsyncKeyState.argtypes = [wintypes.INT]
_GetAsyncKeyState.restype = wintypes.SHORT

VK_CODES = {
    "right_alt": 0xA5,    # VK_RMENU
    "right_ctrl": 0xA3,   # VK_RCONTROL
    "right_win": 0x5C,    # VK_RWIN
    "scroll_lock": 0x91,  # VK_SCROLL
}

POLL_INTERVAL = 0.015  # 15 ms — responsive without busy-looping


class Hotkey:
    """Hold-to-talk watcher. Polls GetAsyncKeyState for the chosen modifier
    and fires on_press / on_release on edge transitions. Polling beats global
    hooks here because release events from outside the focused window are
    sometimes swallowed by Windows."""

    def __init__(
        self,
        key: str,
        on_press: Callable[[], None],
        on_release: Callable[[], None],
    ) -> None:
        self._vk = VK_CODES[key]
        self._on_press = on_press
        self._on_release = on_release
        self._thread: threading.Thread | None = None
        self._stop = threading.Event()

    def set_key(self, key: str) -> None:
        self._vk = VK_CODES[key]

    def start(self) -> None:
        if self._thread and self._thread.is_alive():
            return
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=1.0)

    def _run(self) -> None:
        pressed = False
        while not self._stop.is_set():
            down = bool(_GetAsyncKeyState(self._vk) & 0x8000)
            if down and not pressed:
                pressed = True
                try:
                    self._on_press()
                except Exception:
                    log.exception("on_press failed")
            elif not down and pressed:
                pressed = False
                try:
                    self._on_release()
                except Exception:
                    log.exception("on_release failed")
            time.sleep(POLL_INTERVAL)
