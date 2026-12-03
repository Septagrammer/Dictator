import XCTest
@testable import Dictator

@MainActor
final class TranscriptionSchedulerTests: XCTestCase {
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { continuation = $0 } }
        func open() { continuation?.resume(); continuation = nil }
    }

    func testReleasesReservePipelineAndKeepAudioOrderAcrossRapidPresses() async {
        let scheduler = TranscriptionScheduler()
        let liveStarted = expectation(description: "Live decode started")
        let gate = Gate()
        var delivered: [String] = []
        var nextPreviewWasAccepted = false
        scheduler.startLive {
            liveStarted.fulfill()
            // Models may ignore cancellation until a Core ML call completes.
            await gate.wait()
            delivered.append("live A stopped")
        } onCompletion: {
            nextPreviewWasAccepted = scheduler.startLive { delivered.append("live D") }
        }
        await fulfillment(of: [liveStarted], timeout: 2)

        scheduler.enqueueFinal { delivered.append("audio A final") }
        scheduler.enqueueFinal { delivered.append("audio B final") }
        let last = scheduler.enqueueFinal { delivered.append("audio C final") }
        XCTAssertEqual(scheduler.pendingFinalCount, 3)
        XCTAssertFalse(scheduler.startLive { delivered.append("premature preview") })
        XCTAssertTrue(delivered.isEmpty, "Cancelling a task must not release its pipeline slot")

        gate.open()
        await last.value
        XCTAssertEqual(delivered, ["live A stopped", "audio A final", "audio B final", "audio C final"])
        XCTAssertFalse(nextPreviewWasAccepted, "A completed preview cannot jump ahead of pending releases")
        XCTAssertEqual(scheduler.pendingFinalCount, 0)
        XCTAssertTrue(scheduler.canStartLive)
    }

    func testReleaseQueuedDuringOlderFinalStillPrecedesNewLiveAudio() async {
        let scheduler = TranscriptionScheduler()
        let firstStarted = expectation(description: "First release started")
        let gate = Gate()
        var output: [String] = []
        scheduler.enqueueFinal {
            firstStarted.fulfill()
            await gate.wait()
            output.append("first tail")
        }
        await fulfillment(of: [firstStarted], timeout: 2)
        let second = scheduler.enqueueFinal { output.append("second tail") }
        XCTAssertFalse(scheduler.startLive { output.append("third draft") })
        gate.open()
        await second.value
        XCTAssertEqual(output, ["first tail", "second tail"])

        let liveFinished = expectation(description: "New recording can decode")
        XCTAssertTrue(scheduler.startLive {
            output.append("third draft")
        } onCompletion: {
            liveFinished.fulfill()
        })
        await fulfillment(of: [liveFinished], timeout: 2)
        XCTAssertEqual(output, ["first tail", "second tail", "third draft"])
    }

    func testCancelledPreviewCompletionCannotStrandNextRelease() async {
        let scheduler = TranscriptionScheduler()
        let started = expectation(description: "Preview started")
        var cancellationObserved = false
        scheduler.startLive {
            started.fulfill()
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } catch {
                cancellationObserved = true
            }
        }
        await fulfillment(of: [started], timeout: 2)
        var releaseRan = false
        let released = scheduler.enqueueFinal { releaseRan = true }
        await released.value
        XCTAssertTrue(cancellationObserved)
        XCTAssertTrue(releaseRan)
        XCTAssertTrue(scheduler.canStartLive)
    }
}
