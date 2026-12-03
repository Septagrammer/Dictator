"""Smoke test:
1. Print sounddevice input devices.
2. Load faster-whisper model on CUDA.
3. Transcribe 1 second of silence (should produce empty result, no crash).
"""
import sys
import time

print("=== sounddevice ===", flush=True)
import sounddevice as sd
print(sd.query_devices())

print("\n=== faster-whisper ===", flush=True)
sys.path.insert(0, "src")
import dictator  # noqa: F401 — must import first to wire CUDA DLL paths
from dictator.transcriber import Transcriber
from dictator.config import Config

cfg = Config()
print(f"model={cfg.model} device={cfg.device} compute={cfg.compute_type}")

t0 = time.time()
tr = Transcriber(cfg)
tr.load()
print(f"load: {time.time() - t0:.1f}s")

import numpy as np
silence = np.zeros(16000, dtype=np.float32)
t0 = time.time()
text = tr.transcribe(silence)
print(f"transcribe silence: {time.time() - t0:.2f}s, text={text!r}")

# 1 second of low-amplitude sine wave — won't transcribe to anything meaningful but exercises GPU
t = np.linspace(0, 1, 16000, dtype=np.float32)
sine = (0.01 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
t0 = time.time()
text = tr.transcribe(sine)
print(f"transcribe sine: {time.time() - t0:.2f}s, text={text!r}")

print("\nOK")
