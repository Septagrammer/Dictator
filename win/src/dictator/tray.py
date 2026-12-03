import logging
from typing import Callable, Optional

import pystray
import sounddevice as sd
from PIL import Image, ImageDraw

from dictator.config import HOTKEYS

log = logging.getLogger(__name__)


def _make_icon(color: tuple[int, int, int]) -> Image.Image:
    size = 64
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    # microphone glyph
    d.rounded_rectangle((22, 10, 42, 38), radius=10, fill=color)
    d.rectangle((30, 38, 34, 50), fill=color)
    d.rectangle((20, 50, 44, 54), fill=color)
    return img


ICONS = {
    "idle": _make_icon((180, 180, 180)),
    "loading": _make_icon((255, 200, 60)),
    "recording": _make_icon((255, 80, 80)),
    "transcribing": _make_icon((80, 160, 255)),
    "error": _make_icon((255, 60, 60)),
}


def _list_input_devices() -> list[tuple[int, str]]:
    """Return [(idx, label)] for unique input devices, preferring WASAPI > DirectSound > MME."""
    devices = sd.query_devices()
    hostapis = sd.query_hostapis()
    preferred_order = ["Windows WASAPI", "Windows DirectSound", "MME"]

    def rank(api_name: str) -> int:
        return preferred_order.index(api_name) if api_name in preferred_order else 99

    seen: dict[str, int] = {}
    for idx, dev in enumerate(devices):
        if dev["max_input_channels"] < 1:
            continue
        api = hostapis[dev["hostapi"]]["name"]
        name = dev["name"].strip()
        if name in seen:
            existing_api = hostapis[devices[seen[name]]["hostapi"]]["name"]
            if rank(api) < rank(existing_api):
                seen[name] = idx
        else:
            seen[name] = idx
    return [(idx, name) for name, idx in seen.items()]


class Tray:
    def __init__(
        self,
        current_hotkey: str,
        current_device: Optional[int],
        on_hotkey: Callable[[str], None],
        on_device: Callable[[Optional[int]], None],
        on_quit: Callable[[], None],
    ) -> None:
        self._on_hotkey = on_hotkey
        self._on_device = on_device
        self._on_quit = on_quit
        self._current_hotkey = current_hotkey
        self._current_device = current_device
        self._status_text = "Loading…"
        self._icon: Optional[pystray.Icon] = None

    def _build_menu(self) -> pystray.Menu:
        def make_select_hotkey(key: str):
            def cb(icon, item):
                self._select_hotkey(key)
            return cb

        def make_hotkey_checked(key: str):
            def cb(item):
                return self._current_hotkey == key
            return cb

        def hotkey_item(key: str, label: str):
            return pystray.MenuItem(
                label, make_select_hotkey(key), checked=make_hotkey_checked(key), radio=True
            )

        hotkey_menu = pystray.Menu(
            *(hotkey_item(k, v) for k, v in HOTKEYS.items())
        )

        def make_select_device(idx: Optional[int]):
            def cb(icon, item):
                self._select_device(idx)
            return cb

        def make_device_checked(idx: Optional[int]):
            def cb(item):
                return self._current_device == idx
            return cb

        device_items = [
            pystray.MenuItem(
                "Default",
                make_select_device(None),
                checked=make_device_checked(None),
                radio=True,
            )
        ]
        for idx, name in _list_input_devices():
            label = name[:40]
            device_items.append(
                pystray.MenuItem(
                    label,
                    make_select_device(idx),
                    checked=make_device_checked(idx),
                    radio=True,
                )
            )
        device_menu = pystray.Menu(*device_items)

        def status_label(item):
            return self._status_text

        def quit_cb(icon, item):
            self._quit()

        return pystray.Menu(
            pystray.MenuItem(status_label, None, enabled=False),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("Hotkey", hotkey_menu),
            pystray.MenuItem("Microphone", device_menu),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("Quit", quit_cb),
        )

    def _select_hotkey(self, key: str) -> None:
        self._current_hotkey = key
        self._on_hotkey(key)
        if self._icon:
            self._icon.update_menu()

    def _select_device(self, idx: Optional[int]) -> None:
        self._current_device = idx
        self._on_device(idx)
        if self._icon:
            self._icon.update_menu()

    def _quit(self) -> None:
        self._on_quit()
        if self._icon:
            self._icon.stop()

    def set_status(self, status: str, text: str) -> None:
        self._status_text = text
        if self._icon:
            self._icon.icon = ICONS.get(status, ICONS["idle"])
            self._icon.title = f"Dictator — {text}"
            self._icon.update_menu()

    def run(self) -> None:
        self._icon = pystray.Icon(
            "dictator",
            ICONS["loading"],
            "Dictator — Loading…",
            self._build_menu(),
        )
        self._icon.run()
