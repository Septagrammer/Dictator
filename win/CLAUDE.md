# Dictator (Windows)

Local Whisper hold-to-talk dictation for Windows. Hold a hotkey, speak, release; audio is transcribed and pasted into the active window via Ctrl+V. Python 3.11, faster-whisper (CTranslate2) on CUDA/FP16. Mirror of the macOS `Dictator/swift`.

## Entry points

- `src/dictator/__main__.py` - `python -m dictator` entry; calls `app.main()`.
- `src/dictator/app.py` - `App` wires Config, Recorder, Transcriber, Tray, Hotkey; `main()` sets up file logging to `%APPDATA%\Dictator\dictator.log`. Model loads on a background thread; `tray.run()` blocks the main thread.
- `src/dictator/tray.py` - `Tray` builds the pystray system-tray icon and menu (status line, Hotkey submenu, Microphone submenu, Quit). Status drives icon color via `ICONS` (idle/loading/recording/transcribing/error).
- `src/dictator/__init__.py` - runs at import time: named-mutex single-instance guard, and wires CUDA DLL dirs (`nvidia/*/bin`) into PATH + `add_dll_directory` BEFORE any faster_whisper import. Import order matters.

## Architecture

- `hotkey.py` - `Hotkey` polls `GetAsyncKeyState` (ctypes, 15 ms) for the chosen modifier and fires on_press/on_release on edges. Deliberately not a global hook (release events get swallowed). VK codes in `VK_CODES`.
- `recorder.py` - `Recorder` captures 16 kHz mono float32 via sounddevice InputStream into a buffer; `stop()` returns concatenated audio.
- `transcriber.py` - `Transcriber.load()` lazy-imports/loads `WhisperModel`; `transcribe()` uses beam_size=1, vad_filter, `initial_prompt` (multilingual seed).
- `inserter.py` - `paste_text()` sets clipboard via win32clipboard, releases stuck modifiers, synthesizes Ctrl+V via `SendInput` scancodes, restores prior clipboard after 0.5s.
- `config.py` - `Config` dataclass persisted to `%APPDATA%\Dictator\config.json` (hotkey, input_device, model, compute_type, device, initial_prompt). `HOTKEYS` maps keys to labels.

## Build / run / test

- Install: `install.bat` (creates `.venv` with Python 3.11, pip installs `requirements.txt`, copies CUDA DLLs into `.venv\Scripts`).
- Run: `run.bat` (sets `PYTHONPATH=src`, launches `pythonw.exe -m dictator`). Silent/autostart: `dictator_silent.vbs`.
- Smoke test: `python smoke_test.py` (lists audio devices, loads model on CUDA, transcribes silence + sine). No unit-test suite.

## Conventions and gotchas

- Requires NVIDIA GPU + CUDA 12 drivers; defaults are `device=cuda`, `compute_type=float16`. CUDA DLLs come from pip wheels, wired up in `__init__.py`.
- Always `import dictator` before importing faster_whisper/ctranslate2 so DLL paths and the mutex are set first.
- `inserter.py` uses scancodes (not VK) and explicitly releases modifiers so a held Right Alt does not turn Ctrl+V into AltGr+V.
- `app._kill_other_dictator_instances()` exists to kill a phantom duplicate `pythonw.exe -m dictator` that the dependency chain spawns past the mutex.
- Model (~800 MB) downloads from HuggingFace to `~/.cache/huggingface/hub` on first run.
- This is the Python port; keep behavior in sync with `Dictator/swift` when changing features.
