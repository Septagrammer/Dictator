# Dictator

Push-to-talk dictation for macOS and Windows. Hold a hotkey, speak, release;
the recognized text is typed into whatever field is focused. Whisper
large-v3-turbo runs **locally** on your own machine, so audio and transcripts
never leave the device.

## Mixed-language dictation

Dictator is built for real, messy speech rather than one clean language at a
time. Recognition is multilingual and handles **mixed-language input in a
single pass** — for example Russian narration with English insertions
(technical terms, product and library names, acronyms), or switching languages
mid-sentence, with no manual language toggle. The language is detected
automatically per dictation. It works well for Russian, Ukrainian, Czech and
English, including combinations of them.

## How it works

- **Hold-to-talk.** Press and hold the hotkey to record, release to transcribe.
- **Streaming output.** Live partial results are typed as you speak and refined
  as more audio arrives; already-inserted text is never silently replaced.
- **Types, not pastes (macOS).** Text is injected as synthetic Unicode
  keystrokes, so your clipboard is left untouched.
- **Menu bar / tray only.** No Dock icon or main window; status lives in the
  menu bar (macOS) or system tray (Windows).

## Platforms

- **macOS 14+** (`swift/`): Swift + AppKit menu-bar app, WhisperKit running
  Whisper large-v3-turbo, universal arm64 + x86_64. Default hotkey is Right
  Option (also Right Cmd or Fn/Globe). Captures the built-in microphone by
  default to avoid Bluetooth HFP audio degrading accuracy. See
  [`swift/CLAUDE.md`](swift/CLAUDE.md) for architecture and build/test details.
- **Windows 10/11** (`win/`): Python + `faster-whisper` (CTranslate2, FP16 on
  NVIDIA GPUs), system-tray app, hold Right Alt to dictate. See
  [`win/README.md`](win/README.md) for setup.

## Privacy

Speech recognition is fully local. There is no cloud API and no telemetry; the
model is downloaded once and then runs offline. Optional debug logging can
contain dictated text and is off by default.

## Build and run

Platform-specific instructions live in [`swift/CLAUDE.md`](swift/CLAUDE.md)
(macOS: `swift build` / `swift run`, `./build.sh` for a signed bundle) and
[`win/README.md`](win/README.md) (Windows: `install.bat`, then `run.bat`).
