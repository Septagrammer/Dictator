import Cocoa

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var menuBar: MenuBar!
    var hotkey: Hotkey!
    var recorder: Recorder!
    var transcriber: Transcriber!

    // Serialized word-by-word inserter — chained via `await prev?.value` so
    // concurrent state updates can't interleave words in the target field.
    private var typingTask: Task<Void, Never>?
    private let interWordDelayNs: UInt64 = 70_000_000  // 70 ms between words

    // Streaming transcription state — periodic snapshot of the growing
    // Recorder buffer + diff against what we've already emitted, so text
    // appears in chunks during recording instead of all at once on release.
    private var streamingTimer: Timer?
    private var streamingPrefix: String = ""
    private var streamingInFlight = false
    // Previous tick's transcribe result. Local-agreement protocol: only emit
    // text that's identical across 2 consecutive transcribes. Whisper
    // hallucinations on intermediate buffers don't survive that filter.
    private var streamingLastText: String = ""
    // Whisper still hallucinates on tiny audio, but the local-agreement
    // filter (2-tick LCP) catches most of it. 0.6 s min lets the first
    // tick fire fast; 0.7 s interval keeps subsequent ticks tight without
    // overlapping (Whisper-large-v3-turbo transcribes ~0.5 s of audio in
    // ~200 ms on M-series).
    private let streamingMinSamples = 6_400    // 0.4 s @ 16 kHz
    private let streamingInterval: TimeInterval = 0.5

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
        menuBar.setHotkeyCheck(initialHotkey)
        menuBar.onHotkeySelected = { [weak self] option in
            Config.hotkey = option
            self?.hotkey.setOption(option)
            self?.menuBar.setHotkeyCheck(option)
        }

        Permissions.requestAccessibility()
        Permissions.requestInputMonitoring()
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
                        self?.menuBar.statusText = label
                    }
                }
                menuBar.statusText = "Loading models into memory… (1/3 mel)"
                try await transcriber.loadIntoMemory(modelFolder: folder)
                menuBar.statusText = "Prewarming Core ML…"
                try await transcriber.prewarm()
                menuBar.statusText = "Ready"
            } catch {
                menuBar.statusText = "Model load error: \(error.localizedDescription)"
            }
        }

        hotkey.onInstallStatus = { [weak self] ok, message in
            Task { @MainActor in
                guard let self = self else { return }
                if !ok {
                    self.menuBar.statusText = message
                }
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
        if !AXIsProcessTrusted() {
            menuBar.setPermissionIssue(.accessibility)
        } else {
            menuBar.setPermissionIssue(nil)
        }
    }

    private func handleWhisperLog(_ msg: String) {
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
        menuBar.statusText = "Listening…"
        streamingPrefix = ""
        streamingLastText = ""
        streamingInFlight = false
        recorder.start()
        // Live streaming: every `streamingInterval` snapshot the audio buffer,
        // re-transcribe, and emit only the longest common prefix between this
        // tick and the previous one (local-agreement). That filters out
        // Whisper hallucinations that don't survive two consecutive ticks.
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
        guard !streamingInFlight else { return }
        let snapshot = recorder.snapshot()
        guard snapshot.count >= streamingMinSamples else { return }
        streamingInFlight = true
        Task {
            let text: String
            do {
                text = try await transcriber.transcribe(audio: snapshot)
            } catch {
                await MainActor.run { self.streamingInFlight = false }
                return
            }
            await MainActor.run {
                self.streamingInFlight = false
                guard self.streamingTimer != nil else { return }
                let prevText = self.streamingLastText
                self.streamingLastText = text

                // Candidate = each tick's full transcribe. The 6+ letters
                // per chunk requirement below filters out most one-off
                // Whisper hallucinations (they're typically short: "и",
                // "you", "эм"), so we don't need the 2-tick LCP confirmation
                // that was slowing the live emit down.
                let candidate = text
                _ = prevText  // unused — kept for diagnostic shape
                let normCandidate = AppDelegate.normalizeForDiff(candidate)
                let normPrefix = AppDelegate.normalizeForDiff(self.streamingPrefix)
                guard normCandidate.hasPrefix(normPrefix) else { return }
                guard normCandidate.count > normPrefix.count else { return }

                let afterLetters = AppDelegate.indexAfterNormalizedCount(candidate, normPrefix.count)
                // Skip overlapping trailing punct/ws between streamingPrefix
                // and candidate so we don't double-emit a comma or space.
                let prefixTrailLen = self.streamingPrefix.reversed()
                    .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
                let candLeadLen = candidate[afterLetters...]
                    .prefix(while: { $0.isPunctuation || $0.isWhitespace }).count
                let overlap = min(prefixTrailLen, candLeadLen)
                let deltaStart = candidate.index(afterLetters, offsetBy: overlap)
                guard deltaStart < candidate.endIndex else { return }

                // Walk from deltaStart and split into chunks: each chunk is
                // ≥ 6 letters and ends on a whitespace boundary. Multiple
                // chunks per tick get emitted as separate Inserter calls so
                // each chunk types as its own "word-ish" unit, but several
                // can land per tick — keeps the per-emission visual effect
                // without pacing-related pauses between words.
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
                guard !chunks.isEmpty else { return }

                self.streamingPrefix = String(candidate[..<chunkStart])
                for chunk in chunks {
                    self.enqueueTyping(chunk)
                }
                return
            }
        }
    }

    /// On hotkey release: stop the recorder, run a one-shot Whisper transcribe
    /// on the full captured audio, and type the result word-by-word into the
    /// focused field. (We tried WhisperKit's `AudioStreamTranscriber` for
    /// live streaming but it silently returned zero segments — see git
    /// history; staying with the one-shot path until that's diagnosed.)
    private func stopRecording() {
        streamingTimer?.invalidate()
        streamingTimer = nil
        menuBar.statusText = "Transcribing…"
        let priorPrefix = streamingPrefix
        streamingPrefix = ""
        let audio = recorder.stop()
        let durationSec = Double(audio.count) / 16_000.0
        let peak = audio.map(abs).max() ?? 0

        // Silent capture = mic state broken (TCC stuck etc). Surface it.
        if audio.count < 1600 || peak < 0.001 {
            menuBar.statusText = String(
                format: "No mic input (%.2fs, peak %.3f) — check Microphone in Settings",
                durationSec, peak
            )
            return
        }

        Task {
            // Wait briefly for any in-flight streaming tick to settle so we
            // don't race with it on streamingPrefix.
            while await MainActor.run(body: { self.streamingInFlight }) {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            do {
                let text = try await transcriber.transcribe(audio: audio)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    await MainActor.run { self.menuBar.statusText = "Ready" }
                    return
                }
                // Compute the tail we haven't already streamed-typed. If
                // the streaming prefix matches, emit only the suffix;
                // otherwise (Whisper revised), fall back to length-based
                // suffix (may produce minor stutter, rare).
                let suffix: String
                if trimmed.hasPrefix(priorPrefix) {
                    suffix = String(trimmed.dropFirst(priorPrefix.count))
                } else {
                    suffix = trimmed.count > priorPrefix.count
                        ? String(trimmed.suffix(trimmed.count - priorPrefix.count))
                        : ""
                }
                let toType = priorPrefix.isEmpty
                    ? suffix.trimmingCharacters(in: .whitespacesAndNewlines)
                    : suffix
                if !toType.isEmpty {
                    await MainActor.run { self.enqueueTyping(toType) }
                    let task = await MainActor.run { self.typingTask }
                    await task?.value
                }
                await MainActor.run { self.menuBar.statusText = "Ready" }
            } catch {
                NSLog("Dictator: transcribe error: \(error)")
                await MainActor.run {
                    self.menuBar.statusText = "Transcription error: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Longest common prefix (character-level, Unicode-aware). Used by the
    /// streaming local-agreement filter — only the portion of Whisper output
    /// that's stable across two consecutive transcribes counts as confirmed.
    /// Strip whitespace + punctuation, lowercase. The diff check uses
    /// this so Whisper's mid-recording punctuation/case revisions
    /// (e.g. "секунд." → "секунд,", "будет." → "будет...") don't stall
    /// live emissions.
    private static func normalizeForDiff(_ s: String) -> String {
        return s.lowercased().filter { !$0.isPunctuation && !$0.isWhitespace }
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

    private static func longestCommonPrefix(_ a: String, _ b: String) -> String {
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex, j < b.endIndex, a[i] == b[j] {
            i = a.index(after: i)
            j = b.index(after: j)
        }
        return String(a[a.startIndex..<i])
    }

    // MARK: - Word-by-word typing

    private func enqueueTyping(_ text: String) {
        let previous = typingTask
        // One Inserter.insert per emission — typeGradually with 70 ms
        // per-word delay made the typing queue lag behind streaming deltas
        // (each tick's chunk took ~N×70 ms to print, blocking the next
        // emit). Whole-chunk paste keeps emissions visually "live" without
        // building a typing backlog.
        typingTask = Task { @MainActor in
            await previous?.value
            Inserter.insert(text)
        }
    }

    /// Insert `text` one word at a time. A "word" = optional leading whitespace
    /// + a run of non-whitespace chars; this keeps Whisper's punctuation glued
    /// to the right word (no spurious spaces around commas).
    @MainActor
    private func typeGradually(_ text: String) async {
        var i = text.startIndex
        while i < text.endIndex {
            let start = i
            while i < text.endIndex && text[i].isWhitespace {
                i = text.index(after: i)
            }
            while i < text.endIndex && !text[i].isWhitespace {
                i = text.index(after: i)
            }
            let chunk = String(text[start..<i])
            if !chunk.isEmpty {
                Inserter.insert(chunk)
                try? await Task.sleep(nanoseconds: interWordDelayNs)
            }
        }
    }
}
