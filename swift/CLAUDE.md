# Dictator

macOS menubar push-to-talk dictation app. Hold a hotkey, speak, release. WhisperKit runs Whisper large-v3-turbo locally; recognized text is appended to the focused field through synthetic Unicode keystrokes. Swift + AppKit, SwiftPM executable, macOS 14+. No Dock icon (`LSUIElement`).

## Entry points

- `AppDelegate.swift`: `@main`, starts NSApplication as `.accessory`, wires the menu, hotkey, capture, model, scheduler and output.
- `MenuBar.swift`: status, Hotkey submenu, Launch at Login, built-in mic preference and Quit. Permission or hotkey-installation problems remain visible independently of model/dictation status.
- Dictation: `Hotkey` press/release -> `AppDelegate` -> `Recorder` -> `TranscriptionScheduler` -> `Transcriber` -> transcript admission/alignment -> `TypingPacer` -> `Inserter`.
- Changing the hotkey finishes an active recording first. An audio-route interruption also finishes the captured portion and leaves a visible instruction to press again.

## Components (`Sources/Dictator`)

- `Hotkey.swift`: CGEventTap on `.flagsChanged`, using device-specific modifier bits. Default is Right Option; available options live in `Config.swift`. Accessibility grants access to this tap; Input Monitoring is not a startup requirement. The permission poll refreshes the tap so a blocked installation can recover after access is granted.
- `Recorder.swift`: fresh AVAudioEngine per recording, conversion to mono float32 16 kHz. `start()` reports errors; the app enters Listening only after it succeeds. `stop()` tears down capture before taking the final snapshot. Route changes halt capture and notify the app rather than leaving it apparently listening.
- `TranscriptionScheduler.swift`: one live decode at a time. Releases reserve FIFO priority synchronously when enqueued. Cancellation requests do not release the live slot until its task actually returns. New presses keep capturing while older released audio finishes; they do not cancel older final results.
- `Transcriber.swift`: downloads/caches the model under Application Support, loads models and tokenizer, then publishes readiness. Do not use `prewarmModels()` for readiness: it can hang on this Core ML setup and unloads models afterward. Returns text and a possible language detection; the active session owns the language pin.
- `TranscriptTailFilter.swift`: shared stock-outro/filler admission before text reaches the append-only output. Partial stock-phrase prefixes are withheld; completed terminal stock phrases are removed. Explicit quotations are preserved by both sanitization and whole-utterance classification.
- `FinalTailContexts.swift`: release-session ownership of previously emitted prefixes, separate from a newer recording's prefix.
- `TypingPacer.swift`: FIFO output queue with adaptive per-word targets of 6-20 ms (`180 ms / queue count`). Short queues use vowel-boundary pieces with 5 ms spacing; large backlogs use whole words.
- `Inserter.swift`: `CGEvent.keyboardSetUnicodeString`, no clipboard or Cmd+V. Chunks at 20 UTF-16 units without splitting surrogate pairs.
- `Permissions.swift`: requests Accessibility and Microphone; the latter includes an AVCaptureSession probe for the TCC entry.
- `Config.swift`: UserDefaults for hotkey and built-in mic preference. `StatusBridge.swift` forwards model-loading logs. `LaunchAtLogin.swift` uses `SMAppService.mainApp` and requires a signed app bundle.

## Recognition and output invariants

Successful live ticks can immediately chain the next snapshot. A 0.05 s timer handles insufficient audio and retries after errors. The first decode requires 0.7 s of audio; later decodes require 0.4 s. The first nonempty completed tick of a fresh segment burns a bootstrap slot before text is admitted, reducing early hallucinations.

Draft decoding disables temperature fallback. Its token callbacks are admitted only for WhisperKit window 0: subsequent windows have independent text and token counts, not a cumulative transcript. Session/decode generations reject stale callbacks; token counts reject out-of-order callbacks within the admitted window. Release decoding keeps temperature fallbacks and emits only the accepted completed result. Partials from rejected attempts must never reach append-only output.

`emitDelta` handles admitted live partials and completed live ticks. It normalizes case, `ё`, punctuation and whitespace to align against `streamingPrefix`, then emits word-boundary chunks. A stable last word can be released after repeated completed ticks. Small full-buffer revisions first use a position-bounded prefix edit alignment with an unchanged final word; this also handles two-word prefixes and avoids jumping to a later repeated anchor. Larger revisions retain the existing anchor fallbacks. Already-inserted text is not backspaced or replaced.

`AudioAdmission` shares the 0.001 peak threshold between live and release capture admission. The former live-only 0.005 threshold blocked valid quiet speech until release. Separate transcript hallucination filters still apply.

`AudioDecodeWindows` partitions buffers longer than 12 seconds into contiguous clips. Boundaries use minimum 40 ms energy between 8 and 12 seconds, retaining at least three seconds in the last clip. Both live and final use these clips through WhisperKit's `clipTimestamps`; nothing is deliberately discarded or overlapped. Encoder padding remains 30 seconds, but each context now represents less speech. In the pinned WhisperKit, `Constants.maxTokenContext` is itself 224: raising `sampleLength` alone does not increase capacity. Segment timestamps alone were also insufficient on the dense-speech regression and are not enabled.

At a pause, a full-buffer decode that matches emitted text can commit a segment after at least four seconds of audio. Stripped candidates cannot authorize this audio drop. Beyond 28 seconds, live decoding normally uses a trailing window with completed-result anchor matching; repeated failures request a full-buffer resync. The release pass decodes the remaining captured buffer and appends only a tail that can be aligned to that release's own emitted prefix.

New recording attempts and releases advance the session generation. An older completion must not overwrite a newer recording or failure status. Capture-interruption status survives the final decode. Silence gates and trailing-silence trimming reduce hallucinations; quiet short speech can still be classified as noise.

`forceBuiltInMic` defaults on and is configurable in the menu. Capture attempts to select the built-in input through `AUAudioUnit.setDeviceID`; unavailable/invalid device selection can fall back to the default input. This is best-effort capture routing, not a guarantee that every host has a built-in microphone.

## Known limits

- Text-only alignment can omit a valid final tail when revisions cannot be aligned. Appending the entire unmatched transcript would duplicate existing text; there is no lossless recovery guarantee.
- Shorter decode clips reduce token exhaustion but do not prove lossless ASR. Extremely fast speech can still exceed context capacity, and a low-energy boundary can fall within a word when no real pause exists. The local synthetic RU fixture is not a substitute for natural RU/EN/CS corpus evaluation.
- Output is sent to whichever field is focused when each CGEvent arrives. Queue entries currently do not own an Accessibility destination, so switching fields while output is pending can redirect text.
- The stock-outro policy deliberately removes unquoted terminal catalog phrases even if spoken literally. Use explicit quotations when dictating such a phrase intentionally.
- Successful build/tests are not proof of microphone, permission, target-field or recognition behavior on a particular machine. Audio and unaligned final transcripts have no durable recovery queue.

## Build, run and test

From this directory:

- `swift build` / `swift run` for development. Launch at Login requires a bundled app.
- `swift test` for XCTest regression coverage, including scheduler ordering/cancellation, capture lifecycle, hotkey recovery, source-aware partial routing and transcript filtering. From the repository root use `swift test --package-path swift`.
- `./build.sh` builds the universal arm64+x86_64 release bundle and DMG, signs it with the configured Apple Development certificate, and installs under `/Applications`. Review its current deployment steps before running it.

Optional local-model regression (no microphone, network download, or synthetic keystrokes): synthesize `Tests/Fixtures/dense-ru.txt` with macOS `say -v Milena -r 340 -f Tests/Fixtures/dense-ru.txt -o /tmp/dictator-dense-speech.aiff`, then set `DICTATOR_TEST_AUDIO` to that path and `DICTATOR_TEST_MODEL` to the installed model directory when running `swift test`. The test checks checkpoints in a dense 26-second clip, in draft/final decoding, and in an 80-second concatenation. Without these environment variables, the model test explicitly skips. Unit tests drive the actual AppDelegate emission and TypingPacer with a non-keyboard output sink.

## Conventions

The optional `testEarlyDraftPartialsWithAutomaticLanguage` also feeds real decoder token callbacks from growing snapshots starting at 0.7 seconds, with automatic language detection. Its sink is in-memory: it does not verify Recorder/Hotkey routing or delivery into another application, and is not evidence that the intermittent two-word stall in Codex is fixed.

- Use the real Apple Development signing identity, not ad-hoc signing. TCC permissions depend on the app's designated requirement.
- iCloud Drive xattrs can invalidate signatures. The release script strips xattrs and signs the installed bundle outside the iCloud source tree.
- `_checkpoints/` contains historical backups, not production source. `.build`, `dist` and `DerivedData` are build artifacts.
- App state and output scheduling are MainActor-owned; model work is asynchronous. Every callback must retain its originating session/window identity across that boundary.
- `DICTATOR_DEBUG_LOG=1` enables diagnostic logging that can contain dictated text. It is opt-in; do not enable it casually or commit its contents.
