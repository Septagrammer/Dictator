import XCTest
@testable import Dictator

final class TranscriptTailFilterTests: XCTestCase {
    func testReportedOutroIsRemovedWithoutSentenceBoundaryOnEveryRoute() {
        let input = "Я уже закончил, продолжение следует…"

        for source in TranscriptSource.allCases {
            let result = TranscriptTailFilter.sanitize(input, source: source)
            XCTAssertEqual(result.text, "Я уже закончил, ", "source: \(source)")
        }
    }

    func testPartialStockOutroPrefixIsWithheldBeforeItCanReachPacer() {
        let partial = TranscriptTailFilter.sanitize(
            "Я уже закончил, продолжение сле", source: .releasePartial)

        XCTAssertEqual(partial.text, "Я уже закончил, ")
        XCTAssertTrue(partial.withheldPotentialStockOutro)

        let completed = TranscriptTailFilter.sanitize(
            "Я уже закончил, продолжение следует...", source: .releaseFinal)
        XCTAssertEqual(completed.text, "Я уже закончил, ")
        XCTAssertFalse(completed.withheldPotentialStockOutro)
    }

    func testPartialPrefixIsReleasedWhenItDivergesIntoNormalSpeech() {
        let result = TranscriptTailFilter.sanitize(
            "Продолжение следует завтра", source: .tickPartial)

        XCTAssertEqual(result.text, "Продолжение следует завтра")
        XCTAssertFalse(result.withheldPotentialStockOutro)
    }

    func testOtherCatalogOutroUsesTheSameSharedPolicy() {
        let input = "Готово спасибо за просмотр..."

        for source in TranscriptSource.allCases {
            XCTAssertEqual(
                TranscriptTailFilter.sanitize(input, source: source).text,
                "Готово ",
                "source: \(source)"
            )
        }
    }

    func testQuotedOrNonterminalPhraseIsPreserved() {
        XCTAssertEqual(
            TranscriptTailFilter.sanitize(
                "Фраза «Продолжение следует»", source: .releaseFinal).text,
            "Фраза «Продолжение следует»"
        )
        XCTAssertEqual(
            TranscriptTailFilter.sanitize(
                "Фраза «Продолжение следует» должна остаться в титрах",
                source: .tickFinal).text,
            "Фраза «Продолжение следует» должна остаться в титрах"
        )
        XCTAssertEqual(
            TranscriptTailFilter.sanitize(
                "Добавь субтитры к ролику", source: .releaseFinal).text,
            "Добавь субтитры к ролику"
        )
    }

    func testQuotedWholeOutroSurvivesBothReleaseAdmissionChecks() {
        for text in ["«Продолжение следует»", "\"Спасибо за просмотр\""] {
            // The final release first sanitizes, then classifies the entire
            // candidate when nothing has streamed. Both must honor quotes.
            let sanitized = TranscriptTailFilter.sanitize(text, source: .releaseFinal)
            XCTAssertEqual(sanitized.text, text)
            XCTAssertFalse(TranscriptTailFilter.isWholeStockOutro(sanitized.text))
        }
    }

    func testUnquotedWholeOutrosRemainRejected() {
        for text in ["Продолжение следует…", "Спасибо за просмотр!"] {
            XCTAssertTrue(TranscriptTailFilter.isWholeStockOutro(text))
            XCTAssertTrue(TranscriptTailFilter.sanitize(text, source: .releaseFinal).text.isEmpty)
        }
    }
}
