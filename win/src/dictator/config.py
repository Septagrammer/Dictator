import json
from dataclasses import dataclass, asdict
from pathlib import Path

CONFIG_DIR = Path.home() / "AppData" / "Roaming" / "Dictator"
CONFIG_PATH = CONFIG_DIR / "config.json"

HOTKEYS = {
    "right_alt": "Right Alt",
    "right_ctrl": "Right Ctrl",
    "right_win": "Right Win",
    "scroll_lock": "Scroll Lock",
}


@dataclass
class Config:
    hotkey: str = "right_alt"
    input_device: int | None = None  # None = sounddevice default
    model: str = "mobiuslabsgmbh/faster-whisper-large-v3-turbo"
    compute_type: str = "float16"
    device: str = "cuda"
    initial_prompt: str = (
        "Привет. Hello. Ahoj. Привіт. Какой сейчас час? "
        "What time is it? Kolik je hodin? Котра година?"
    )

    @classmethod
    def load(cls) -> "Config":
        if not CONFIG_PATH.exists():
            return cls()
        try:
            data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
            return cls(**{k: v for k, v in data.items() if k in cls.__annotations__})
        except (json.JSONDecodeError, TypeError):
            return cls()

    def save(self) -> None:
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        CONFIG_PATH.write_text(json.dumps(asdict(self), indent=2), encoding="utf-8")
