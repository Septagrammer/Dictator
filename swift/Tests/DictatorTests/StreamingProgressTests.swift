import XCTest
@testable import Dictator

@MainActor
final class StreamingProgressTests: XCTestCase {
    func testTwoWordRevisionDoesNotFreezeTheRestOfTheHold() async {
        for (first, revised, ending) in [
            ("Хочу написать ", "Хочется написать подробное описание проекта ", "подробное описание проекта "),
            ("Нужно проверить ", "Надо проверить следующую часть документа ", "следующую часть документа "),
            ("Сегодня нужно проверить файл ", "Сегодня надо проверить файл и сохранить изменения, затем проверить файл снова ", "и сохранить изменения, затем проверить файл снова ")
        ] {
            var inserted = ""
            let pacer = TypingPacer(insert: { inserted += $0 })
            let app = AppDelegate(pacer: pacer)
            app.emitDelta(candidate: first, source: .tickFinal, tailSilent: false)
            app.emitDelta(candidate: first, source: .tickFinal, tailSilent: false)
            for _ in 0..<6 {
                app.emitDelta(candidate: revised, source: .tickFinal, tailSilent: false)
            }
            await pacer.waitUntilDrained()
            XCTAssertEqual(inserted, first + ending)
        }
    }

    func testReleaseUsesTheSamePositionBoundedRecovery() {
        XCTAssertEqual(AppDelegate.deltaAfterTyped("Нужно проверить ", in:
            "Надо проверить первую часть, затем надо проверить вторую часть"),
            "первую часть, затем надо проверить вторую часть")
        XCTAssertEqual(AppDelegate.deltaAfterTyped("Всё готово", in: "Всё готово"), "")
        XCTAssertNil(AppDelegate.deltaAfterTyped("Нужно проверить", in: "Совсем другая история"))
    }
}
