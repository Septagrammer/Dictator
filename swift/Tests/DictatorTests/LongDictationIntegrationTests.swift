import Foundation
import WhisperKit
import XCTest
@testable import Dictator

final class LongDictationIntegrationTests: XCTestCase {
    /// Exercises real decoder partials from subsecond snapshots and automatic
    /// language detection, with output captured in memory. This does not drive
    /// microphone capture, hotkey routing, or insertion into another app.
    @MainActor
    func testEarlyDraftPartialsWithAutomaticLanguage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let model = env["DICTATOR_TEST_MODEL"],
              let audioPath = env["DICTATOR_TEST_AUDIO"] else {
            throw XCTSkip("Set DICTATOR_TEST_MODEL and DICTATOR_TEST_AUDIO for local Core ML verification")
        }
        let transcriber = Transcriber()
        try await transcriber.loadIntoMemory(modelFolder: URL(fileURLWithPath: model))
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: audioPath)
        var inserted = ""
        let pacer = TypingPacer(insert: { inserted += $0 })
        let app = AppDelegate(pacer: pacer)
        var language: String?
        var generation = 0
        var lastTokens = 0
        for seconds in [0.7, 0.9, 1.2, 1.6, 2, 3, 4, 6, 9, 12, 18, 26.5, 26.5, 26.5] {
            generation += 1
            let decode = generation
            lastTokens = 0
            let output = try await transcriber.transcribe(
                audio: Array(audio.prefix(Int(seconds * 16_000))),
                language: language, fastDraft: true,
                onPartial: { text, tokens in
                    Task { @MainActor in
                        guard generation == decode, tokens > lastTokens else { return }
                        lastTokens = tokens
                        app.emitDelta(candidate: text, source: .tickPartial, tailSilent: false)
                    }
                })
            if language == nil { language = output.detectedLanguage }
            app.emitDelta(candidate: output.text, source: .tickFinal, tailSilent: seconds >= 26.5)
            await pacer.waitUntilDrained()
        }
        XCTAssertEqual(inserted.lowercased().components(separatedBy: "фиолетовый маяк").count - 1, 1)
    }

    /// Opt-in: uses an already installed model and a synthetic audio fixture.
    /// No microphone, network download, or insertion into the user's field.
    func testDenseSpeechRetainsItsEnding() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let model = env["DICTATOR_TEST_MODEL"],
              let audioPath = env["DICTATOR_TEST_AUDIO"] else {
            throw XCTSkip("Set DICTATOR_TEST_MODEL and DICTATOR_TEST_AUDIO for local Core ML verification")
        }
        let transcriber = Transcriber()
        try await transcriber.loadIntoMemory(modelFolder: URL(fileURLWithPath: model))
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: audioPath)
        let repeated = Array(repeating: audio + [Float](repeating: 0, count: 8_000), count: 3).flatMap { $0 }
        for (samples, draft, copies) in [(audio, true, 1), (audio, false, 1), (repeated, false, 3)] {
            let result = try await transcriber.transcribe(audio: samples, language: "ru", fastDraft: draft)
            NSLog("Dense speech: seconds=\(Double(samples.count) / 16000), draft=\(draft), text=\(result.text)")
            for checkpoint in ["железнодорожную станцию", "третьего предложения", "фиолетовый маяк"] {
                XCTAssertEqual(result.text.lowercased().components(separatedBy: checkpoint).count - 1, copies,
                               "Every audio window must retain checkpoint: \(checkpoint)")
            }
        }
        try await verifyGrowingLiveSpeech(repeated, transcriber: transcriber)
    }

    @MainActor
    private func verifyGrowingLiveSpeech(_ audio: [Float], transcriber: Transcriber) async throws {
        var inserted = ""
        let pacer = TypingPacer(insert: { inserted += $0 })
        let app = AppDelegate(pacer: pacer)
        for seconds in [2, 4, 8, 12, 18, 26, 36, 46, 56, 66, 76, 81, 81, 81] {
            let snapshot = Array(audio.prefix(seconds * 16_000))
            let windowed = snapshot.count > 448_000
            let samples = windowed ? Array(snapshot.suffix(448_000)) : snapshot
            let output = try await transcriber.transcribe(audio: samples, language: "ru", fastDraft: true)
            app.emitDelta(candidate: output.text, source: .tickFinal,
                          tailSilent: seconds >= 81, anchorOnly: windowed)
            await pacer.waitUntilDrained()
        }
        NSLog("Growing live output: \(inserted)")
        XCTAssertEqual(inserted.lowercased().components(separatedBy: "фиолетовый маяк").count - 1, 3,
                       "Growing-window emission must reach each ending once, not freeze after the first sentences")
    }
}
