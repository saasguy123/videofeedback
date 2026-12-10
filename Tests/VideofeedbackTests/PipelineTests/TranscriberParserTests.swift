import Foundation
import XCTest
@testable import VideofeedbackCore

final class TranscriberParserTests: XCTestCase {
    func testParseMlxWhisperJSONWithWordTimestamps() throws {
        let json = """
        {
          "text": " The button is clipped. Please widen the card.",
          "language": "en",
          "segments": [
            {
              "id": 0,
              "start": 0.12,
              "end": 1.85,
              "text": " The button is clipped.",
              "words": [
                { "word": " The", "start": 0.12, "end": 0.30, "probability": 0.99 },
                { "word": " button", "start": 0.32, "end": 0.72, "probability": 0.97 },
                { "word": " is", "start": 0.75, "end": 0.95, "probability": 0.98 },
                { "word": " clipped.", "start": 1.00, "end": 1.85, "probability": 0.95 }
              ]
            },
            {
              "id": 1,
              "start": 2.40,
              "end": 4.10,
              "text": " Please widen the card."
            }
          ]
        }
        """

        let result = try MlxWhisperTranscriber.parseMlxWhisperJSON(
            Data(json.utf8),
            modelName: "mlx-community/whisper-large-v3-turbo",
            processingTimeMs: 412
        )

        XCTAssertEqual(result.backend, .mlxWhisper)
        XCTAssertEqual(result.modelName, "mlx-community/whisper-large-v3-turbo")
        XCTAssertEqual(result.processingTimeMs, 412)
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].text, "The button is clipped.")
        XCTAssertEqual(result.segments[0].words.count, 4)
        XCTAssertEqual(result.segments[0].words[0].word, "The")
        XCTAssertEqual(result.segments[0].words[0].confidence ?? 0, 0.99, accuracy: 0.001)
        // Second segment had no words array -> interpolated across [2.40, 4.10]
        XCTAssertEqual(result.segments[1].words.count, 4)
        XCTAssertEqual(result.segments[1].words.first?.start ?? -1, 2.40, accuracy: 0.001)
        XCTAssertEqual(result.segments[1].words.last?.end ?? -1, 4.10, accuracy: 0.001)
        XCTAssertEqual(result.words.count, 8)
    }

    func testParseSpokenlyJSONInterpolatesWordTimestamps() throws {
        let json = """
        {
          "modelId": "parakeet-tdt-0.6b-v3",
          "segments": [
            {
              "text": "Move this tooltip left.",
              "start": 1.0,
              "end": 3.0
            },
            {
              "text": "Color contrast looks great.",
              "start": 4.0,
              "end": 6.5
            }
          ]
        }
        """

        let result = try SpokenlyTranscriber.parseSpokenlyJSON(
            Data(json.utf8),
            processingTimeMs: 280
        )

        XCTAssertEqual(result.backend, .spokenlyCLI)
        XCTAssertEqual(result.modelName, "parakeet-tdt-0.6b-v3")
        XCTAssertEqual(result.processingTimeMs, 280)
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].text, "Move this tooltip left.")
        XCTAssertEqual(result.segments[0].words.map(\.word), ["Move", "this", "tooltip", "left."])
        XCTAssertEqual(result.segments[0].words.first?.start ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(result.segments[0].words.last?.end ?? -1, 3.0, accuracy: 0.001)
        XCTAssertEqual(result.segments[1].words.count, 4)
        XCTAssertEqual(result.words.count, 8)
        XCTAssertEqual(result.fullText, "Move this tooltip left. Color contrast looks great.")
    }

    func testTranscriberRouterFallsBackAndNeverCrashesWhenAllFail() async throws {
        struct StubEngine: TranscriptionEngine {
            let backend: STTBackend
            let available: Bool
            let shouldFail: Bool
            let text: String

            func isAvailable() async -> Bool { available }
            func preload() async {}
            func transcribe(wavURL: URL) async throws -> TranscriptResult {
                if shouldFail {
                    throw SubprocessTranscriptionError.binaryNotFound(name: backend.rawValue)
                }
                return TranscriptResult(
                    backend: backend,
                    modelName: "stub-\(backend.rawValue)",
                    fullText: text,
                    segments: [TranscriptSegment(text: text, start: 0, end: 1)],
                    words: [TranscriptWord(word: text, start: 0, end: 1)],
                    processingTimeMs: 5
                )
            }
        }

        let dummyWav = URL(fileURLWithPath: "/tmp/unused.wav")

        // Preferred Parakeet fails -> falls back transparently to MLX Whisper
        let routerFallback = TranscriberRouter(
            preferredBackend: .fluidAudioParakeet,
            engines: [
                .fluidAudioParakeet: StubEngine(backend: .fluidAudioParakeet, available: true, shouldFail: true, text: ""),
                .mlxWhisper: StubEngine(backend: .mlxWhisper, available: true, shouldFail: false, text: "Fallback succeeded."),
                .spokenlyCLI: StubEngine(backend: .spokenlyCLI, available: false, shouldFail: false, text: ""),
            ]
        )
        let fallbackResult = try await routerFallback.transcribe(wavURL: dummyWav)
        XCTAssertEqual(fallbackResult.backend, .mlxWhisper)
        XCTAssertEqual(fallbackResult.fullText, "Fallback succeeded.")
        XCTAssertNotNil(fallbackResult.note)

        // All backends fail or unavailable -> returns graceful non-throwing TranscriptResult with note
        let routerAllFail = TranscriberRouter(
            preferredBackend: .mlxWhisper,
            engines: [
                .fluidAudioParakeet: StubEngine(backend: .fluidAudioParakeet, available: false, shouldFail: true, text: ""),
                .mlxWhisper: StubEngine(backend: .mlxWhisper, available: true, shouldFail: true, text: ""),
                .spokenlyCLI: StubEngine(backend: .spokenlyCLI, available: false, shouldFail: true, text: ""),
            ]
        )
        let graceful = try await routerAllFail.transcribe(wavURL: dummyWav)
        XCTAssertTrue(graceful.segments.isEmpty)
        XCTAssertNotNil(graceful.note)
        XCTAssertTrue(graceful.note?.contains("skipped") == true)
    }

    func testFluidAudioTranscriberResolvesCustomDirectoryFirstAndSkipsSilentWavInstantly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-fa-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Populate mock local Parakeet v3 structure in custom directory
        let required = [
            "Preprocessor.mlmodelc",
            "Encoder.mlmodelc",
            "Decoder.mlmodelc",
            "JointDecisionv3.mlmodelc",
            "parakeet_vocab.json",
        ]
        for name in required {
            try Data("ok".utf8).write(to: tempDir.appendingPathComponent(name))
        }

        let resolved = FluidAudioTranscriber.resolveLocalModelsDirectory(customDirectory: tempDir)
        XCTAssertEqual(resolved?.standardizedFileURL, tempDir.standardizedFileURL)

        let transcriber = FluidAudioTranscriber(modelsDirectory: tempDir)
        let available = await transcriber.isAvailable()
        XCTAssertTrue(available)

        // Write a 0.6s completely silent 16kHz mono 16-bit PCM WAV
        let silentWav = tempDir.appendingPathComponent("silent.wav")
        let sampleCount = 9_600
        let pcm = Data(count: sampleCount * 2)
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        var riffSize = UInt32(36 + pcm.count).littleEndian
        withUnsafeBytes(of: &riffSize) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        var fmtLen = UInt32(16).littleEndian
        var audioFmt = UInt16(1).littleEndian
        var channels = UInt16(1).littleEndian
        var sampleRate = UInt32(16_000).littleEndian
        var byteRate = UInt32(32_000).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bitsPerSample = UInt16(16).littleEndian
        var dataSize = UInt32(pcm.count).littleEndian
        withUnsafeBytes(of: &fmtLen) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &audioFmt) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &channels) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &sampleRate) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &byteRate) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &blockAlign) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: &bitsPerSample) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: &dataSize) { wav.append(contentsOf: $0) }
        wav.append(pcm)
        try wav.write(to: silentWav)

        // Must return clean empty transcript immediately without attempting CoreML load or throwing invalidAudioData
        let silentResult = try await transcriber.transcribe(wavURL: silentWav)
        XCTAssertEqual(silentResult.backend, .fluidAudioParakeet)
        XCTAssertTrue(silentResult.fullText.isEmpty)
        XCTAssertTrue(silentResult.segments.isEmpty)
        XCTAssertNotNil(silentResult.note)
    }
}
