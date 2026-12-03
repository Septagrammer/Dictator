"""Probe each input device for ~1.5s and print peak amplitude.
Default device gets a marker. Run while talking near the mic you want to use."""
import sys
import time

import numpy as np
import sounddevice as sd

print(f"default input device: {sd.default.device}")
print()

for idx, dev in enumerate(sd.query_devices()):
    if dev["max_input_channels"] < 1:
        continue
    name = dev["name"]
    hostapi = sd.query_hostapis(dev["hostapi"])["name"]
    marker = " <-- DEFAULT" if idx == sd.default.device[0] else ""
    try:
        # WASAPI sample rates are picky — use device's preferred rate then resample mentally
        sr = int(dev["default_samplerate"])
        recording = sd.rec(int(1.0 * sr), samplerate=sr, channels=1, dtype="float32", device=idx, blocking=True)
        peak = float(np.abs(recording).max())
        bar = "#" * int(peak * 40)
        print(f"  [{idx:2}] {hostapi:20} | peak={peak:.3f} {bar:40} | {name}{marker}")
    except Exception as e:
        print(f"  [{idx:2}] {hostapi:20} | ERROR: {e} | {name}{marker}")
