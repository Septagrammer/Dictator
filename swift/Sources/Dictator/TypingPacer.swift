import Foundation

/// Paces synthetic-keystroke output so streamed transcription reads as a
/// steady word-by-word flow instead of per-tick bursts.
///
/// Streaming deltas arrive every few hundred ms, several words at once;
/// inserting each delta in one shot looks like stutter (pause - burst -
/// pause). A fixed per-word delay doesn't work either: 70 ms/word built a
/// backlog that lagged behind the live deltas (see git history). The fix is
/// an adaptive delay - relaxed pace while the queue is short, accelerating
/// as the backlog grows, so the queue provably drains within `drainBudgetNs`
/// no matter how fast deltas arrive.
@MainActor
final class TypingPacer {
    private let insert: (String) -> Void

    init(insert: @escaping (String) -> Void = Inserter.insert) {
        self.insert = insert
    }
    private var queue: [String] = []
    private var drainTask: Task<Void, Never>?
    // Emergency cancellation generation. Normal re-presses deliberately do
    // not use it: an older release tail must be delivered before the next
    // utterance, rather than silently dropped.
    private var generation = 0

    /// Max time budget per word. Recognition is already the dominant delay;
    /// keep the cosmetic type-out below a word of ordinary speech.
    private let maxDelayNs: UInt64 = 20_000_000
    /// Floor for large backlogs. A long release tail must reach the field in
    /// well under a second instead of remaining queued for several seconds.
    private let minDelayNs: UInt64 = 6_000_000
    /// Backlog budget; per-word time shrinks toward minDelayNs as the queue
    /// grows (delay = budget / queueCount, clamped to [min, max]). Live
    /// streaming rarely queues more than ~6 words per tick, so the cruise
    /// pace there stays maxDelayNs.
    private let drainBudgetNs: UInt64 = 180_000_000
    /// Pause between syllable pieces inside one word. The word "types out"
    /// instead of appearing whole — same throughput (syllable time is
    /// subtracted from the word's budget), but the motion is continuous,
    /// which masks the recognition latency.
    private let syllableDelayNs: UInt64 = 5_000_000

    func enqueue(_ text: String) {
        queue.append(contentsOf: Self.wordUnits(text))
        guard drainTask == nil, !queue.isEmpty else { return }
        let taskGeneration = generation
        drainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.generation == taskGeneration, !self.queue.isEmpty {
                let word = self.queue.removeFirst()
                let budget = min(self.maxDelayNs, max(self.minDelayNs, self.drainBudgetNs / UInt64(max(self.queue.count, 1))))
                var spent: UInt64 = 0
                // A release backlog is content waiting to be delivered, not
                // an animation. Whole-word insertion avoids accumulating one
                // sleep per syllable across dozens of pending words.
                let pieces = self.queue.count > 8 ? [word] : Self.syllablePieces(word)
                for (idx, piece) in pieces.enumerated() {
                    guard self.generation == taskGeneration else { return }
                    self.insert(piece)
                    if idx < pieces.count - 1 {
                        do {
                            try await Task.sleep(nanoseconds: self.syllableDelayNs)
                        } catch {
                            return
                        }
                        spent += self.syllableDelayNs
                    }
                }
                if !self.queue.isEmpty {
                    let rest = budget > spent ? budget - spent : 8_000_000
                    do {
                        try await Task.sleep(nanoseconds: rest)
                    } catch {
                        return
                    }
                }
            }
            if self.generation == taskGeneration {
                self.drainTask = nil
            }
        }
    }

    /// Drop queued output only for an explicit cancellation policy. Normal
    /// dictation re-presses must not call this because it would lose the
    /// previous utterance's recognized tail.
    func discardPending() {
        generation &+= 1
        queue.removeAll(keepingCapacity: false)
        let oldTask = drainTask
        drainTask = nil
        oldTask?.cancel()
    }

    /// Split a word unit into syllable-ish pieces — cut after each vowel.
    /// Pure cosmetics for the type-out motion; approximate syllables are
    /// fine ("печатались" → пе-ча-та-лись). A trailing vowel-less fragment
    /// glues to the previous piece; short units stay whole.
    private static let vowels: Set<Character> = Set("аеёиоуыэюяіїєaeiouyáéíóúůýěäöü")

    private static func syllablePieces(_ unit: String) -> [String] {
        guard unit.count > 3 else { return [unit] }
        var pieces: [String] = []
        var current = ""
        for ch in unit {
            current.append(ch)
            if let lower = ch.lowercased().first, Self.vowels.contains(lower) {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            if pieces.isEmpty { return [unit] }
            pieces[pieces.count - 1] += current
        }
        return pieces
    }

    /// Await until everything enqueued so far has been typed. Loops because
    /// new text may be enqueued while a drain is in flight.
    func waitUntilDrained() async {
        let taskGeneration = generation
        while generation == taskGeneration, let task = drainTask {
            await task.value
        }
    }

    /// Split into word units: optional leading whitespace + a run of
    /// non-whitespace, so punctuation stays glued to its word and no
    /// spurious spaces appear around commas. A trailing whitespace-only
    /// tail merges into the previous unit instead of becoming its own
    /// "word".
    private static func wordUnits(_ text: String) -> [String] {
        var units: [String] = []
        var i = text.startIndex
        while i < text.endIndex {
            let start = i
            while i < text.endIndex, text[i].isWhitespace { i = text.index(after: i) }
            while i < text.endIndex, !text[i].isWhitespace { i = text.index(after: i) }
            let unit = String(text[start..<i])
            if unit.allSatisfy({ $0.isWhitespace }), !units.isEmpty {
                units[units.count - 1] += unit
            } else if !unit.isEmpty {
                units.append(unit)
            }
        }
        return units
    }
}
