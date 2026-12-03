import ctypes
import logging
import threading
import time
from ctypes import wintypes

import win32clipboard
import win32con

log = logging.getLogger(__name__)

_user32 = ctypes.WinDLL("user32", use_last_error=True)
_user32.GetForegroundWindow.restype = wintypes.HWND

INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_SCANCODE = 0x0008
KEYEVENTF_EXTENDEDKEY = 0x0001

# Scancodes (PS/2 set 1) — more reliable than VK for UWP / Electron / games
SC_LCTRL = 0x1D
SC_V = 0x2F
SC_LMENU = 0x38  # Left Alt
SC_RMENU = 0x38  # Right Alt (with EXTENDEDKEY)
SC_LWIN = 0x5B
SC_RWIN = 0x5C


ULONG_PTR = ctypes.c_size_t  # 4 bytes on x86, 8 bytes on x64


class _MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class _KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class _HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    ]


class _INPUT_I(ctypes.Union):
    # Union must include the largest member (MOUSEINPUT) so sizeof(INPUT) == 40
    # on x64 — Windows rejects SendInput with err 87 otherwise.
    _fields_ = [
        ("mi", _MOUSEINPUT),
        ("ki", _KEYBDINPUT),
        ("hi", _HARDWAREINPUT),
    ]


class _INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("i", _INPUT_I)]


def _send_scancode(scan: int, up: bool, extended: bool = False) -> int:
    flags = KEYEVENTF_SCANCODE
    if up:
        flags |= KEYEVENTF_KEYUP
    if extended:
        flags |= KEYEVENTF_EXTENDEDKEY
    inp = _INPUT(
        type=INPUT_KEYBOARD,
        i=_INPUT_I(ki=_KEYBDINPUT(0, scan, flags, 0, 0)),
    )
    sent = _user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(inp))
    if sent != 1:
        log.warning("SendInput failed: sent=%s err=%s", sent, ctypes.get_last_error())
    return sent


def foreground_window_handle() -> int:
    """Current foreground HWND, captured at hotkey release for safe paste."""
    return int(_user32.GetForegroundWindow() or 0)


def _foreground_window_title() -> str:
    hwnd = foreground_window_handle()
    if not hwnd:
        return "<none>"
    length = _user32.GetWindowTextLengthW(hwnd)
    buf = ctypes.create_unicode_buffer(length + 1)
    _user32.GetWindowTextW(hwnd, buf, length + 1)
    pid = wintypes.DWORD()
    _user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return f"{buf.value!r} pid={pid.value}"


def _release_modifiers() -> None:
    """Synthesize key-up for every modifier the hotkey may have left held.
    Without this, Right Alt still being down at paste time turns Ctrl+V into
    Ctrl+Alt+V (= AltGr+V in some keyboard layouts), which most apps ignore."""
    _send_scancode(SC_LCTRL, up=True)
    _send_scancode(SC_LMENU, up=True)
    _send_scancode(SC_RMENU, up=True, extended=True)
    _send_scancode(SC_LWIN, up=True, extended=True)
    _send_scancode(SC_RWIN, up=True, extended=True)


def _set_clipboard_text(text: str) -> bool:
    """Use the Win32 API directly. pyperclip occasionally writes the text in
    a format that Win+V history surfaces but Notepad's Ctrl+V doesn't honor."""
    for attempt in range(5):
        try:
            win32clipboard.OpenClipboard()
            try:
                win32clipboard.EmptyClipboard()
                win32clipboard.SetClipboardData(win32con.CF_UNICODETEXT, text)
            finally:
                win32clipboard.CloseClipboard()
            return True
        except Exception:
            time.sleep(0.05)
    log.warning("failed to set clipboard after retries")
    return False


def _get_clipboard_text() -> str | None:
    try:
        win32clipboard.OpenClipboard()
        try:
            if win32clipboard.IsClipboardFormatAvailable(win32con.CF_UNICODETEXT):
                return win32clipboard.GetClipboardData(win32con.CF_UNICODETEXT)
        finally:
            win32clipboard.CloseClipboard()
    except Exception:
        return None
    return None


def _restore_clipboard_later(previous: str | None, inserted: str) -> None:
    if previous is None:
        return

    def _restore() -> None:
        time.sleep(0.5)
        # The user may have copied something during the delay. Restore only
        # when Dictator's text is still present, never overwrite a newer item.
        if _get_clipboard_text() == inserted:
            _set_clipboard_text(previous)

    threading.Thread(target=_restore, daemon=True).start()


def paste_text(text: str, target_window: int | None = None) -> bool:
    """Paste only if focus still belongs to the target from hotkey release."""
    if not text:
        return False
    if target_window and foreground_window_handle() != target_window:
        log.warning("paste cancelled because focused window changed before clipboard write")
        return False
    prev = _get_clipboard_text()
    if not _set_clipboard_text(text):
        # Do not send Ctrl+V with whatever happened to be on the clipboard.
        # That could paste unrelated or sensitive user data into the target.
        log.error("paste cancelled because Dictator text could not reach clipboard")
        return False
    time.sleep(0.03)

    log.info("paste target window: %s", _foreground_window_title())

    _release_modifiers()
    time.sleep(0.02)

    # Focus can change during the short clipboard/modifier preparation. Do a
    # second check immediately before generating Ctrl+V.
    if target_window and foreground_window_handle() != target_window:
        log.warning("paste cancelled because focused window changed before Ctrl+V")
        _restore_clipboard_later(prev, text)
        return False

    _send_scancode(SC_LCTRL, up=False)
    time.sleep(0.005)
    _send_scancode(SC_V, up=False)
    time.sleep(0.03)
    _send_scancode(SC_V, up=True)
    time.sleep(0.005)
    _send_scancode(SC_LCTRL, up=True)
    log.info("pasted %d chars", len(text))
    _restore_clipboard_later(prev, text)
    return True
