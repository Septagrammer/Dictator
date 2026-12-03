import AVFoundation
import Cocoa

/// Opt-in diagnostic log for streaming alignment. It can contain dictated
/// text, so it is disabled unless the app is launched with
/// `DICTATOR_DEBUG_LOG=1` in its environment.
func dictDbg(_ msg: String) {
    guard ProcessInfo.processInfo.environment["DICTATOR_DEBUG_LOG"] == "1" else { return }
    let path = (NSHomeDirectory() as NSString).appendingPathComponent(".dictator-debug.log")
    if let data = (msg + "\n").data(using: .utf8) {
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var menuBar: MenuBar!
    var hotkey: Hotkey!
    var recorder: Recorder!
    var transcriber: Transcriber!
    private enum ModelAvailability {
        case loading, ready, failed(String)
    }
    private var modelAvailability = ModelAvailability.loading

    // Word-by-word output with adaptive pacing — steady visible flow that
    // accelerates under backlog so it never lags behind streaming deltas.
    private let pacer: TypingPacer

    override convenience init() {
        self.init(pacer: TypingPacer())
    }

    init(pacer: TypingPacer) {
        self.pacer = pacer
        super.init()
    }

    // Streaming transcription state — periodic snapshot of the growing
    // Recorder buffer + diff against what we've already emitted, so text
    // appears in chunks during recording instead of all at once on release.
    private var streamingTimer: Timer?
    private var streamingPrefix: String = ""
    // The current prefix is reused for each new hold, but an older release
    // pass may still be emitting after a new hold starts. Keep those emitted
    // prefixes by release session so final alignment cannot duplicate a
    // partial tail that appeared between release and the next press.
    private var finalTailContexts = FinalTailContexts()
    private let transcriptionScheduler = TranscriptionScheduler()
    // Session generation. In-flight tick and final-transcribe continuations
    // capture the current value and bail if it moved on — otherwise a quick
    // release→re-press lets a stale session-1 continuation type its (already
    // typed) text into session 2. Bumped on every start AND stop.
    private var session = 0
    // When the user pressed the hotkey. The short-tap guard uses wall-clock
    // hold time, not captured-audio length: a failed Recorder.start() (AirPods
    // mid-switch etc.) yields zero audio even for a long hold, and that case
    // must surface as "No mic input", not pass as an accidental tap.
    private var recordingStartedAt: Date?
    // Highest token count seen from the current decode's per-token partial
    // callbacks. They arrive as unordered detached tasks; this enforces
    // monotonicity (a stale shorter partial must not regress the emit).
    private var lastPartialTokens = 0
    // Decode generation. Bumped at every decode start AND at segment commit.
    // Partials carry the generation they belong to; a late partial that
    // lands on the MainActor after a commit reset the prefix would otherwise
    // pass the session check and re-type its ENTIRE segment (the observed
    // long-span duplication). The session check alone can't catch this —
    // commits don't bump the session.
    private var decodeId = 0
    // Language choice belongs to the active UI session, not Transcriber.
    // A cancelled decode may still finish in WhisperKit; applying its result
    // only after the session guard prevents stale speech pinning a new hold.
    private var sessionLanguage: String?
    // Normalized form of the un-emitted tail word from the previous completed
    // tick, and how many consecutive completed ticks it stayed identical.
    // Release rules: identical on the 2nd tick + silent audio tail (pause),
    // or identical on the 3rd tick even mid-speech (a word that survived
    // ~1 s of additional audio unchanged is complete — otherwise it would
    // have grown). Without the latter, the last word of a clause dangled
    // until the next clause started.
    private var heldTailNorm = ""
    private var heldStableTicks = 0
    // Consecutive completed ticks where the windowed (anchorOnly) anchor
    // search failed to align. Drives the full-buffer resync fallback in
    // streamingTick — see its comment.
    private var anchorOnlyFailStreak = 0
    // Consecutive completed FULL-BUFFER ticks where neither the prefix check
    // nor the anchor aligned (Whisper permanently re-rendered typed words —
    // compound numerals "двадцать пять"→"25", units, respellings). Without a
    // recovery, live typing froze for the REST of the dictation and the
    // whole remainder splatted at release (log forensics: 38% of sessions
    // had 39-244 chars arrive only at release, worst case 17 s frozen).
    // At ≥3, emitDelta tries a neighborhood-bounded resync (see
    // boundedResyncEnd) whose worst-case seam error is a few words —
    // strictly better than an unbounded freeze.
    private var fullAnchorFailStreak = 0
    // Count of completed ticks seen while nothing has been typed yet this
    // segment (bootstrap). See emitDelta's leading-hallucination gate: the
    // very first completed tick (shortest, most ambiguous audio — highest
    // hallucination risk) is skipped; the second tick onward is trusted.
    private var bootstrapWaitTicks = 0
    // Whether anything was typed this session. Distinguishes "released after
    // a segment commit dropped all audio" (normal, just go Ready) from a
    // genuinely silent capture (mic broken — show the diagnostic).
    private var sessionHasTyped = false
    // A route interruption must remain visible after its captured tail is
    // transcribed. A later successful press starts with a clean outcome.
    private var captureIssue: String?
    // Segment commit threshold: at a confirmed pause (silent tail AND the
    // decode exactly matches what's already typed — `emitDelta`'s `consumed`
    // return value), audio above this length is dropped from the recorder so
    // later ticks re-decode a small buffer instead of the whole dictation.
    // `consumed` is only true when the UNSTRIPPED decode equals what's typed
    // (a hallucination-stripped candidate reports false) and only in
    // full-buffer mode — so nothing the audio contains can be lost by the
    // drop. Bounds tick latency growth on long dictations — removing this
    // (round 12) fixed a text-loss bug but let tick decode time grow
    // unbounded, reintroducing multi-second pauses.
    private let commitMinSamples = 64_000     // 4 s @ 16 kHz
    // Eager tail decoding: once the buffer outgrows this, each tick decodes
    // only the trailing window and aligns on the last typed words (anchor)
    // instead of the full-prefix check. CRITICAL constraint: the window MUST
    // exceed how far typed text lags behind speech, or the anchor words
    // scroll out of view, the anchor resync fails, and the lossy rebase
    // drops the un-typed gap — the "writes half, loses half" bug. A 7 s
    // window did exactly that whenever decode fell a few seconds behind on a
    // long phrase. 28 s sits just under Whisper's own 30 s window (the model
    // pads/truncates to 30 s internally, so feeding more is wasted anyway),
    // so the lagging anchor is effectively always in view and rebase never
    // fires in real dictation. Pauses keep the buffer short via segment
    // commit; only sustained >28 s pause-less speech ever hits this cap, and
    // token-level partials keep words flowing during the longer decode.
    private let tailWindowSamples = 448_000   // 28 s @ 16 kHz
    // Min audio for a NON-first decode of a segment. (Whisper's
    // windowClipTime 0.3 s eats the tail of every window, so the effective
    // decodable span is buffer − 0.3 s.) The 0.1 s interval approximates
    // tick chaining: the scheduler skips ticks while a
    // transcribe is running, so a short interval just restarts the next
    // transcribe almost immediately after the previous one finishes.
    private let streamingMinSamples = 6_400        // 0.4 s @ 16 kHz
    // Min audio for the FIRST decode of a segment. 0.4 s minus the 0.3 s
    // clip left ~0.1 s effective — the first decode returned "" in ~2/3 of
    // real sessions (log forensics), wasting a whole serialized decode
    // before anything useful could happen AND not even burning the
    // bootstrap-gate slot (empty candidates don't count). 0.7 s makes the
    // first decode near-always non-empty: it burns the bootstrap slot, and
    // the SECOND decode's partials type the first words. Net: first visible
    // character ~1.2-1.5 s instead of 2-3 s.
    private let firstDecodeMinSamples = 11_200     // 0.7 s @ 16 kHz
    // The timer is only a fallback while audio is still too short to decode.
    // Completed ticks explicitly start their successor, avoiding the old
    // 0-100 ms idle gap between model passes.
    private let streamingInterval: TimeInterval = 0.05

    // Accessibility permission is polled — user can toggle it in System
    // Settings at runtime, and we want the icon/status to reflect that.
    private var permissionPollTimer: Timer?

    static func main() {
        WhisperLogging.bootstrap()

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // No Dock icon
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBar = MenuBar()
        menuBar.statusText = "Loading model…"

        recorder = Recorder()
        transcriber = Transcriber()

        let initialHotkey = Config.hotkey
        hotkey = Hotkey(
            onPress: { [weak self] in
                Task { @MainActor in self?.startRecording() }
            },
            onRelease: { [weak self] in
                Task { @MainActor in self?.stopRecording() }
            },
            option: initialHotkey
        )
        recorder.forceBuiltInMic = Config.forceBuiltInMic
        recorder.onInterruption = { [weak self] in
            guard let self, self.streamingTimer != nil else { return }
            self.captureIssue = "Microphone changed - press the hotkey again"
            self.stopRecording()
        }
        menuBar.onBuiltInMicToggled = { [weak self] enabled in
            Config.forceBuiltInMic = enabled
            self?.recorder.forceBuiltInMic = enabled
        }

        menuBar.setHotkeyCheck(initialHotkey)
        menuBar.onHotkeySelected = { [weak self] option in
            guard let self = self else { return }
            // Finalize before changing the preference. Hotkey also balances
            // its held state, so the resulting duplicate release is harmless.
            if self.streamingTimer != nil { self.stopRecording() }
            Config.hotkey = option
            self.hotkey.setOption(option)
            self.menuBar.setHotkeyCheck(option)
        }

        Permissions.requestAccessibility()
        Permissions.requestMicrophone()

        StatusBridge.shared.onLogMessage = { [weak self] msg in
            self?.handleWhisperLog(msg)
        }

        Task {
            do {
                menuBar.statusText = "Preparing download…"
                let folder = try await transcriber.downloadModel { progress in
                    let pct = Int(progress.fractionCompleted * 100)
                    let done = progress.completedUnitCount
                    let total = progress.totalUnitCount
                    let mb = (total > 0) ? Int(done / 1_000_000) : 0
                    let totalMb = (total > 0) ? Int(total / 1_000_000) : 0
                    let label: String
                    if total > 0 {
                        label = "Downloading: \(pct)% (\(mb)/\(totalMb) MB)"
                    } else {
                        label = "Downloading…"
                    }
                    Task { @MainActor [weak self] in
                        guard let self, case .loading = self.modelAvailability else { return }
                        self.menuBar.statusText = label
                    }
                }
                menuBar.statusText = "Preparing Core ML and loading models…"
                try await transcriber.loadIntoMemory(modelFolder: folder)
                modelAvailability = .ready
                menuBar.statusText = "Ready"
            } catch {
                let message = "Model load error: \(error.localizedDescription) - restart Dictator to retry"
                modelAvailability = .failed(message)
                menuBar.statusText = message
            }
        }

        hotkey.onInstallStatus = { [weak self] ok, _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.menuBar.setHotkeyBlocked(!ok)
            }
        }
        hotkey.start()

        refreshPermissionIssue()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissionIssue() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.stop()
        permissionPollTimer?.invalidate()
    }

    private func refreshPermissionIssue() {
        hotkey.refresh()
        if !AXIsProcessTrusted() {
            menuBar.setPermissionIssue(.accessibility)
        } else if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            // Without this the .microphone issue case was unreachable — a
            // revoked mic only surfaced post-hoc as "No mic input" after a
            // wasted dictation.
            menuBar.setPermissionIssue(.microphone)
        } else {
            menuBar.setPermissionIssue(nil)
        }
    }

    private func handleWhisperLog(_ msg: String) {
        guard case .loading = modelAvailability else { return }
        let lower = msg.lowercased()
        guard lower.contains("model")
            || lower.contains("mel")
            || lower.contains("encoder")
            || lower.contains("decoder")
            || lower.contains("prewarm") else { return }

        let updated: String?
        if lower.contains("melspectrogram") || (lower.contains("mel") && lower.contains("loaded")) {
            updated = "Loading models… (mel ✓, audio encoder…)"
        } else if lower.contains("audioencoder") || (lower.contains("encoder") && lower.contains("loaded")) {
            updated = "Loading models… (encoder ✓, text decoder…)"
        } else if lower.contains("textdecoder") || (lower.contains("decoder") && lower.contains("loaded")) {
            updated = "Loading models… (decoder ✓)"
        } else if lower.contains("prewarm") {
            updated = "Prewarming Core ML…"
        } else {
            updated = nil
        }
        if let updated = updated {
            menuBar.statusText = updated
        }
    }

    // MARK: - Hold-to-talk

    private func startRecording() {
        // Re-entry guard: a second onPress while recording (hotkey option
        // switched mid-hold resets Hotkey.isHeld) would otherwise leak the
        // live repeating Timer and reset streamingPrefix, re-typing the
        // whole transcript on the next tick.
        guard streamingTimer == nil else { return }
        // A failed newer press still owns its error status. An older release
        // may deliver its text but must not replace that error with Ready.
        session += 1
        guard transcriber.isReady else {
            if case .failed(let message) = modelAvailability {
                menuBar.statusText = message
            } else {
                menuBar.statusText = "Model not ready - check loading status"
            }
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            menuBar.setPermissionIssue(.microphone)
            menuBar.statusText = "Cannot record - allow microphone access in Settings"
            return
        }
        do {
            try recorder.start()
        } catch {
            menuBar.statusText = "Cannot record: \(error.localizedDescription)"
            return
        }
        captureIssue = nil
        recordingStartedAt = Date()
        menuBar.statusText = "Listening…"
        streamingPrefix = ""
        anchorOnlyFailStreak = 0
        fullAnchorFailStreak = 0
        bootstrapWaitTicks = 0
        heldTailNorm = ""
        heldStableTicks = 0
        lastPartialTokens = 0
        sessionHasTyped = false
        sessionLanguage = nil
        // Previously released audio keeps FIFO priority in the scheduler.
        // Live streaming: every `streamingInterval` tick, snapshot the audio
        // buffer, re-transcribe, and emit the confirmed extension of what's
        // already typed (see emitDelta).
        streamingTimer = Timer.scheduledTimer(withTimeInterval: streamingInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.streamingTick() }
        }
    }

    /// Mid-recording snapshot transcribe. Re-runs Whisper on the growing
    /// audio buffer; if the new text strictly extends what we've already
    /// emitted (`streamingPrefix`), types the new tail word-by-word. If
    /// Whisper rewrote earlier words (no prefix match), skip — the next
    /// stable tick or the final transcribe on release picks up.
    private func streamingTick() {
        // Structural guard (not just an accident of recorder emptiness): a
        // tick Task queued behind stopRecording's prologue must not start a
        // decode against a dead session.
        guard streamingTimer != nil else { return }
        guard transcriptionScheduler.canStartLive else { return }
        let snapshot = recorder.snapshot()
        // The FIRST decode of a fresh segment needs more audio (0.7 s) to be
        // useful: windowClipTime eats 0.3 s off the tail, and an empty-result
        // decode wastes a whole serialized slot without even burning the
        // bootstrap gate.
        let minSamples = (streamingPrefix.isEmpty && bootstrapWaitTicks == 0)
            ? firstDecodeMinSamples : streamingMinSamples
        guard snapshot.count >= minSamples else { return }
        // Fresh segment (post-commit or session start) that is still pure
        // silence: don't decode it. Whisper hallucinates on near-silent
        // audio, and with an empty prefix the hallucination types straight
        // out. Conservative absolute threshold — real speech peaks are
        // orders of magnitude above it.
        if streamingPrefix.isEmpty, !AudioAdmission.hasSignal(snapshot) { return }
        let mySession = session
        decodeId += 1
        let myDecode = decodeId
        let language = sessionLanguage
        lastPartialTokens = 0

        // Acoustic completeness of the trailing word: a quiet tail means the
        // word ended (pause), not that the snapshot cut it mid-phoneme —
        // safe to release the held word if it's also 2-tick stable.
        let tailSilent = Self.isTailSilent(snapshot)

        // Eager tail decoding: past the window threshold, decode only the
        // trailing window. Confirmed audio is never re-decoded, so decode
        // time stays bounded no matter how long the hold is. Alignment
        // switches from full-prefix to the anchor (last typed words), which
        // is inside the window by construction.
        //
        // Resync fallback: if the anchor has failed to align for several
        // consecutive windowed ticks (e.g. a hallucination poisoned the
        // typed tail, or wording keeps shifting right at the window edge),
        // windowed mode has no way to recover on its own — it can only ever
        // see the last `tailWindowSamples` of audio. Periodically force ONE
        // full-buffer decode instead: slower for that single tick, but it
        // reuses the exact same safe hasPrefix/anchor logic against the
        // WHOLE buffer (nothing was ever dropped in windowed mode), so it
        // very reliably re-establishes alignment without any jump/rebase
        // risk. This is what fixes live typing staying frozen for the rest
        // of a long, pause-less dictation.
        let forceFullResync = anchorOnlyFailStreak >= 5
        let anchorOnly = snapshot.count > tailWindowSamples && !forceFullResync
        let decodeAudio = anchorOnly ? Array(snapshot.suffix(tailWindowSamples)) : snapshot

        var completedSuccessfully = false
        transcriptionScheduler.startLive {
            let output: Transcriber.Output
            do {
                output = try await self.transcriber.transcribe(
                    audio: decodeAudio,
                    language: language,
                    fastDraft: true,
                    onPartial: { [weak self] partial, tokenCount in
                        Task { @MainActor [weak self] in
                            self?.handlePartial(
                                partial, tokenCount: tokenCount,
                                session: mySession, decode: myDecode,
                                source: .tickPartial, anchorOnly: anchorOnly)
                        }
                    }
                )
            } catch {
                return
            }
            completedSuccessfully = true
            await MainActor.run {
                // Session check: a tick that was in flight across a
                // release→re-press must not emit session-1 text against
                // session-2's empty prefix (= double-typing the utterance).
                guard self.session == mySession, self.streamingTimer != nil else { return }
                if self.sessionLanguage == nil,
                   let detectedLanguage = output.detectedLanguage,
                   !detectedLanguage.isEmpty {
                    self.sessionLanguage = detectedLanguage
                }
                // Live preview is append-only. The release pass re-decodes
                // the remaining audio, but can only append an aligned tail.
                let consumed = self.emitDelta(
                    candidate: output.text, source: .tickFinal,
                    tailSilent: tailSilent, anchorOnly: anchorOnly)

                // Segment commit: at a CONFIRMED pause (silent tail AND
                // Whisper's own UNSTRIPPED decode of this audio exactly
                // equals what's typed — `consumed`), drop that audio from
                // the recorder so later ticks re-decode a small buffer
                // instead of the whole dictation; bounds tick latency.
                // Full-buffer mode only: a windowed decode verifies just the
                // last 28 s, so its `consumed` says nothing about the
                // pre-window audio it would be dropping.
                if tailSilent, consumed, !anchorOnly,
                   snapshot.count >= self.commitMinSamples {
                    self.recorder.dropFirst(snapshot.count)
                    self.streamingPrefix = ""
                    self.heldTailNorm = ""
                    self.heldStableTicks = 0
                    self.anchorOnlyFailStreak = 0
                    self.fullAnchorFailStreak = 0
                    self.bootstrapWaitTicks = 0
                    // Invalidate this decode's still-unlanded partials: with
                    // the prefix now empty, a late one would re-type the
                    // whole committed segment.
                    self.decodeId += 1
                }
            }
        } onCompletion: { [weak self] in
            // The scheduler releases the live slot first and admits another
            // preview only when every earlier release has completed.
            if completedSuccessfully { self?.streamingTick() }
        }
    }

    /// Token-rate partial from mid-decode. Within one decode the transcript
    /// only grows (autoregressive), so every partial is a strict prefix of
    /// that decode's final text — emitting from it carries the same risk as
    /// waiting for the decode to finish, just 100-300 ms sooner. This is
    /// what turns per-tick bursts into a near-continuous word flow.
    private func handlePartial(
        _ text: String, tokenCount: Int, session mySession: Int, decode myDecode: Int,
        source: TranscriptSource, anchorOnly: Bool = false
    ) {
        guard session == mySession, decodeId == myDecode else { return }
        guard tokenCount > lastPartialTokens else { return }
        lastPartialTokens = tokenCount
        emitDelta(candidate: text, source: source, tailSilent: false, anchorOnly: anchorOnly)
        // This callback can run after release and before the next press.
        // Preserve the latest prefix for that final session, so if a later
        // press resets streamingPrefix the final completion still subtracts
        // every partial it has already enqueued.
        finalTailContexts.recordEmittedPrefix(streamingPrefix, for: mySession)
    }

    /// Core streaming emission: diff `candidate` (a transcript of the current
    /// buffer) against what's already typed (`streamingPrefix`) and emit the
    /// confirmed new chunks through the pacer. `isFinal` marks a completed
    /// transcribe — only those drive the resync counter and the held-word
    /// release; token-rate partials just emit what they safely can.
    /// `anchorOnly` marks a sliding-window candidate (covers only the audio
    /// tail): the full-prefix check can't hold there, so alignment goes
    /// straight to the anchor (completed ticks only there).
    /// Returns true when the candidate is fully consumed — everything it
    /// decoded is typed (modulo trailing punct/ws). The tick uses that as
    /// the segment-commit condition.
    @discardableResult
    func emitDelta(
        candidate candidateRaw: String, source: TranscriptSource,
        tailSilent: Bool, anchorOnly: Bool = false
    ) -> Bool {
        // Shared filter for filler/outro hallucinations runs before diffing,
        // streamingPrefix, or the pacer can make a partial irreversible.
        // `wasStripped` feeds the consumed return — see the bottom comment.
        let isFinal = source.isCompleted
        let candidate = TranscriptTailFilter.sanitize(candidateRaw, source: source).text
        let wasStripped = candidate != candidateRaw
        let normCandidate = AppDelegate.normalizeForDiff(candidate)
        let normPrefix = AppDelegate.normalizeForDiff(streamingPrefix)
        func tail(_ s: String, _ n: Int = 50) -> String { String(s.suffix(n)) }
        if isFinal {
            dictDbg("emitDelta final anchorOnly=\(anchorOnly) cand[…]='\(tail(candidate))' prefix[…]='\(tail(streamingPrefix))'")
        }

        // Leading-hallucination gate: the FIRST completed tick of a fresh
        // segment decodes the shortest, most ambiguous audio (min 0.4 s) —
        // the highest-risk moment for Whisper to invent a whole bogus word
        // ("Anya lesi" instead of "А нельзя", "Çık") instead of a real one.
        // Unlike the tail (denylist + trimmed silence), a bad LEADING word
        // can't be caught by a filler-phrase list — it's not a stock filler,
        // just a wrong guess — and once typed it can never be erased (no
        // backspacing, round 14). Skip committing ONLY that very first
        // completed tick's result; by the second tick, meaningfully more
        // audio has accumulated and quality is usually far better. (An
        // earlier version required 2 ticks to fully AGREE before committing
        // — safer but visibly worse: it could take several ticks to agree,
        // and once it did, everything accumulated so far landed as one big
        // first chunk instead of flowing in word-by-word. Skip-one is a
        // better latency/safety trade for the failure modes actually seen.)
        // Partials are blocked only until the bootstrap slot is burned; from
        // then on they flow (a partial is a strict prefix of the same decode
        // whose final we already trust — letting tick #2's partials through
        // moves the first visible character ~250-500 ms earlier).
        if streamingPrefix.isEmpty {
            if isFinal {
                let trimmedCand = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCand.isEmpty else { return false }
                bootstrapWaitTicks += 1
                if bootstrapWaitTicks < 2 {
                    dictDbg("  bootstrap: skipping highest-risk tick #1 ('\(candidate)')")
                    return false
                }
            } else {
                guard bootstrapWaitTicks >= 1 else { return false }
            }
        }

        let afterLetters: String.Index
        if anchorOnly, !normPrefix.isEmpty {
            // Windowed mode: completed ticks ONLY. A partial is an
            // incomplete candidate, and the anchor's "last occurrence" rule
            // evaluated on an incomplete window can match an EARLIER
            // occurrence of a repeated phrase — re-typing the span between
            // the twins (confirmed duplication vector). Windowed mode is
            // rare (>28 s pause-less); final-tick cadence there is enough.
            guard isFinal else { return false }
            if let anchorEnd = AppDelegate.anchorResyncEnd(
                in: candidate, typedPrefix: streamingPrefix) {
                anchorOnlyFailStreak = 0
                fullAnchorFailStreak = 0
                afterLetters = anchorEnd
            } else {
                // Anchor (last typed words) not in this window yet. WAIT —
                // never jump forward (that skips the un-typed gap = lost
                // text). streamingTick's forceFullResync fallback recovers
                // from a persistent streak of this; the release pass is the
                // final backstop regardless.
                anchorOnlyFailStreak += 1
                dictDbg("  anchorOnly ANCHOR-FAIL streak=\(anchorOnlyFailStreak) — waiting (no jump)")
                return false
            }
        } else if normCandidate.hasPrefix(normPrefix) {
            if isFinal {
                anchorOnlyFailStreak = 0
                fullAnchorFailStreak = 0
            }
            guard normCandidate.count > normPrefix.count else { return !wasStripped }
            afterLetters = AppDelegate.indexAfterNormalizedCount(candidate, normPrefix.count)
        } else {
            // Whisper revised already-typed text ("пять" → "5", punctuation,
            // wording, …). Re-anchor on the last typed words to keep
            // appending forward. If the anchor can't align either, wait —
            // but NOT forever: a permanent re-rendering of the typed tail
            // (compound numerals "двадцать пять"→"25", units, respellings)
            // makes the anchor fail on every subsequent tick, and log
            // forensics showed that freeze delivering 39-244 chars only at
            // release in 38% of sessions. After 3 consecutive failures, try
            // a neighborhood-bounded resync: the last typed words matched
            // only near their EXPECTED position (±3 words), so the worst
            // seam error is a couple of words — strictly better than an
            // unbounded freeze, and the anchor's unbounded last-occurrence
            // risk doesn't apply.
            guard isFinal else { return false }
            if let anchorEnd = TranscriptRevisionAlignment.end(in: candidate, typed: streamingPrefix)
                ?? AppDelegate.anchorResyncEnd(in: candidate, typedPrefix: streamingPrefix) {
                fullAnchorFailStreak = 0
                anchorOnlyFailStreak = 0
                afterLetters = anchorEnd
                dictDbg("  full-buffer ANCHOR-OK")
            } else {
                fullAnchorFailStreak += 1
                if fullAnchorFailStreak >= 3,
                   let boundedEnd = AppDelegate.boundedResyncEnd(
                       in: candidate, typedPrefix: streamingPrefix) {
                    fullAnchorFailStreak = 0
                    afterLetters = boundedEnd
                    dictDbg("  full-buffer BOUNDED-RESYNC after fail streak")
                } else {
                    dictDbg("  full-buffer ANCHOR-FAIL streak=\(fullAnchorFailStreak) — waiting (no jump); release recovers")
                    return false
                }
            }
        }

        // Skip overlapping trailing punct/ws between streamingPrefix
        // and candidate so we don't double-emit a comma or space. If
        // the typed text already ends in whitespace, skip the
        // candidate's ENTIRE leading punct/ws run — a separator is
        // already typed, and partially skipping (old min() rule) left
        // a stray space behind a late-arriving comma ("привет␣␣как").
        let prefixTrailLen = streamingPrefix.reversed()
            .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
        let candLeadLen = candidate[afterLetters...]
            .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
        let overlap = streamingPrefix.last?.isWhitespace == true
            ? candLeadLen
            : min(prefixTrailLen, candLeadLen)
        let deltaStart = candidate.index(afterLetters, offsetBy: overlap)
        guard deltaStart < candidate.endIndex else { return !wasStripped }

        // Walk from deltaStart and split into chunks: each chunk is
        // ≥ minDeltaLetters letters and ends on a whitespace boundary, so
        // the still-growing last word is held back. Multiple chunks per
        // call get emitted as separate pacer units.
        let minDeltaLetters = 3
        var chunks: [String] = []
        var chunkStart = deltaStart
        var letterCount = 0
        var i = deltaStart
        while i < candidate.endIndex {
            let c = candidate[i]
            if c.isWhitespace {
                if letterCount >= minDeltaLetters {
                    let chunkEnd = candidate.index(after: i)
                    chunks.append(String(candidate[chunkStart..<chunkEnd]))
                    chunkStart = chunkEnd
                    letterCount = 0
                }
            } else if !c.isPunctuation {
                letterCount += 1
            }
            i = candidate.index(after: i)
        }

        // Held-word release. The whitespace-boundary rule above means the
        // last word only ships once the NEXT word appears — at a clause end
        // it would dangle. Release once the same tail survived: 2 completed
        // ticks + silent audio tail (pause = acoustically complete), or 3
        // completed ticks regardless (didn't grow through ~1 s of audio).
        var newPrefixEnd = chunkStart
        if isFinal {
            let remainderNorm = AppDelegate.normalizeForDiff(String(candidate[chunkStart...]))
            if !remainderNorm.isEmpty, remainderNorm == heldTailNorm {
                heldStableTicks += 1
            } else {
                heldStableTicks = 0
                heldTailNorm = remainderNorm
            }
            if !remainderNorm.isEmpty,
               (tailSilent && heldStableTicks >= 1) || heldStableTicks >= 2 {
                // Trim trailing punct/ws so the typed text ends in a letter:
                // a later revision ("слово" → "слово, …") then attaches its
                // punctuation via the overlap rule instead of conflicting.
                var trimEnd = candidate.endIndex
                while trimEnd > chunkStart {
                    let prev = candidate.index(before: trimEnd)
                    if candidate[prev].isPunctuation || candidate[prev].isWhitespace {
                        trimEnd = prev
                    } else {
                        break
                    }
                }
                if trimEnd > chunkStart {
                    chunks.append(String(candidate[chunkStart..<trimEnd]))
                    newPrefixEnd = trimEnd
                    heldTailNorm = ""
                    heldStableTicks = 0
                }
            }
        }

        if !chunks.isEmpty {
            streamingPrefix = String(candidate[..<newPrefixEnd])
            sessionHasTyped = true
            for chunk in chunks {
                pacer.enqueue(chunk)
            }
            if isFinal { dictDbg("  emit='\(chunks.joined())'") }
        } else if isFinal {
            dictDbg("  emit=<none>")
        }
        // Fully consumed = nothing but punct/ws past what's now typed, AND
        // nothing was hallucination-stripped from this candidate. The second
        // condition is load-bearing for the segment commit: if the strip
        // removed words, they might be REAL final words ("The button says
        // thank you" + pause) — reporting consumed would let the commit drop
        // the audio containing them, making the loss permanent and
        // unrecoverable. With consumed=false the audio stays; if it really
        // was a hallucination, the release pass strips it again for typing
        // purposes and nothing is harmed.
        return !wasStripped
            && AppDelegate.normalizeForDiff(String(candidate[newPrefixEnd...])).isEmpty
    }

    /// True when the last ~0.3 s of the snapshot is quiet relative to the
    /// whole utterance — evidence the trailing word ended in a pause rather
    /// than being cut mid-phoneme. Relative threshold, so mic gain and
    /// ambient noise floor don't need tuning.
    private static func isTailSilent(_ samples: [Float]) -> Bool {
        let tailCount = 4_800  // 0.3 s @ 16 kHz
        guard samples.count > tailCount else { return false }
        func rms(_ slice: ArraySlice<Float>) -> Float {
            guard !slice.isEmpty else { return 0 }
            var sum: Float = 0
            for v in slice { sum += v * v }
            return (sum / Float(slice.count)).squareRoot()
        }
        let tail = rms(samples.suffix(tailCount))
        let full = rms(samples[...])
        return full > 0 && tail < full * 0.3
    }

    /// Trim trailing near-silence from a capture before the final decode.
    /// Whisper fabricates tail phrases ("you", "thank you", subtitle credits)
    /// to fill non-speech audio between the last spoken word and hotkey
    /// release — the more trailing silence it's fed, the more it
    /// hallucinates. Cut the buffer just after the last loud frame (keeping a
    /// 0.3 s margin so the final word's decay isn't clipped). Only the TAIL
    /// is trimmed; speech earlier in the buffer is untouched. Relative
    /// threshold vs the loudest frame, so mic gain doesn't matter.
    private static func trimTrailingSilence(_ samples: [Float]) -> [Float] {
        let frame = 1_600   // 0.1 s @ 16 kHz
        let margin = 4_800  // 0.3 s kept after the last loud frame
        guard samples.count > frame * 3 else { return samples }
        var peaks: [Float] = []
        var i = 0
        while i < samples.count {
            let end = min(i + frame, samples.count)
            var p: Float = 0
            for j in i..<end { let a = abs(samples[j]); if a > p { p = a } }
            peaks.append(p)
            i = end
        }
        let maxPeak = peaks.max() ?? 0
        guard maxPeak > 0 else { return samples }
        // Capped: keyed purely to maxPeak, one transient (desk knock,
        // plosive pop near the mic) would put the threshold above ALL
        // ordinary speech frames and trim the entire tail after it.
        let thresh = min(maxPeak * 0.08, 0.02)
        var lastLoud = peaks.count - 1
        while lastLoud >= 0, peaks[lastLoud] < thresh { lastLoud -= 1 }
        guard lastLoud >= 0 else { return samples }
        let cut = min(samples.count, (lastLoud + 1) * frame + margin)
        return cut < samples.count ? Array(samples[..<cut]) : samples
    }

    /// On release or capture interruption, reserve a FIFO decode of the
    /// remaining audio. Only its accepted final result can append a tail;
    /// fallback attempts are provisional and must never enter another app.
    private func stopRecording() {
        guard streamingTimer != nil else { return }  // no active session (start was refused)
        streamingTimer?.invalidate()
        streamingTimer = nil
        // Bump the generation so a still-in-flight tick of this session can't
        // emit after this point (its continuation and partials check it).
        session += 1
        let mySession = session
        menuBar.statusText = "Transcribing…"
        // Abort the in-flight tick instead of waiting it out: WhisperKit
        // checks Task cancellation every decoder pass, so this lands in
        // ~10 ms — versus a 200-800 ms decode whose result we'd discard.
        // Removes the biggest fixed end-of-utterance stall.
        transcriptionScheduler.cancelLive()
        // Retain live progress for final alignment, including when a newer
        // press replaces the shared prefix before this final job runs.
        let audio = recorder.stop()
        // The final decode needs an immutable view of what was already
        // emitted at release. If the user starts the next utterance while it
        // runs, streamingPrefix becomes that new utterance's prefix.
        let typedAtRelease = streamingPrefix
        let captureIssueAtRelease = captureIssue
        let holdSec = recordingStartedAt.map { -$0.timeIntervalSinceNow } ?? 0
        let durationSec = Double(audio.count) / 16_000.0
        let peak = audio.map(abs).max() ?? 0

        // Short HOLD = a stray hotkey tap (quick Alt press/release) — reset
        // silently. Wall-clock, not audio length: a failed Recorder.start()
        // returns zero audio even for a long hold, and that must fall through
        // to the mic diagnostic below, not pass as a tap.
        if holdSec < 0.3 {
            streamingPrefix = ""
            heldTailNorm = ""
            heldStableTicks = 0
            menuBar.statusText = captureIssueAtRelease ?? "Ready"
            return
        }

        // Real attempt but no/silent audio = mic state broken (TCC stuck,
        // device mid-switch, engine failed to start). Surface it — unless
        // text was already typed this session: then the empty buffer just
        // means a segment commit dropped the audio and the user released
        // during the trailing pause. That's a successful dictation.
        if audio.count < 1_600 || !AudioAdmission.hasSignal(audio) {
            streamingPrefix = ""
            heldTailNorm = ""
            heldStableTicks = 0
            if sessionHasTyped {
                menuBar.statusText = captureIssueAtRelease ?? "Ready"
            } else {
                menuBar.statusText = captureIssueAtRelease ?? String(
                    format: "No mic input (%.2fs, peak %.3f) — check Microphone in Settings",
                    durationSec, peak
                )
            }
            return
        }

        lastPartialTokens = 0
        decodeId += 1
        let language = sessionLanguage
        // Ownership invariant: each release decode may only compare its final
        // transcript to progress emitted by the same release session.
        finalTailContexts.begin(session: mySession, emittedPrefix: typedAtRelease)
        transcriptionScheduler.enqueueFinal {
            var discardedQuietAudio = false
            do {
                // Decode the entire remaining buffer. WhisperKit splits long
                // audio internally; token limits and alignment still constrain
                // completeness (see LOGIC_AUDIT.md). Trim silence first.
                let decodeAudio = AppDelegate.trimTrailingSilence(audio)
                let output = try await self.transcriber.transcribe(
                    audio: decodeAudio,
                    language: language
                )
                let finalTail = TranscriptTailFilter.sanitize(
                    output.text, source: .releaseFinal)
                let trimmed = finalTail.text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    let isCurrentSession = self.session == mySession
                    if isCurrentSession, self.sessionLanguage == nil,
                       let detectedLanguage = output.detectedLanguage,
                       !detectedLanguage.isEmpty {
                        self.sessionLanguage = detectedLanguage
                    }
                    let typed = isCurrentSession
                        ? self.streamingPrefix
                        : self.finalTailContexts.emittedPrefix(
                            for: mySession, fallback: typedAtRelease)
                    if isCurrentSession {
                        self.streamingPrefix = ""
                        self.heldTailNorm = ""
                        self.heldStableTicks = 0
                        // No more partial callbacks from this decode may
                        // mutate the just-finalized session. A callback can
                        // be queued on MainActor after transcribe returns.
                        self.decodeId += 1
                    }
                    // Remaining tail past everything typed (streaming +
                    // final-pass partials). Same normalized machinery as the
                    // live path — the final pass routinely revises
                    // punctuation/case, so a raw hasPrefix + length-based
                    // fallback spliced mid-word ("орошо" instead of
                    // "хорошо"). If even the anchor resync can't align, emit
                    // nothing: typed text stays as-is rather than getting
                    // garbage appended.
                    // Quiet-capture hallucination check for a segment that
                    // never streamed anything live. Requires BOTH low peak
                    // AND hallucination-shaped text (≤2 words, or nothing
                    // but known fillers). Peak alone is not enough: real
                    // quiet/far speech can sit in the 0.001-0.005 band —
                    // the tick gate refusing to decode it is evidence the
                    // GATE fired, not that no one spoke. Multi-word real
                    // content types; a lone "you" on breath noise doesn't.
                    // When discarding, say so instead of a misleading
                    // "Ready" (the user spoke and got nothing).
                    let wordCount = trimmed
                        .split(whereSeparator: { $0.isWhitespace }).count
                    let looksHallucinated = wordCount <= 2
                    let toType: String?
                    if trimmed.isEmpty {
                        if typedAtRelease.isEmpty,
                           TranscriptTailFilter.isWholeStockOutro(output.text),
                           isCurrentSession {
                            discardedQuietAudio = true
                            dictDbg("  FINAL discarded as stock outro: '\(output.text)'")
                        }
                        toType = ""
                    } else if typed.isEmpty,
                              TranscriptTailFilter.isWholeStockOutro(trimmed) {
                        // The ENTIRE utterance is a stock Whisper filler
                        // Whisper invents to fill silence/noise ("Продолжение
                        // следует", "Спасибо за просмотр", subtitle credits).
                        // The tail peel/credit strip deliberately protect a
                        // whole-utterance (never strip everything), and the
                        // peak here can be above the silence gate (any
                        // background noise), so neither caught it — this is
                        // the gap. Discard regardless of peak. Gated on
                        // typed.isEmpty: real speech streams live, so nothing
                        // the user actually said is at risk.
                        dictDbg("  FINAL discarded as whole-utterance hallucination: '\(trimmed)'")
                        if isCurrentSession { discardedQuietAudio = true }
                        toType = ""
                    } else if typed.isEmpty, peak < 0.005, looksHallucinated {
                        dictDbg("  FINAL discarded as hallucination-on-silence: peak=\(peak) text='\(trimmed)'")
                        if isCurrentSession { discardedQuietAudio = true }
                        toType = ""
                    } else if typed.isEmpty {
                        toType = trimmed
                    } else {
                        // The live path already typed a prefix. Only append a
                        // release tail when it can be anchored to that prefix.
                        // The old "append the entire final transcript"
                        // fallback duplicated whole utterances whenever a
                        // fast draft and final decode disagreed near the start.
                        toType = AppDelegate.deltaAfterTyped(typed, in: trimmed)
                        if toType == nil {
                            dictDbg("FINAL alignment failed; preserving live text without duplicate")
                        }
                    }
                    dictDbg("FINAL full='\(trimmed)' typed[…]='\(String(typed.suffix(50)))' delta='\(toType ?? "<unaligned>")' current=\(isCurrentSession)")
                    if let toType, !toType.isEmpty { self.pacer.enqueue(toType) }
                    self.finalTailContexts.finish(session: mySession)
                }
                // FIFO ownership is satisfied once the tail is enqueued.
                // Cosmetic typing must not keep the model busy and delay the
                // next recording's decode. Only status waits for delivery.
                let finalStatus = captureIssueAtRelease ?? (discardedQuietAudio
                    ? "Ignored quiet audio (likely noise)" : "Ready")
                Task { @MainActor in
                    await self.pacer.waitUntilDrained()
                    if self.session == mySession {
                        self.menuBar.statusText = finalStatus
                    }
                }
            } catch {
                NSLog("Dictator: transcribe error: \(error)")
                await MainActor.run {
                    self.finalTailContexts.finish(session: mySession)
                    if self.session == mySession {
                        self.streamingPrefix = ""
                        self.heldTailNorm = ""
                        self.heldStableTicks = 0
                        self.menuBar.statusText = "Transcription error: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    /// The portion of `candidate` that comes after the already-typed `typed`
    /// text, aligned via the normalized diff (punctuation/case revisions
    /// don't break it) with the anchor resync as fallback, and the same
    /// punct/ws overlap-skip as the streaming path. nil = cannot align.
    static func deltaAfterTyped(_ typed: String, in candidate: String) -> String? {
        let normTyped = normalizeForDiff(typed)
        let normCandidate = normalizeForDiff(candidate)
        let afterTyped: String.Index
        if normTyped.isEmpty {
            afterTyped = candidate.startIndex
        } else if normCandidate.hasPrefix(normTyped) {
            afterTyped = indexAfterNormalizedCount(candidate, normTyped.count)
        } else if let anchorEnd = TranscriptRevisionAlignment.end(in: candidate, typed: typed)
            ?? anchorResyncEnd(in: candidate, typedPrefix: typed) {
            afterTyped = anchorEnd
        } else if let single = lastWordAnchorEnd(in: candidate, typedPrefix: typed) {
            // Release-only last resort: align on the LAST typed word's last
            // occurrence. Riskier than a multi-word anchor (kept out of the
            // live path), but at release the priority is to never lose the
            // un-typed remainder — typing the tail after the last word we
            // know we typed beats dropping half the utterance.
            afterTyped = single
        } else {
            return nil
        }
        let typedTrailLen = typed.reversed()
            .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
        let candLeadLen = candidate[afterTyped...]
            .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
        let overlap = typed.last?.isWhitespace == true
            ? candLeadLen
            : min(typedTrailLen, candLeadLen)
        let deltaStart = candidate.index(afterTyped, offsetBy: overlap)
        guard deltaStart < candidate.endIndex else { return "" }
        return String(candidate[deltaStart...])
    }

    /// Single-numeral word → digit map. Whisper's most common rewrite of
    /// already-typed text is flipping spelled-out numerals to digits
    /// ("пять" → "5"); folding both sides makes the anchor still match
    /// across the flip. Whole-word matches only — compound numerals
    /// ("двадцать") stay as-is.
    private static let numeralWords: [String: String] = [
        "ноль": "0", "нуль": "0", "один": "1", "одна": "1", "одно": "1", "раз": "1",
        "два": "2", "две": "2", "три": "3", "четыре": "4", "пять": "5",
        "шесть": "6", "семь": "7", "восемь": "8", "девять": "9", "десять": "10",
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
    ]

    /// Word key for anchor matching: normalized + numerals folded. NOT used
    /// for the letter-count prefix mapping — digit folding changes character
    /// counts and would desync indexAfterNormalizedCount.
    private static func anchorWordKey(_ word: Substring) -> String {
        let norm = normalizeForDiff(String(word))
        return numeralWords[norm] ?? norm
    }

    /// Fuzzy equality for anchor words: exact, or same stem with a short
    /// ending flip ("начал"↔"начала", "говорит"↔"говорить"). Whisper toggles
    /// morphological endings of already-typed words between re-decodes;
    /// requiring exact matches made the anchor fail on such ticks and froze
    /// live typing. Words of 3 letters get a tighter allowance (1 trailing
    /// char: "дом"↔"дома") — their form-jitter caused multi-second stalls
    /// while still being unambiguous enough within an anchor run; ≤2-letter
    /// words stay exact-only ("он"/"она" must not cross-match).
    private static func anchorKeysMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.hasPrefix(short) else { return false }
        if short.count >= 4 { return long.count - short.count <= 2 }
        if short.count == 3 { return long.count - short.count <= 1 }
        return false
    }

    /// Neighborhood-bounded resync for a PERSISTENT full-buffer anchor
    /// failure (Whisper permanently re-rendered typed words — "двадцать
    /// пять"→"25" and the like — so the exact typed tail exists in no
    /// decode). Search the candidate for a fuzzy match of one of the last 3
    /// typed words, but ONLY within ±3 word positions of where that word is
    /// EXPECTED by word count. The position bound is what makes this safe
    /// where a global last-occurrence single-word anchor is not: a false
    /// match can misplace the seam by at most a few words (a small dup or
    /// skip), never re-type or jump over a long span. Returns the index
    /// right after the matched word, or nil.
    private static func boundedResyncEnd(in candidate: String, typedPrefix: String) -> String.Index? {
        let typedKeys = typedPrefix
            .split(whereSeparator: { $0.isWhitespace })
            .map { anchorWordKey($0) }
            .filter { !$0.isEmpty }
        guard typedKeys.count >= 3 else { return nil }

        var candWords: [(key: String, end: String.Index)] = []
        var i = candidate.startIndex
        while i < candidate.endIndex {
            while i < candidate.endIndex, candidate[i].isWhitespace {
                i = candidate.index(after: i)
            }
            let start = i
            while i < candidate.endIndex, !candidate[i].isWhitespace {
                i = candidate.index(after: i)
            }
            if start < i {
                let key = anchorWordKey(candidate[start..<i])
                if !key.isEmpty { candWords.append((key, i)) }
            }
        }
        guard !candWords.isEmpty else { return nil }

        // Try the last typed word first, then the two before it. Skip
        // trivially short keys — they match everywhere.
        for back in 0..<3 {
            let typedIdx = typedKeys.count - 1 - back
            let key = typedKeys[typedIdx]
            guard key.count >= 3 else { continue }
            let lo = max(0, typedIdx - 3)
            let hi = min(candWords.count - 1, typedIdx + 3)
            guard lo <= hi else { continue }
            // Latest match within the neighborhood (omission-biased).
            for i in stride(from: hi, through: lo, by: -1)
            where anchorKeysMatch(candWords[i].key, key) {
                return candWords[i].end
            }
        }
        return nil
    }

    /// When Whisper permanently rewrites text we already typed, the
    /// normalized-prefix check fails on every subsequent transcribe. Recover
    /// by finding the LAST occurrence of the final typed words (anchor of
    /// 3, falling back to 2) in the new candidate; everything up to that
    /// point is treated as already typed. Last occurrence + multi-word run
    /// biases failure toward omission, never duplication (the no-revision
    /// invariant's safe side). Returns the index right after the matched
    /// anchor run, or nil.
    private static func anchorResyncEnd(in candidate: String, typedPrefix: String) -> String.Index? {
        let typedWords = typedPrefix
            .split(whereSeparator: { $0.isWhitespace })
            .map { anchorWordKey($0) }
            .filter { !$0.isEmpty }
        guard typedWords.count >= 2 else { return nil }

        var candWords: [(key: String, end: String.Index)] = []
        var i = candidate.startIndex
        while i < candidate.endIndex {
            while i < candidate.endIndex, candidate[i].isWhitespace {
                i = candidate.index(after: i)
            }
            let start = i
            while i < candidate.endIndex, !candidate[i].isWhitespace {
                i = candidate.index(after: i)
            }
            if start < i {
                let key = anchorWordKey(candidate[start..<i])
                if !key.isEmpty { candWords.append((key, i)) }
            }
        }

        for anchorLen in [3, 2] where typedWords.count >= anchorLen && candWords.count >= anchorLen {
            let anchor = Array(typedWords.suffix(anchorLen))
            var matchEnd: String.Index?
            for s in 0...(candWords.count - anchorLen) {
                var matches = true
                for k in 0..<anchorLen where !anchorKeysMatch(candWords[s + k].key, anchor[k]) {
                    matches = false
                    break
                }
                if matches { matchEnd = candWords[s + anchorLen - 1].end }
            }
            if let matchEnd { return matchEnd }
        }
        return nil
    }

    /// Single-word anchor: index right after the LAST occurrence of the last
    /// typed word (fuzzy) in the candidate. Release-only fallback used by
    /// `deltaAfterTyped` when the multi-word anchor fails — too false-match
    /// prone for the live path, acceptable at release where the goal is to
    /// recover the un-typed remainder rather than lose it. Skips trivially
    /// short words (≤2 letters) as anchors — they match everywhere.
    private static func lastWordAnchorEnd(in candidate: String, typedPrefix: String) -> String.Index? {
        let typedWords = typedPrefix
            .split(whereSeparator: { $0.isWhitespace })
            .map { anchorWordKey($0) }
            .filter { !$0.isEmpty }
        guard let lastTyped = typedWords.last, lastTyped.count >= 3 else { return nil }

        var matchEnd: String.Index?
        var i = candidate.startIndex
        while i < candidate.endIndex {
            while i < candidate.endIndex, candidate[i].isWhitespace { i = candidate.index(after: i) }
            let start = i
            while i < candidate.endIndex, !candidate[i].isWhitespace { i = candidate.index(after: i) }
            if start < i {
                let key = anchorWordKey(candidate[start..<i])
                if anchorKeysMatch(key, lastTyped) { matchEnd = i }
            }
        }
        return matchEnd
    }

    /// Normalization for all text diffing: lowercase, strip whitespace +
    /// punctuation. Whisper's mid-recording punctuation/case revisions
    /// (e.g. "секунд." → "секунд,", "будет." → "будет...") then don't read
    /// as "rewrote typed text" and don't stall live emissions.
    private static func normalizeForDiff(_ s: String) -> String {
        TranscriptTailFilter.normalize(s)
    }

    /// Walk `text` and find the position where the `n+1`-th letter starts
    /// (where "letter" = non-punctuation, non-whitespace character). Used
    /// to map "I've already typed N letters" into the offset in the
    /// current (possibly revised) Whisper transcript.
    private static func indexAfterNormalizedCount(_ text: String, _ n: Int) -> String.Index {
        guard n > 0 else { return text.startIndex }
        var count = 0
        var idx = text.startIndex
        while idx < text.endIndex {
            let c = text[idx]
            if !c.isPunctuation && !c.isWhitespace {
                count += 1
                idx = text.index(after: idx)
                if count == n { return idx }
            } else {
                idx = text.index(after: idx)
            }
        }
        return text.endIndex
    }

}
