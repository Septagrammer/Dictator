import XCTest
@testable import Dictator

final class FinalTailContextsTests: XCTestCase {
    func testOlderReleaseUsesPartialsEmittedBeforeNextPress() {
        var contexts = FinalTailContexts()
        contexts.begin(session: 2, emittedPrefix: "one ")

        // Final A emits a partial after its release, then the user presses B.
        contexts.recordEmittedPrefix("one two ", for: 2)

        XCTAssertEqual(
            contexts.emittedPrefix(for: 2, fallback: ""),
            "one two ",
            "A final pass must subtract its post-release partial before appending its tail"
        )
    }

    func testConcurrentReleaseSessionsKeepSeparatePrefixes() {
        var contexts = FinalTailContexts()
        contexts.begin(session: 2, emittedPrefix: "alpha ")
        contexts.begin(session: 4, emittedPrefix: "bravo ")
        contexts.recordEmittedPrefix("alpha beta ", for: 2)

        XCTAssertEqual(contexts.emittedPrefix(for: 2, fallback: ""), "alpha beta ")
        XCTAssertEqual(contexts.emittedPrefix(for: 4, fallback: ""), "bravo ")

        contexts.finish(session: 2)
        XCTAssertEqual(contexts.emittedPrefix(for: 2, fallback: "fallback"), "fallback")
        XCTAssertEqual(contexts.emittedPrefix(for: 4, fallback: ""), "bravo ")
    }
}
