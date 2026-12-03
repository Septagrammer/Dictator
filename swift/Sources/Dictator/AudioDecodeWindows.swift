import Foundation

/// Bound speech per decoder context instead of treating a token-limited
/// 30-second pass as proof that all of its audio was transcribed.
enum AudioDecodeWindows {
    static let sampleRate = 16_000
    static let maximumSamples = 12 * sampleRate

    static func ranges(in audio: [Float]) -> [Range<Int>] {
        guard !audio.isEmpty else { return [] }
        var result: [Range<Int>] = []
        var start = 0
        let frame = 640 // 40 ms: choose a quiet boundary, without removing it.
        while audio.count - start > maximumSamples {
            let first = start + 8 * sampleRate
            let last = min(start + maximumSamples, audio.count - 3 * sampleRate)
            var cut = first
            var bestEnergy = Double.infinity
            for center in stride(from: first, through: last, by: frame) {
                var energy = 0.0
                for sample in audio[(center - frame / 2)..<(center + frame / 2)] {
                    energy += Double(sample) * Double(sample)
                }
                if energy < bestEnergy {
                    bestEnergy = energy
                    cut = center
                }
            }
            result.append(start..<cut)
            start = cut
        }
        result.append(start..<audio.count)
        return result
    }

    /// WhisperKit interprets consecutive pairs as [start, end] clips.
    /// Adjacent clips share exactly one boundary: no dropped/duplicated audio.
    static func clipTimestamps(in audio: [Float]) -> [Float] {
        guard audio.count > maximumSamples else { return [] }
        return ranges(in: audio).flatMap {
            [Float($0.lowerBound) / Float(sampleRate), Float($0.upperBound) / Float(sampleRate)]
        }
    }
}
