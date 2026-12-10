import Foundation

public final class SpokenlyTranscriber: TranscriptionEngine, @unchecked Sendable {
    public let binaryPath: String?
    private let cleaner: HallucinationCleaner

    public var backend: STTBackend { .spokenlyCLI }

    public init(binaryPath: String? = nil) {
        self.binaryPath = binaryPath
        self.cleaner = HallucinationCleaner()
    }

    public func resolvedBinaryPath() -> String? {
        PipelineSubprocessRunner.findExecutable(
            explicitPath: binaryPath,
            binaryName: "spokenly",
            preferredPaths: [
                "~/.local/bin/spokenly",
                "/Applications/Spokenly.app/Contents/MacOS/spokenly",
            ]
        )
    }

    public func isAvailable() async -> Bool {
        resolvedBinaryPath() != nil
    }

    public func preload() async {
        // External Spokenly CLI daemon — no in-process model state to warm
    }

    public func transcribe(wavURL: URL) async throws -> TranscriptResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        if let metrics = HallucinationCleaner.audioMetrics(for: wavURL) {
            if metrics.duration < 0.3 || metrics.peakWindowRMS < 0.003 {
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
                return TranscriptResult(
                    backend: .spokenlyCLI,
                    modelName: "spokenly-local",
                    fullText: "",
                    segments: [],
                    words: [],
                    processingTimeMs: max(0, elapsedMs),
                    note: metrics.duration < 0.3
                        ? "Audio clip shorter than 0.3s; skipped transcription."
                        : "No speech energy detected in audio track."
                )
            }
        }

        guard let executable = resolvedBinaryPath() else {
            throw SubprocessTranscriptionError.binaryNotFound(name: "spokenly")
        }

        let result = try await PipelineSubprocessRunner.run(
            executablePath: executable,
            arguments: ["transcribe", wavURL.path, "--format", "json"]
        )
        guard result.exitCode == 0 else {
            let errText = String(data: result.stderr, encoding: .utf8) ?? ""
            throw SubprocessTranscriptionError.processFailed(
                executable: "spokenly",
                exitCode: result.exitCode,
                stderr: errText
            )
        }

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
        let parsed = try Self.parseSpokenlyJSON(result.stdout, processingTimeMs: max(0, elapsedMs))
        let (cleanedSegments, cleanedWords) = cleaner.clean(
            segments: parsed.segments,
            words: parsed.words,
            wavURL: wavURL
        )
        let fullText = cleanedSegments.map(\.text).joined(separator: " ")

        return TranscriptResult(
            backend: .spokenlyCLI,
            modelName: parsed.modelName,
            fullText: fullText,
            segments: cleanedSegments,
            words: cleanedWords,
            processingTimeMs: max(0, elapsedMs),
            note: cleanedSegments.isEmpty ? "No speech detected after silence filtering." : nil
        )
    }

    // MARK: - Pure JSON Parser

    private struct RawSpokenlyOutput: Decodable {
        let modelId: String?
        let model: String?
        let text: String?
        let segments: [RawSpokenlySegment]?
    }

    private struct RawSpokenlySegment: Decodable {
        let text: String
        let start: Double
        let end: Double
        let words: [RawSpokenlyWord]?
    }

    private struct RawSpokenlyWord: Decodable {
        let word: String
        let start: Double
        let end: Double
        let confidence: Double?
    }

    public static func parseSpokenlyJSON(
        _ data: Data,
        processingTimeMs: Int
    ) throws -> TranscriptResult {
        let decoded: RawSpokenlyOutput
        do {
            decoded = try JSONDecoder().decode(RawSpokenlyOutput.self, from: data)
        } catch {
            throw SubprocessTranscriptionError.invalidJSON(error.localizedDescription)
        }

        let modelName = decoded.modelId ?? decoded.model ?? "spokenly-local"
        var segments: [TranscriptSegment] = []
        var allWords: [TranscriptWord] = []

        for rawSeg in decoded.segments ?? [] {
            let cleanText = rawSeg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let segStart = max(0.0, rawSeg.start)
            let segEnd = max(segStart, rawSeg.end)

            let segWords: [TranscriptWord]
            if let rawWords = rawSeg.words, !rawWords.isEmpty {
                segWords = rawWords.compactMap { rw in
                    let token = rw.word.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { return nil }
                    let ws = max(0.0, rw.start)
                    let we = max(ws, rw.end)
                    return TranscriptWord(word: token, start: ws, end: we, confidence: rw.confidence)
                }
            } else {
                segWords = interpolateWords(text: cleanText, start: segStart, end: segEnd)
            }

            guard !cleanText.isEmpty || !segWords.isEmpty else { continue }
            let segmentText = cleanText.isEmpty ? HallucinationCleaner.joinWords(segWords) : cleanText
            segments.append(
                TranscriptSegment(
                    text: segmentText,
                    start: segStart,
                    end: segEnd,
                    words: segWords
                )
            )
            allWords.append(contentsOf: segWords)
        }

        if segments.isEmpty, let topText = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines), !topText.isEmpty {
            let words = interpolateWords(text: topText, start: 0.0, end: 0.0)
            segments.append(TranscriptSegment(text: topText, start: 0.0, end: 0.0, words: words))
            allWords = words
        }

        let fullText: String
        if !segments.isEmpty {
            fullText = segments.map(\.text).joined(separator: " ")
        } else {
            fullText = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        return TranscriptResult(
            backend: .spokenlyCLI,
            modelName: modelName,
            fullText: fullText,
            segments: segments,
            words: allWords,
            processingTimeMs: processingTimeMs
        )
    }

    private static func interpolateWords(text: String, start: TimeInterval, end: TimeInterval) -> [TranscriptWord] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let totalChars = max(1, tokens.reduce(0) { $0 + $1.count })
        let span = max(0.0, end - start)
        var cursor = start
        var output: [TranscriptWord] = []
        output.reserveCapacity(tokens.count)

        for (idx, token) in tokens.enumerated() {
            let isLast = idx == tokens.count - 1
            let dur = span * (Double(token.count) / Double(totalChars))
            let wordEnd = isLast ? end : (cursor + dur)
            output.append(TranscriptWord(word: token, start: cursor, end: max(wordEnd, cursor)))
            cursor = wordEnd
        }
        return output
    }
}
