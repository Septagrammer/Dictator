import XCTest
@testable import Dictator

final class RecorderTests: XCTestCase {
    func testStartupFailuresAreReportedCleanedAndRetryable() throws {
        let errors: [Error] = [
            Recorder.StartError.deviceNotReady,
            Recorder.StartError.unsupportedInputFormat,
            NSError(domain: "AudioEngine", code: -1)
        ]
        for error in errors {
            let failed = CaptureSessionStub()
            failed.startError = error
            failed.startSamples = [1]
            let recovered = CaptureSessionStub()
            recovered.startSamples = [2]
            var sessions = [failed, recovered]
            let recorder = Recorder { sessions.removeFirst() }

            XCTAssertThrowsError(try recorder.start()) { actual in
                XCTAssertEqual(actual.localizedDescription, error.localizedDescription)
            }
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(failed.stopCount, 1)
            XCTAssertEqual(recorder.snapshot(), [])

            recorder.forceBuiltInMic = false
            try recorder.start()
            failed.deliver([10])
            XCTAssertTrue(recorder.isRecording)
            XCTAssertEqual(recovered.builtInMicRequested, false)
            XCTAssertEqual(recorder.stop(), [2])
        }
    }

    func testStartAndStopCallbacksAreDrainedWithoutHoldingSampleLock() throws {
        let capture = CaptureSessionStub()
        // A real audio engine may run a callback while start/stop is waiting
        // for it. Delivering synchronously detects a sample-lock inversion.
        capture.startSamples = [1, 2]
        capture.stopSamples = [3, 4]
        let recorder = Recorder { capture }

        try recorder.start()
        XCTAssertEqual(recorder.snapshot(), [1, 2])
        XCTAssertEqual(recorder.stop(), [1, 2, 3, 4])
        capture.deliver([5])
        XCTAssertEqual(recorder.stop(), [])
        XCTAssertEqual(capture.stopCount, 1)
    }

    func testDuplicateStartPreservesTheActiveCaptureAndAudio() throws {
        let capture = CaptureSessionStub()
        capture.startSamples = [1, 2]
        var created = 0
        let recorder = Recorder {
            created += 1
            return capture
        }
        try recorder.start()
        try recorder.start()
        XCTAssertEqual(created, 1)
        recorder.dropFirst(1)
        capture.deliver([3])
        XCTAssertEqual(recorder.stop(), [2, 3])
    }

    func testInterruptedCaptureRetainsAudioAndOldCallbacksCannotAffectNewSession() throws {
        let first = CaptureSessionStub()
        first.startSamples = [1]
        first.stopSamples = [2]
        let second = CaptureSessionStub()
        second.startSamples = [100]
        second.stopSamples = [200]
        var captures = [first, second]
        let recorder = Recorder { captures.removeFirst() }
        var interruptions = 0
        recorder.onInterruption = { interruptions += 1 }

        try recorder.start()
        first.changeRoute()
        first.changeRoute()
        first.deliver([3])
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(interruptions, 1)
        XCTAssertEqual(recorder.snapshot(), [1, 2])
        // Release must consume the interrupted audio before a new start.
        XCTAssertThrowsError(try recorder.start())
        XCTAssertEqual(captures.count, 1)
        XCTAssertEqual(recorder.stop(), [1, 2])

        try recorder.start()
        first.changeRoute()
        first.deliver([4])
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(second.stopCount, 0)
        XCTAssertEqual(recorder.stop(), [100, 200])
        XCTAssertEqual(interruptions, 1)
    }

    func testInterruptionCanFinishRecordingImmediatelyWithoutLosingFinalSamples() throws {
        let capture = CaptureSessionStub()
        capture.startSamples = [1]
        capture.stopSamples = [2]
        let recorder = Recorder { capture }
        var returnedAudio: [Float]?
        recorder.onInterruption = { returnedAudio = recorder.stop() }

        try recorder.start()
        capture.changeRoute()
        XCTAssertEqual(returnedAudio, [1, 2])
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertFalse(recorder.isRecording)
        recorder.onInterruption = nil
    }

    func testRouteChangeDuringStartupFailsInsteadOfPublishingRecording() {
        let capture = CaptureSessionStub()
        capture.changesRouteDuringStart = true
        let recorder = Recorder { capture }
        var interruptions = 0
        recorder.onInterruption = { interruptions += 1 }

        XCTAssertThrowsError(try recorder.start()) { error in
            guard case Recorder.StartError.interruptedDuringStartup = error else {
                return XCTFail("Expected a failed startup, got \(error)")
            }
        }
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(interruptions, 0)
        XCTAssertEqual(recorder.stop(), [])
    }
}

/// Only the hardware producer is replaced. Sample routing, session ownership,
/// startup error propagation and teardown are exercised through real Recorder.
private final class CaptureSessionStub: RecorderCaptureSession {
    var startError: Error?
    var startSamples: [Float] = []
    var stopSamples: [Float] = []
    var changesRouteDuringStart = false
    private(set) var builtInMicRequested: Bool?
    private(set) var stopCount = 0
    private var receiveSamples: (([Float]) -> Void)?
    private var onConfigurationChange: (() -> Void)?

    func start(
        forceBuiltInMic: Bool,
        receiveSamples: @escaping ([Float]) -> Void,
        onConfigurationChange: @escaping () -> Void
    ) throws {
        builtInMicRequested = forceBuiltInMic
        self.receiveSamples = receiveSamples
        self.onConfigurationChange = onConfigurationChange
        receiveSamples(startSamples)
        if changesRouteDuringStart { onConfigurationChange() }
        if let startError { throw startError }
    }

    func deliver(_ samples: [Float]) { receiveSamples?(samples) }
    func changeRoute() { onConfigurationChange?() }

    func stop() {
        stopCount += 1
        receiveSamples?(stopSamples)
    }
}
