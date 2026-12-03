# Dictator macOS logic audit, 2026-09-09

## Follow-up: stalled dictation, 2026-10-18

Baseline: `main` at `b110061`, clean initial tree. Same capture/live/release
entry points as the map below. The reported physical sessions were not
recorded; reproduction uses synthetic Russian speech and production emission.

- Confirmed: a two-word live prefix with a rewritten first word permanently
  failed both the two-word anchor and the three-word recovery minimum. Small
  full-buffer rewrites now use position-bounded edit alignment with an unchanged
  final word. Live and release share it; sliding windows do not use a resolver
  that assumes a shared origin. Repeated phrases must not cause a forward jump.
- Confirmed: live capture rejected peaks below 0.005 while release admitted
  them from 0.001. `AudioAdmission` now shares the lower capture threshold;
  transcript/noise filters remain independent.
- Confirmed on the installed Core ML model: a dense 26.428-second fixture lost
  its ending in both draft and release. The pinned WhisperKit itself caps its
  token context at 224, so increasing `sampleLength` did not help. Segment
  timestamps alone also failed this fixture. `AudioDecodeWindows` instead uses
  contiguous 8-12-second clips, selecting a low-energy boundary and reserving
  at least three seconds for the final clip. No sample is deliberately skipped
  or overlapped. Short clips keep the previous decode behavior.

Regression coverage includes the actual AppDelegate/TypingPacer emission,
distinct rewrite cases, repeated anchors, empty/unalignable text, quiet signal,
contiguous sample coverage, and optional local-model dense-speech checkpoints.
`Tests/Fixtures/dense-ru.txt` and the instructions in `CLAUDE.md` reproduce the
audio test without microphone access or keystrokes into another application.
Verification on 2026-10-18: all 40 tests passed with the local-model test enabled
(68 seconds). Dense draft/final and 80.784-second final retain three distributed
checkpoints per repeated passage. Growing snapshots from 2 to 80.784 seconds
also pass through Transcriber, AppDelegate and TypingPacer, retaining each of
the three ending markers exactly once after the sliding-window transition.
This exercises completed live results, not real-time microphone/token callback
cadence or delivery to a third-party text field.

Limits: these fixes do not establish lossless ASR. A quiet cut can be within a
word when no pause exists; extreme speech can still exhaust a short context.
Large unalignable rewrites and destination changes retain the limitations
below. Natural RU/EN/CS speech and Bluetooth rerouting still need user/device
validation. The historical 30-test audit below is not the current test count.

Scope: `Dictator`, branch `main`, baseline `79ef62f`. The working tree was
clean. This audit covers the installed macOS app, not the Windows client or
checkpoint source copies. The reported physical failure to record was not
reproduced before restarting the old process; its specific cause is unproven.

## Domain and entry points

| Entry | Owner and outcome |
| --- | --- |
| Manual launch / login launch | AppDelegate requests permissions, loads the local model, installs Hotkey |
| Modifier down / up | Hotkey balances one press/release; AppDelegate starts/stops Recorder |
| Hotkey menu selection | Same Hotkey instance releases the old hold before switching masks |
| Permission poll / disabled tap | Hotkey refresh retries installation and reconciles missed release |
| Microphone preference | Config persists next capture's preferred route; Recorder builds fresh hardware |
| Audio callback / route change | Recorder owns a generation-tagged buffer; interruption drains and finalizes it |
| Timer / completed live decode | TranscriptionScheduler admits one live job only when no finals are pending |
| Release / interruption final | Scheduler reserves a FIFO final job before asynchronous work starts |
| Whisper partial / completed result | Transcriber admits only safe source metadata; shared tail filter precedes output |
| Text queue / drain | TypingPacer serializes Unicode input, followed by completion status |
| Model error / permission error | Error remains visible; model errors are not relabeled as loading by a press |
| Quit | Terminates process; pending in-memory audio/text is not durable |

Persistence: hotkey and input preference are UserDefaults; model/tokenizer
files live under Application Support. Audio, decode jobs and output queue are
memory-only. Source of truth for permissions is macOS, not a saved app flag.
Model migration and bundle installation are separate file operations.

## Fixed and verified

- P1: unavailable hotkeys could never recover after a failed installation.
  Periodic refresh retries without duplicate taps; stop, key changes and lost
  releases are balanced. Old-source callbacks cannot start a new capture.
- P1: Recorder startup failures returned normally while AppDelegate published
  Listening. Startup throws, known missing microphone permission blocks entry,
  and errors do not start a recording timer. Hardware start/stop no longer
  hold the sample lock. Distinct session generations protect audio ownership.
- P1: route changes silently halted the microphone while UI remained Listening.
  Interruption now finalizes preserved audio and retains an actionable status.
- P1: final decodes raced for a Boolean slot every 20 ms. New previews or later
  releases could overtake an earlier final. Scheduler reserves FIFO ownership
  synchronously and waits for actual completion of cancelled live work.
- P1: rejected temperature-fallback attempts and later audio windows could
  send irreversible partial text. Production callback admission allows only
  draft window zero. Final passes deliver the accepted completed result.
  This intentionally delays the final tail until that result is available.
- P2: the second stock-outro check discarded explicit whole-phrase quotations
  that the shared sanitizer preserved. Both admission checks now agree.
- P2: loading completion could hide a missing hotkey, model logs could replace
  terminal status, and an older final could overwrite a newer startup error.
  The menu preserves independent permission/tap issues; loading updates are
  gated by model state; each press owns a new status generation before startup.

Verification: `swift test --package-path swift` passed 30 tests, including
actual Recorder/Hotkey routing with distinct hardware sources, real WhisperKit
progress metadata, live/final scheduler admission, and MenuBar status priority.
`INSTALL=0 bash swift/build.sh` built arm64 and x86_64 release binaries and DMG.
Hardware stubs prove lifecycle logic, not macOS microphone/TCC behavior.

## Open findings and release limits

- P1: synthetic text is still sent to whichever app/field is focused at delivery
  time. A stable destination and recoverable pending transcript are required
  before safely changing this behavior. Never infer delivery from queue drain.
- P1: a final transcript that cannot align with already typed words is omitted.
  Appending it wholesale duplicates text; timestamps and a real RU/EN/CS corpus
  are needed to choose safe audio cutoffs and measure omission/duplication.
- P1: `sampleLength: 224` can exhaust the decoder budget inside a 30-second
  window. Pinned WhisperKit TextDecoder bounds its loop by this value, while
  the no-timestamps SegmentSeeker advances past the entire window. The code
  path is confirmed, but a dense spoken-audio reproduction is still required;
  this audit does not claim full-tail completeness for long dictations.
- P1: decode errors and process exit have no durable audio/transcript recovery.
  An unrecoverable model call can also retain the single pipeline indefinitely.
  A timeout must not release the slot while Core ML still uses the same pipe.
- P2: the legacy `build.sh` installer removes the installed app before copying
  its replacement. This delivery used `INSTALL=0`, staged/signature-verified
  copy and a reversible switch, preserving the previous bundle separately.
- P2: the configured legacy mic auto-reset helper refers to an old bundle ID
  and exits with failure. Current grants were present; it was not reset or
  changed during this audit, and is not established as the report's cause.

Actual startup/menu/tap checks and short-hold smoke-test results are recorded
in the project's Obsidian note after installation. Long speech, changing audio
devices mid-hold and typing after focus changes remain real-device checks.
