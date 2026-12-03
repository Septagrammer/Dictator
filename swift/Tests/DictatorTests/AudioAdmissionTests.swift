import XCTest
@testable import Dictator

final class AudioAdmissionTests: XCTestCase {
    func testQuietPositiveAndNegativeSpeechAreAdmitted() {
        XCTAssertTrue(AudioAdmission.hasSignal([0, 0.002, 0]))
        XCTAssertTrue(AudioAdmission.hasSignal([0, -0.004, 0]))
    }

    func testSilenceAndInvalidSamplesDoNotStartDecode() {
        XCTAssertFalse(AudioAdmission.hasSignal([]))
        XCTAssertFalse(AudioAdmission.hasSignal([0, 0.0001, -0.0002]))
        XCTAssertFalse(AudioAdmission.hasSignal([.nan, .infinity, -.infinity]))
    }
}
