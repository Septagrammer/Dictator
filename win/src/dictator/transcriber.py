import logging

import numpy as np

from dictator.config import Config

log = logging.getLogger(__name__)


class Transcriber:
    def __init__(self, config: Config) -> None:
        self.config = config
        self._model = None

    def load(self) -> None:
        from faster_whisper import WhisperModel

        log.info(
            "loading model=%s device=%s compute=%s",
            self.config.model,
            self.config.device,
            self.config.compute_type,
        )
        self._model = WhisperModel(
            self.config.model,
            device=self.config.device,
            compute_type=self.config.compute_type,
        )
        log.info("model loaded")

    def transcribe(self, audio: np.ndarray) -> str:
        if self._model is None:
            raise RuntimeError("model not loaded")
        if audio.size == 0:
            return ""
        segments, _info = self._model.transcribe(
            audio,
            beam_size=1,
            vad_filter=True,
            condition_on_previous_text=False,
            initial_prompt=self.config.initial_prompt,
        )
        text = " ".join(seg.text.strip() for seg in segments).strip()
        return text
