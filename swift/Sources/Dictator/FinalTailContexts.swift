/// Per-utterance progress for release decoding.
///
/// A release pass can continue after the user starts another utterance. Its
/// final transcript must be compared with the text that *that same pass* has
/// already emitted, never with either the prefix captured at release or the
/// next utterance's streaming prefix.
struct FinalTailContexts {
    private var emittedPrefixes: [Int: String] = [:]

    mutating func begin(session: Int, emittedPrefix: String) {
        precondition(emittedPrefixes[session] == nil, "A final session may be registered only once")
        emittedPrefixes[session] = emittedPrefix
    }

    mutating func recordEmittedPrefix(_ prefix: String, for session: Int) {
        guard emittedPrefixes[session] != nil else { return }
        emittedPrefixes[session] = prefix
    }

    func emittedPrefix(for session: Int, fallback: String) -> String {
        emittedPrefixes[session] ?? fallback
    }

    mutating func finish(session: Int) {
        emittedPrefixes.removeValue(forKey: session)
    }
}
