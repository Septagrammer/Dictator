import Foundation
import WhisperKit

/// WhisperKit wrapper — Apple Neural Engine + Metal accelerated Whisper.
/// Splits the load into two phases (download with progress, then load) so the
/// menubar can show "Downloading: 42% (300/720 MB)" while the model arrives.
final class Transcriber {
    private(set) var pipe: WhisperKit?

    struct Output: Sendable {
        let text: String
        /// Returned to AppDelegate instead of mutating shared state from a
        /// potentially stale asynchronous decode.
        let detectedLanguage: String?
    }

    /// True only when the models remain resident after startup specialization.
    /// WhisperKit's `prewarmModels()` deliberately unloads them again.
    var isReady: Bool { pipe?.modelState == .loaded }

    /// Model variant in `argmaxinc/whisperkit-coreml`. Underscore between
    /// version and "turbo". `v20240930` is the actual large-v3-turbo release.
    let modelName = "openai_whisper-large-v3-v20240930_turbo"
    let repo = "argmaxinc/whisperkit-coreml"

    /// Where the Whisper model files live on disk. Putting it under
    /// Application Support (instead of swift-transformers' default
    /// `~/Documents/huggingface`) keeps the model out of TCC-protected
    /// territory — otherwise macOS prompts for "Documents folder access"
    /// on first run, which is a confusing permission for a dictation app.
    private static var downloadBase: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Dictator/huggingface")
    }

    /// Step 1 of init: fetch the model files. Reports progress for the menubar.
    /// Returns the folder URL where the model was downloaded.
    func downloadModel(progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let base = Transcriber.downloadBase

        // One-time migration: if a previous build stored the model in the old
        // `~/Documents/huggingface` location, move it under Application Support
        // so the user doesn't redownload ~600 MB and Documents permission can
        // be revoked.
        try? Self.migrateDocumentsModelIfNeeded(to: base)

        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let localFolder = base
            .appendingPathComponent("models")
            .appendingPathComponent(repo)
            .appendingPathComponent(modelName)
        // WhisperKit.download starts with a remote model-list request even if
        // the complete snapshot is already on disk. That request can stall
        // forever offline, leaving the menubar at "Model still loading".
        // Use a verified local model immediately and touch the network only
        // for a genuinely missing or incomplete installation.
        let requiredModels = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]
        if requiredModels.allSatisfy({
            FileManager.default.fileExists(atPath: localFolder.appendingPathComponent($0).path)
        }) {
            return localFolder
        }
        return try await WhisperKit.download(
            variant: modelName,
            downloadBase: base,
            from: repo,
            progressCallback: progress
        )
    }

    private static func migrateDocumentsModelIfNeeded(to newBase: URL) throws {
        let fm = FileManager.default
        let oldBase = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("huggingface")
        guard fm.fileExists(atPath: oldBase.path) else { return }
        if fm.fileExists(atPath: newBase.path) { return }  // already migrated
        try fm.createDirectory(at: newBase.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: oldBase, to: newBase)
    }

    /// Load models into memory before publishing a ready transcription pipe.
    /// `prewarmModels()` in WhisperKit 0.18 can block indefinitely on some
    /// macOS/Core ML combinations and also unloads the models when it ends;
    /// it must not be part of the app's readiness path.
    func loadIntoMemory(modelFolder: URL) async throws {
        // Also point tokenizerFolder at our App-Support hub so WhisperKit's
        // internal `loadTokenizer` doesn't fall back to its own default
        // (`~/Documents/huggingface`) and re-trigger the TCC prompt.
        let config = WhisperKitConfig(
            modelFolder: modelFolder.path,
            tokenizerFolder: Transcriber.downloadBase,
            verbose: false,
            logLevel: .info,
            prewarm: false,
            load: false,
            download: false
        )
        let p = try await WhisperKit(config)
        try await p.loadModels()
        // loadModels() in some versions skips tokenizer init when our config
        // disables auto-load. Force it — AudioStreamTranscriber requires a
        // non-nil tokenizer at construction time.
        try await p.loadTokenizerIfNeeded()
        NSLog("Dictator: model loaded, pipe.tokenizer is \(p.tokenizer == nil ? "nil" : "non-nil")")
        pipe = p
    }

    /// - Parameters:
    ///   - fastDraft: streaming-tick mode. Disables temperature fallbacks —
    ///     each fallback re-runs the ENTIRE decode (up to 6x per tick on a
    ///     noisy intermediate buffer), and a draft tick's output is corrected
    ///     by the next tick anyway. The final pass keeps fallbacks for
    ///     accuracy.
    ///   - onPartial: draft-only progress for the first audio window. Release
    ///     decoding can reject an attempt and restart with a different
    ///     transcript, so its partials cannot safely reach append-only output.
    ///     WhisperKit dispatches unordered callbacks; callers still enforce
    ///     token-count monotonicity within the admitted draft window.
    func transcribe(
        audio: [Float],
        language: String?,
        fastDraft: Bool = false,
        onPartial: (@Sendable (String, Int) -> Void)? = nil
    ) async throws -> Output {
        guard let pipe = pipe else { return Output(text: "", detectedLanguage: nil) }
        // Below ~300 ms Whisper has nothing to work with — return empty
        // instead of hallucinating on a sliver of audio.
        guard audio.count >= 16_000 / 3 else { return Output(text: "", detectedLanguage: nil) }

        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: fastDraft ? 0 : 5,
            sampleLength: Constants.maxTokenContext,
            usePrefillPrompt: true,
            // Without this, WhisperKit never runs language detection (its own
            // default is `!usePrefillPrompt`, and we need usePrefillPrompt)
            // and silently forces the language token to Constants
            // .defaultLanguageCode = "en" for EVERY decode. On the short,
            // ambiguous audio of an early tick that measurably biases the
            // model toward English hallucinations — and since that hallucinated
            // text becomes the first typed words, every later tick's anchor
            // search (looking for those same words in the now-correct Russian
            // transcript) permanently fails, freezing live typing for the rest
            // of the utterance until the release pass recovers it from scratch.
            // Once sessionLanguage is pinned, detection is skipped entirely.
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            // The pinned decoder itself caps context at 224 tokens, even if
            // sampleLength is increased. Keep contiguous audio clips short
            // enough for ordinary dense speech; a 30-second window can exhaust
            // the context and silently skip its unrecognized remainder.
            clipTimestamps: AudioDecodeWindows.clipTimestamps(in: audio),
            // WhisperKit's default clips 1.0 s off the end of every window to
            // suppress clip-end hallucinations — which makes any transcribe of
            // <1 s audio return zero segments and delays the first streamed
            // word by ~600 ms. The app already defends against tail
            // hallucinations (prefix diff + last word held back), so a 0.3 s
            // clip is enough. (0.2 was tried and reverted: the rawer tail
            // destabilized consecutive transcripts, prefix agreement broke
            // more often and streaming visibly stalled.)
            windowClipTime: 0.3,
            promptTokens: nil
        )

        let callback = Self.partialCallback(fastDraft: fastDraft, onPartial: onPartial)

        let results = try await pipe.transcribe(
            audioArray: audio,
            decodeOptions: options,
            callback: callback
        )
        let detectedLanguage = language == nil && audio.count >= 32_000
            ? results.first?.language : nil
        let joined = results.map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Output(text: joined, detectedLanguage: detectedLanguage)
    }

    /// Admission boundary used by the actual WhisperKit transcription call.
    /// Fallback attempts and audio windows each restart their text and token
    /// count. Neither is a continuation of an already-emitted prefix.
    static func partialCallback(
        fastDraft: Bool,
        onPartial: (@Sendable (String, Int) -> Void)?
    ) -> TranscriptionCallback {
        guard fastDraft, let onPartial else { return nil }
        return { progress in
            // WhisperKit supplies window-local text, not the transcript of
            // preceding windows. The complete result joins those windows.
            guard progress.windowId == 0 else { return nil }
            onPartial(progress.text, progress.tokens.count)
            return nil  // continue; aborts go through Task cancellation
        }
    }
}
