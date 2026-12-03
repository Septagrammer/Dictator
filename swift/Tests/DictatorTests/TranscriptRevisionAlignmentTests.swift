import XCTest
@testable import Dictator

final class TranscriptRevisionAlignmentTests: XCTestCase {
    func testSmallRewriteKeepsBoundaryBeforeNewWords() throws {
        let candidate = "Надо проверить следующую часть документа"
        let end = try XCTUnwrap(TranscriptRevisionAlignment.end(in: candidate, typed: "Нужно проверить "))
        XCTAssertEqual(String(candidate[end...]), " следующую часть документа")
    }

    func testDoesNotJumpToLaterRepeatedAnchor() throws {
        let candidate = "Надо проверить первую часть, затем надо проверить вторую часть"
        let end = try XCTUnwrap(TranscriptRevisionAlignment.end(in: candidate, typed: "Нужно проверить "))
        XCTAssertEqual(String(candidate[end...]), " первую часть, затем надо проверить вторую часть")
    }

    func testDisjointTextAndMissingAnchorStayUnaligned() {
        XCTAssertNil(TranscriptRevisionAlignment.end(in: "Совершенно другая история", typed: "Нужно проверить "))
        XCTAssertNil(TranscriptRevisionAlignment.end(in: "Нужно совершенно иначе сформулировать", typed: "Нужно проверить "))
        XCTAssertNil(TranscriptRevisionAlignment.end(in: "проверить", typed: "проверить "))
    }
}
