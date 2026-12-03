import Foundation

/// Recover a small rewrite at the beginning of the SAME audio buffer.
/// Unlike a last-occurrence anchor, this cannot jump to a later repetition.
/// Not valid for sliding windows, whose origin differs from the typed prefix.
enum TranscriptRevisionAlignment {
    static func end(in candidate: String, typed: String) -> String.Index? {
        let old = words(typed).map(\.key)
        guard (2...256).contains(old.count), let last = old.last, last.count >= 3 else { return nil }
        let budget = min(2, max(1, old.count / 4))
        let new = Array(words(candidate).prefix(old.count + budget))
        guard new.count >= old.count - budget else { return nil }

        // Prefix edit distance, bounded to the expected seam. We need both
        // mostly unchanged preceding context and an unchanged final word.
        var row = Array(0...new.count)
        for (i, word) in old.enumerated() {
            var next = [Int](repeating: 0, count: new.count + 1)
            next[0] = i + 1
            for j in 1...new.count {
                next[j] = min(row[j] + 1, next[j - 1] + 1,
                              row[j - 1] + (word == new[j - 1].key ? 0 : 1))
            }
            row = next
        }
        let candidates = (max(1, old.count - budget)...new.count).filter {
            row[$0] <= budget && new[$0 - 1].key == last
        }
        guard let score = candidates.map({ row[$0] }).min() else { return nil }
        let best = candidates.filter { row[$0] == score }
        // Ambiguous repetition is not permission to skip or duplicate words.
        guard best.count == 1, let end = best.first else { return nil }
        return new[end - 1].end
    }

    private static func words(_ text: String) -> [(key: String, end: String.Index)] {
        text.split(whereSeparator: \.isWhitespace).compactMap { word in
            let key = TranscriptTailFilter.normalize(String(word))
            return key.isEmpty ? nil : (key, word.endIndex)
        }
    }
}
