import Foundation

/// Where a transcript candidate entered the emission pipeline.
///
/// Partial candidates can end in an unfinished stock outro. They need a
/// stricter policy than completed candidates because text sent to another
/// application's field cannot be taken back.
enum TranscriptSource: CaseIterable, Sendable {
    case tickPartial
    case tickFinal
    case releasePartial
    case releaseFinal

    var holdsPotentialStockOutro: Bool {
        self == .tickPartial || self == .releasePartial
    }

    var isCompleted: Bool {
        self == .tickFinal || self == .releaseFinal
    }
}

/// Shared admission policy for non-speech transcript tails.
///
/// The policy runs before `streamingPrefix` and `TypingPacer` mutate. A plain,
/// terminal stock outro is deliberately treated as a hallucination: text alone
/// cannot distinguish it from the rare case where it was dictated literally.
/// Quoted or extended phrases remain available for intentional use.
struct TranscriptTailFilter {
    struct Sanitized: Equatable, Sendable {
        let text: String
        let withheldPotentialStockOutro: Bool
    }

    private struct Word {
        let start: Int
        let end: Int
        let normalized: String
    }

    /// A single catalog drives whole-utterance rejection, terminal stripping,
    /// and partial-prefix withholding. These are recurring non-speech outros,
    /// not general language words or user-configured vocabulary.
    private static let stockOutroPhrases: [[String]] = [
        ["продолжение", "следует"],
        ["спасибо", "за", "просмотр"],
        ["спасибо", "за", "внимание"],
        ["подписывайтесь"],
        ["подписывайтесь", "на", "канал"],
        ["thank", "you", "for", "watching"],
        ["thanks", "for", "watching"],
        ["please", "subscribe"],
    ]

    private static let tailFillerCyrillic: Set<String> = [
        "сэнк", "сэнкью", "сэнкс", "тэнк", "тэнкью", "тенкью", "сенкью",
        "бай", "байбай",
    ]
    private static let tailFillerLatin: Set<String> = [
        "you", "thank", "thanks", "thankyou", "bye", "byebye",
    ]

    private static var stockOutroKeys: [String] {
        stockOutroPhrases.map { $0.joined() }
    }

    static func sanitize(_ text: String, source: TranscriptSource) -> Sanitized {
        var chars = Array(text)
        let sentenceEnders: Set<Character> = [".", "!", "?", "…"]

        // Pass 1a: peel trailing Cyrillic-tier fillers unconditionally.
        while let word = trailingWord(in: chars), word.start > 0,
              tailFillerCyrillic.contains(normalize(String(chars[word.start..<word.end]))) {
            chars = Array(chars[0..<word.start])
        }

        // Pass 1b: Latin filler words can be genuine sentence endings, so
        // remove a run only when it follows sentence-final punctuation.
        var runStart = chars.count
        var probe = chars
        while let word = trailingWord(in: probe), word.start > 0,
              tailFillerLatin.contains(normalize(String(probe[word.start..<word.end]))) {
            runStart = word.start
            probe = Array(probe[0..<word.start])
        }
        if runStart < chars.count {
            var i = runStart
            while i > 0, chars[i - 1].isWhitespace { i -= 1 }
            if i > 0, sentenceEnders.contains(chars[i - 1]) {
                chars = Array(chars[0..<runStart])
            }
        }

        // A complete terminal outro is removed regardless of a missing
        // punctuation boundary. Whisper frequently omits that boundary before
        // appending the stock phrase, which was the reported bypass.
        while removeCompleteTerminalStockOutro(from: &chars) {}

        // A partial like "Продолжение сле" must not emit "Продолжение " and
        // poison the append-only prefix before the next token completes the
        // phrase. Once it diverges ("продолжение следует завтра"), the next
        // candidate passes through unchanged and releases the withheld text.
        let withheldPotential = source.holdsPotentialStockOutro
            && withholdPotentialTerminalStockOutro(from: &chars)

        // Preserve the older credit rule for variable subtitle credits. It is
        // intentionally boundary-sensitive because ordinary text can mention
        // subtitles; the exact stock outros above are handled separately.
        var result = String(chars)
        let boundary = CharacterSet(charactersIn: ".!?…\n")
        let trimSet = CharacterSet(charactersIn: " \t\n.,!?…\"'»«-\u{2014}")
        for _ in 0..<3 {
            let body = result.trimmingCharacters(in: trimSet)
            guard !body.isEmpty else { break }
            let lastBoundary = body.rangeOfCharacter(from: boundary, options: .backwards)
            let segmentStart = lastBoundary?.upperBound ?? body.startIndex
            let segment = String(body[segmentStart...])
            let normalized = normalize(segment)
            let wordCount = segment.split(whereSeparator: { $0.isWhitespace }).count
            let isCredit = wordCount <= 4
                && (normalized.hasPrefix("субтитр") || normalized.hasPrefix("редакторсубтитр"))
            if isCredit, segmentStart > body.startIndex {
                result = String(body[..<segmentStart])
            } else {
                break
            }
        }
        return Sanitized(text: result, withheldPotentialStockOutro: withheldPotential)
    }

    /// Used as defense in depth at final release. Exact stock phrases are
    /// rejected even when a callback did not produce a partial first.
    static func isWholeStockOutro(_ text: String) -> Bool {
        let chars = Array(text)
        let textWords = words(in: chars)
        if let first = textWords.first, let last = textWords.last,
           isExplicitlyQuoted(chars, start: first.start, end: last.end) {
            // Match sanitize's literal-quotation policy. Normalization below
            // removes quotes, which otherwise rejects an intentionally quoted
            // whole utterance only when it did not already stream live.
            return false
        }
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }
        if stockOutroKeys.contains(normalized) { return true }
        if normalized.hasPrefix("субтитр") || normalized.hasPrefix("редакторсубтитр") {
            return true
        }
        return tailFillerCyrillic.contains(normalized) || tailFillerLatin.contains(normalized)
    }

    /// Shared normalization for the tail catalog and AppDelegate's diffing.
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .filter { !$0.isPunctuation && !$0.isWhitespace }
    }

    private static func removeCompleteTerminalStockOutro(from chars: inout [Character]) -> Bool {
        let words = words(in: chars)
        for phrase in stockOutroPhrases.sorted(by: { $0.count > $1.count }) {
            guard words.count >= phrase.count else { continue }
            let tail = Array(words.suffix(phrase.count))
            guard tail.map(\.normalized) == phrase else { continue }
            guard let first = tail.first, let last = tail.last,
                  !isExplicitlyQuoted(chars, start: first.start, end: last.end) else { continue }
            chars = Array(chars[..<first.start])
            return true
        }
        return false
    }

    private static func withholdPotentialTerminalStockOutro(from chars: inout [Character]) -> Bool {
        let words = words(in: chars)
        for word in words.reversed() {
            guard !hasOpeningQuoteBefore(chars, index: word.start) else { continue }
            let suffix = normalize(String(chars[word.start...]))
            guard !suffix.isEmpty else { continue }
            if stockOutroKeys.contains(where: { $0.hasPrefix(suffix) && $0 != suffix }) {
                chars = Array(chars[..<word.start])
                return true
            }
        }
        return false
    }

    private static func trailingWord(in chars: [Character]) -> (start: Int, end: Int)? {
        var end = chars.count
        while end > 0, chars[end - 1].isWhitespace || chars[end - 1].isPunctuation { end -= 1 }
        guard end > 0 else { return nil }
        var start = end
        while start > 0, !chars[start - 1].isWhitespace, !chars[start - 1].isPunctuation { start -= 1 }
        return (start, end)
    }

    private static func words(in chars: [Character]) -> [Word] {
        var result: [Word] = []
        var index = 0
        while index < chars.count {
            while index < chars.count, chars[index].isWhitespace || chars[index].isPunctuation {
                index += 1
            }
            let start = index
            while index < chars.count, !chars[index].isWhitespace, !chars[index].isPunctuation {
                index += 1
            }
            guard start < index else { continue }
            result.append(Word(
                start: start,
                end: index,
                normalized: normalize(String(chars[start..<index]))
            ))
        }
        return result
    }

    private static func hasOpeningQuoteBefore(_ chars: [Character], index: Int) -> Bool {
        var probe = index
        while probe > 0, chars[probe - 1].isWhitespace { probe -= 1 }
        guard probe > 0 else { return false }
        return ["\"", "«", "„", "“"].contains(chars[probe - 1])
    }

    private static func isExplicitlyQuoted(_ chars: [Character], start: Int, end: Int) -> Bool {
        guard hasOpeningQuoteBefore(chars, index: start) else { return false }
        var probe = end
        while probe < chars.count, chars[probe].isWhitespace { probe += 1 }
        guard probe < chars.count else { return false }
        return ["\"", "»", "“", "”"].contains(chars[probe])
    }
}
