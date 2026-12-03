import Cocoa
import Foundation

/// Insert text into the focused app via direct Unicode keystroke synthesis
/// (`CGEvent.keyboardSetUnicodeString`). No clipboard, no Cmd+V — the
/// characters arrive as if typed on the keyboard, so receivers that
/// special-case paste events (some chat apps, IDE input fields) can't
/// reinterpret the input and duplicate words. Needs only Accessibility
/// permission (same as Cmd+V approach), no Automation.
enum Inserter {
    static func insert(_ text: String) {
        guard !text.isEmpty else { return }

        // Diagnostic: every call appended to /tmp/dictator-inserter.log
        let line = String(
            format: "[%@] insert chars=%d text=%@\n",
            ISO8601DateFormatter().string(from: Date()),
            text.count, text
        )
        if let d = line.data(using: .utf8) {
            let p = "/tmp/dictator-inserter.log"
            if let h = FileHandle(forWritingAtPath: p) {
                h.seekToEndOfFile(); h.write(d); try? h.close()
            } else {
                try? d.write(to: URL(fileURLWithPath: p))
            }
        }

        // CGEvent.keyboardSetUnicodeString accepts up to ~20 UTF-16 units per
        // event. Chunk longer strings; type each chunk as a single synthetic
        // keyDown event. KeyUp isn't required for Unicode-string events.
        let utf16 = Array(text.utf16)
        let src = CGEventSource(stateID: .hidSystemState)
        let chunkSize = 20
        var idx = 0
        while idx < utf16.count {
            let end = min(idx + chunkSize, utf16.count)
            let chunk = Array(utf16[idx..<end])
            if let event = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                chunk.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        event.keyboardSetUnicodeString(
                            stringLength: chunk.count, unicodeString: base
                        )
                    }
                }
                event.post(tap: .cghidEventTap)
            }
            idx = end
        }
    }
}
