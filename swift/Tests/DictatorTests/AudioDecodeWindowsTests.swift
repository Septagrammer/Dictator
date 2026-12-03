import XCTest
@testable import Dictator

final class AudioDecodeWindowsTests: XCTestCase {
    func testEverySampleIsCoveredOnceIncludingShortFinalTail() {
        for count in [1, 192_000, 192_001, 208_000, 448_000, 1_296_000] {
            let audio = [Float](repeating: 0.1, count: count)
            let windows = AudioDecodeWindows.ranges(in: audio)
            XCTAssertEqual(windows.first?.lowerBound, 0)
            XCTAssertEqual(windows.last?.upperBound, count)
            XCTAssertEqual(windows.reduce(0) { $0 + $1.count }, count)
            for window in windows { XCTAssertLessThanOrEqual(window.count, 192_000) }
            for pair in zip(windows, windows.dropFirst()) { XCTAssertEqual(pair.0.upperBound, pair.1.lowerBound) }
            if windows.count > 1 { XCTAssertGreaterThanOrEqual(windows.last!.count, 48_000) }
            let timestamps = AudioDecodeWindows.clipTimestamps(in: audio)
            if count > 192_000 {
                XCTAssertEqual(timestamps.map { Int(round($0 * 16_000)) }, windows.flatMap { [$0.lowerBound, $0.upperBound] })
            } else { XCTAssertTrue(timestamps.isEmpty) }
        }
        XCTAssertTrue(AudioDecodeWindows.ranges(in: []).isEmpty)
    }

    func testChoosesQuietBoundaryWithoutDroppingThePause() {
        var audio = [Float](repeating: 0.1, count: 26 * 16_000)
        audio.replaceSubrange(159_680..<160_320, with: repeatElement(Float(0), count: 640))
        XCTAssertEqual(AudioDecodeWindows.ranges(in: audio).first, 0..<160_000)
    }
}
