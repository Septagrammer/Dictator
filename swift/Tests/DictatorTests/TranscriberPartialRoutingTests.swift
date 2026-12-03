import Foundation
import WhisperKit
import XCTest
@testable import Dictator

final class TranscriberPartialRoutingTests: XCTestCase {
    func testReleaseWithFallbacksCannotEmitAnUnacceptedAttempt() {
        let callback = Transcriber.partialCallback(fastDraft: false) { _, _ in
            XCTFail("Release output must wait for the accepted transcription result")
        }

        XCTAssertNil(callback)
    }

    func testDraftForwardsOnlyItsFirstWindowThroughProductionCallback() throws {
        let sink = PartialSink()
        let callback = try XCTUnwrap(Transcriber.partialCallback(fastDraft: true) { text, count in
            sink.record(text: text, count: count)
        })

        // Use WhisperKit's actual progress payloads. A later window can have
        // more tokens than the first, so token-count ordering alone cannot
        // distinguish it from an extension of the first window's transcript.
        XCTAssertNil(callback(progress("first window", count: 8, window: 0)))
        XCTAssertNil(callback(progress("second window", count: 12, window: 1)))
        XCTAssertNil(callback(progress("third window", count: 4, window: 2)))

        XCTAssertEqual(sink.texts, ["first window"])
        XCTAssertEqual(sink.counts, [8])
    }

    private func progress(_ text: String, count: Int, window: Int) -> TranscriptionProgress {
        TranscriptionProgress(
            timings: TranscriptionTimings(), text: text,
            tokens: Array(repeating: 1, count: count), windowId: window)
    }
}

private final class PartialSink: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(text: String, count: Int)] = []

    func record(text: String, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        values.append((text, count))
    }

    var texts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values.map(\.text)
    }

    var counts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return values.map(\.count)
    }
}
