import Foundation
import WhisperKit

/// WhisperKit wrapper — Apple Neural Engine + Metal accelerated Whisper.
/// Splits the load into two phases (download with progress, then load) so the
/// menubar can show "Downloading: 42% (300/720 MB)" while the model arrives.
final class Transcriber {
    /// Exposed so `AppDelegate` can spin up an `AudioStreamTranscriber` from
    /// the same loaded WhisperKit components (audioEncoder / textDecoder /
    /// tokenizer / etc).
    private(set) var pipe: WhisperKit?

    /// Model variant in `argmaxinc/whisperkit-coreml`. Underscore between
    /// version and "turbo". `v20240930` is the actual large-v3-turbo release.
    let modelName = "openai_whisper-large-v3-v20240930_turbo"
    let repo = "argmaxinc/whisperkit-coreml"

    /// Bias the model toward expected language mix (RU + EN/CS/UK code-switching).
    private let initialPrompt = """
    Это пример текста на русском языке, где встречаются \
    английские слова типа commit, push, repository, deploy, \
    а также česká slova jako káva, díky, prosím, dobře, \
    та українські фрази на кшталт привіт, дякую, будь ласка.
    """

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

    /// Step 2 of init: load the model files into RAM (Core ML compilation).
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

    /// Step 3 of init: prewarm Core ML compute units (one dummy forward pass).
    func prewarm() async throws {
        guard let pipe = pipe else { return }
        try await pipe.prewarmModels()
    }

    func transcribe(audio: [Float]) async throws -> String {
        guard let pipe = pipe else { return "" }
        // Skip accidental taps shorter than 300 ms.
        guard audio.count >= 16_000 / 3 else { return "" }

        let options = DecodingOptions(
            task: .transcribe,
            language: nil,
            temperature: 0,
            sampleLength: 224,
            usePrefillPrompt: true,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            promptTokens: nil
        )

        let results = try await pipe.transcribe(
            audioArray: audio,
            decodeOptions: options
        )
        let joined = results.map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined
    }
}
