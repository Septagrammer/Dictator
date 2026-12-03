import logging
import threading
from typing import Optional

import numpy as np
import sounddevice as sd

log = logging.getLogger(__name__)

SAMPLE_RATE = 16000
CHANNELS = 1
DTYPE = "float32"
BLOCKSIZE = 1600  # 100 ms chunks


class Recorder:
    def __init__(self) -> None:
        self._stream: Optional[sd.InputStream] = None
        self._buffer: list[np.ndarray] = []
        self._lock = threading.Lock()
        self._running = False
        self._device: Optional[int] = None

    def set_device(self, device: Optional[int]) -> None:
        self._device = device

    def start(self) -> None:
        if self._running:
            return
        with self._lock:
            self._buffer = []
        self._stream = sd.InputStream(
            samplerate=SAMPLE_RATE,
            channels=CHANNELS,
            dtype=DTYPE,
            blocksize=BLOCKSIZE,
            callback=self._on_block,
            device=self._device,
        )
        self._stream.start()
        self._running = True
        log.info("recording started (device=%s)", self._device)

    def _on_block(self, indata, frames, time_info, status) -> None:
        if status:
            log.warning("audio status: %s", status)
        with self._lock:
            self._buffer.append(indata.copy().reshape(-1))

    def stop(self) -> np.ndarray:
        if not self._running:
            return np.zeros(0, dtype=np.float32)
        self._stream.stop()
        self._stream.close()
        self._running = False
        with self._lock:
            audio = (
                np.concatenate(self._buffer)
                if self._buffer
                else np.zeros(0, dtype=np.float32)
            )
            self._buffer = []
        peak = float(np.abs(audio).max()) if audio.size else 0.0
        log.info("recording stopped: %.2fs, peak=%.3f", audio.size / SAMPLE_RATE, peak)
        return audio
