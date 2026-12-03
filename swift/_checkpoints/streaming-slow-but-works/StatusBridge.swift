import Foundation
import Logging

/// Thread-safe bridge: WhisperKit emits log messages via swift-log; we
/// capture them and forward to a closure (set by AppDelegate) that updates
/// the menubar with the current phase ("Loading audio encoder…" etc).
@MainActor
final class StatusBridge {
    static let shared = StatusBridge()
    var onLogMessage: ((String) -> Void)?
    private init() {}
}

/// Custom swift-log handler. Whisper logs come through here; we fan out to
/// StatusBridge on the main actor so the UI can react.
struct WhisperLogHandler: LogHandler {
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]
    let label: String

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        let text = message.description
        Task { @MainActor in
            StatusBridge.shared.onLogMessage?(text)
        }
    }
}

/// Called once at process start (before WhisperKit initializes its loggers)
/// to install our custom handler.
enum WhisperLogging {
    nonisolated(unsafe) private static var bootstrapped = false

    static func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        LoggingSystem.bootstrap { label in
            var h = WhisperLogHandler(label: label)
            h.logLevel = .info
            return h
        }
    }
}
