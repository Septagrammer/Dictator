# Dictator (Windows)

Локальный Whisper-based dictation для Windows. Hold-to-talk → транскрипция → paste в активное окно. Зеркало Mac-версии (`Dictator/swift`), на Python + faster-whisper + CUDA.

## Стек

- Python 3.11
- `faster-whisper` (CTranslate2-backed Whisper, FP16 на NVIDIA)
- Модель: `mobiuslabsgmbh/faster-whisper-large-v3-turbo` (~800 MB, качается с HF при первом старте)
- `sounddevice` — захват микрофона (16 kHz mono)
- `GetAsyncKeyState` через ctypes — hold-to-talk без global hooks (надёжнее для модификаторов)
- `SendInput` через ctypes — синтез Ctrl+V
- `pystray` + Pillow — иконка в трее с цветной индикацией статуса

## Требования

- Windows 10/11
- NVIDIA GPU (Turing+ для FP16; на RTX 2080 Ti летает)
- Свежий драйвер NVIDIA с поддержкой CUDA 12+
- Python 3.11 (`winget install Python.Python.3.11`)
- ~2 GB места (модель + libs + venv)

## Установка

```bat
install.bat
```

Что делает:
1. Создаёт `.venv` (Python 3.11)
2. `pip install -r requirements.txt` — faster-whisper + sounddevice + nvidia-cublas-cu12 + nvidia-cudnn-cu12 + tray utils

## Запуск

```bat
run.bat
```

При первом запуске:
1. Модель тянется с HuggingFace в `~/.cache/huggingface/hub/` (~800 MB).
2. Появляется иконка-микрофон в трее. Жёлтая = грузится, серая = готова.

## Использование

- **Удерживай Right Alt** → запись (иконка красная).
- **Отпусти** → транскрипция (иконка синяя) → текст вставляется в активное окно через Ctrl+V.

Сменить хоткей: правый клик по иконке → **Hotkey ▸** → Right Alt / Right Ctrl / Right Win / Scroll Lock.

## Конфиг

`%APPDATA%\Dictator\config.json` — хоткей, выбранный микрофон, модель, compute_type. Создаётся автоматически.

## Autostart

```bat
copy dictator_silent.vbs "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\Dictator.vbs"
```

При следующем логине Dictator поднимется в трей без видимого окна. Отключить — удалить файл из той же папки (`Win+R` → `shell:startup`).

## Что НЕ делаем

- **PyTorch + openai-whisper** — слишком жирно (PyTorch ~3 GB, медленнее CT2 в 4× на той же модели).
- **whisper.cpp** — CPU-ориентирован; на 2080 Ti CT2/FP16 быстрее.
- **Системный SAPI / Win 11 SpeechRecognizer** — плохо с русским/чешским/украинским.
- **Global keyboard hook (WH_KEYBOARD_LL)** — release-события модификаторов из других приложений нестабильны, поллинг `GetAsyncKeyState` оказался проще и надёжнее.
