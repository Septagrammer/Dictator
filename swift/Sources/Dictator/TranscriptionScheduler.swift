import Foundation

/// Owns admission to the single Whisper pipeline. Released audio has FIFO
/// priority over live previews, including releases queued before a task runs.
@MainActor
final class TranscriptionScheduler {
    private var liveTask: Task<Void, Never>?
    private var lastFinalTask: Task<Void, Never>?
    private(set) var pendingFinalCount = 0

    var canStartLive: Bool { liveTask == nil && pendingFinalCount == 0 }

    @discardableResult
    func startLive(
        _ operation: @escaping @MainActor () async -> Void,
        onCompletion: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        guard canStartLive else { return false }
        liveTask = Task { @MainActor in
            await operation()
            liveTask = nil
            onCompletion()
        }
        return true
    }

    func cancelLive() {
        // Cancellation is a request, not proof that Core ML stopped. Keep
        // ownership until the actual task returns, even if it ignores cancel.
        liveTask?.cancel()
    }

    @discardableResult
    func enqueueFinal(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        pendingFinalCount += 1
        let predecessor = lastFinalTask
        let live = liveTask
        live?.cancel()
        let task = Task { @MainActor in
            await predecessor?.value
            await live?.value
            await operation()
            pendingFinalCount -= 1
            if pendingFinalCount == 0 { lastFinalTask = nil }
        }
        lastFinalTask = task
        return task
    }
}
