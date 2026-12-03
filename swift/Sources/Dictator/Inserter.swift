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

        // CGEvent.keyboardSetUnicodeString accepts up to ~20 UTF-16 units per
        // event. Chunk longer strings; type each chunk as a single synthetic
        // keyDown event. KeyUp isn't required for Unicode-string events.
        let utf16 = Array(text.utf16)
        let src = CGEventSource(stateID: .hidSystemState)
        let chunkSize = 20
        var idx = 0
        while idx < utf16.count {
            var end = min(idx + chunkSize, utf16.count)
            // Never split a surrogate pair across events — an unpaired high
            // surrogate at a chunk end renders as U+FFFD (or drops) in the
            // receiving app. Chunk size is 20, so end-1 > idx always holds.
            if end < utf16.count, (0xD800...0xDBFF).contains(utf16[end - 1]) {
                end -= 1
            }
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
