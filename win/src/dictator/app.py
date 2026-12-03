import logging
import threading

from dictator.config import Config
from dictator.hotkey import Hotkey
from dictator.inserter import foreground_window_handle, paste_text
from dictator.recorder import Recorder
from dictator.transcriber import Transcriber
from dictator.tray import Tray

log = logging.getLogger(__name__)


class App:
    def __init__(self) -> None:
        self.config = Config.load()
        self.recorder = Recorder()
        self.recorder.set_device(self.config.input_device)
        self.transcriber = Transcriber(self.config)
        self.tray = Tray(
            current_hotkey=self.config.hotkey,
            current_device=self.config.input_device,
            on_hotkey=self._set_hotkey,
            on_device=self._set_device,
            on_quit=self._on_quit,
        )
        self.hotkey = Hotkey(
            self.config.hotkey,
            on_press=self._on_press,
            on_release=self._on_release,
        )
        # Explicit state avoids a second hotkey release creating another
        # worker while the first decode still owns the shared Whisper model.
        self._state_lock = threading.Lock()
        self._state = "idle"

    def _set_device(self, device) -> None:
        self.config.input_device = device
        self.config.save()
        self.recorder.set_device(device)
        log.info("input device set to %s", device)

    def _set_status(self, status: str, text: str) -> None:
        self.tray.set_status(status, text)

    def _set_hotkey(self, key: str) -> None:
        self.config.hotkey = key
        self.config.save()
        self.hotkey.set_key(key)
        log.info("hotkey set to %s", key)

    def _load_model(self) -> None:
        try:
            self.transcriber.load()
            self._set_status("idle", "Idle — hold hotkey to dictate")
            self.hotkey.start()
        except Exception as e:
            log.exception("model load failed")
            self._set_status("error", f"Model error: {e}")

    def _on_press(self) -> None:
        with self._state_lock:
            if self._state != "idle":
                return
            self._state = "recording"
        try:
            self.recorder.start()
            self._set_status("recording", "Recording…")
        except Exception as e:
            log.exception("start recording failed")
            self._set_status("error", f"Audio error: {e}")
            with self._state_lock:
                self._state = "idle"

    def _on_release(self) -> None:
        with self._state_lock:
            # A release is meaningful only for an actual active capture. In
            # particular, ignore it after a press during an in-flight decode.
            if self._state != "recording":
                return
            self._state = "transcribing"
        try:
            target_window = foreground_window_handle()
            audio = self.recorder.stop()
        except Exception as e:
            log.exception("stop recording failed")
            self._set_status("error", f"Audio error: {e}")
            with self._state_lock:
                self._state = "idle"
            return
        self._set_status("transcribing", "Transcribing…")
        threading.Thread(
            target=self._transcribe_and_paste,
            args=(audio, target_window),
            daemon=True,
        ).start()

    def _transcribe_and_paste(self, audio, target_window: int) -> None:
        try:
            import numpy as np
            peak = float(np.abs(audio).max()) if audio.size else 0.0
            if peak < 0.001:
                self._set_status(
                    "error",
                    "No audio (silent mic) — pick a device in Microphone menu",
                )
                return
            text = self.transcriber.transcribe(audio)
            if text:
                if paste_text(text, target_window=target_window):
                    self._set_status("idle", f"Pasted {len(text)} characters")
                else:
                    self._set_status("idle", "Not pasted: focused window changed")
            else:
                self._set_status("idle", "No speech detected")
        except Exception as e:
            log.exception("transcribe failed")
            self._set_status("error", f"Transcribe error: {e}")
        finally:
            with self._state_lock:
                self._state = "idle"

    def _on_quit(self) -> None:
        self.hotkey.stop()

    def run(self) -> None:
        threading.Thread(target=self._load_model, daemon=True).start()
        self.tray.run()


def _kill_other_dictator_instances() -> None:
    """Kill any other pythonw.exe -m dictator processes (not us).

    The dependency chain spawns a phantom subprocess via the base interpreter
    that the mutex in __init__.py can't catch (its sys.argv is rewritten to
    ['-m'], suggesting an internal multiprocessing-style bootstrap that skips
    our import path). This pass runs after our tray is up and clears the
    duplicate icon."""
    import os
    import subprocess
    my_pid = os.getpid()
    CREATE_NO_WINDOW = 0x08000000
    ps_cmd = (
        "Get-CimInstance Win32_Process | "
        "Where-Object { $_.Name -eq 'pythonw.exe' -and $_.CommandLine -match 'dictator' } | "
        "ForEach-Object { $_.ProcessId }"
    )
    try:
        out = subprocess.check_output(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps_cmd],
            text=True, stderr=subprocess.DEVNULL,
            creationflags=CREATE_NO_WINDOW, timeout=10,
        )
    except Exception as e:
        log.warning("could not enumerate pythonw processes: %s", e)
        return
    for line in out.splitlines():
        line = line.strip()
        if not line.isdigit():
            continue
        pid = int(line)
        if pid == my_pid:
            continue
        try:
            subprocess.run(
                ["taskkill", "/F", "/PID", str(pid)],
                capture_output=True, check=False,
                creationflags=CREATE_NO_WINDOW, timeout=5,
            )
            log.info("killed duplicate dictator instance pid=%s", pid)
        except Exception as e:
            log.warning("failed to kill pid=%s: %s", pid, e)


def main() -> None:
    from pathlib import Path
    log_dir = Path.home() / "AppData" / "Roaming" / "Dictator"
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = log_dir / "dictator.log"
    handlers: list[logging.Handler] = [logging.FileHandler(log_path, encoding="utf-8")]
    # Stream handler too — harmless under pythonw (no console), useful under run.bat.
    handlers.append(logging.StreamHandler())
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        handlers=handlers,
    )
    App().run()


if __name__ == "__main__":
    main()
