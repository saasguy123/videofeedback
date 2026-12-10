import Foundation

public enum SubprocessTranscriptionError: Error, LocalizedError, Sendable {
    case binaryNotFound(name: String)
    case processFailed(executable: String, exitCode: Int32, stderr: String)
    case missingOutputFile(URL)
    case invalidJSON(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            return "\(name) CLI binary not found on this Mac."
        case .processFailed(let executable, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "\(executable) exited with status \(exitCode)."
            }
            return "\(executable) exited with status \(exitCode): \(trimmed)"
        case .missingOutputFile(let dir):
            return "Expected JSON output file was not created in \(dir.path)."
        case .invalidJSON(let detail):
            return "Failed to parse transcription JSON: \(detail)"
        }
    }
}

internal struct SubprocessResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

internal enum PipelineSubprocessRunner {
    static func findExecutable(
        explicitPath: String?,
        binaryName: String,
        preferredPaths: [String]
    ) -> String? {
        let fm = FileManager.default
        if let explicitPath, !explicitPath.isEmpty {
            let expanded = (explicitPath as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        for candidate in preferredPaths {
            let expanded = (candidate as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":").map(String.init) where !dir.isEmpty {
                let full = (dir as NSString).appendingPathComponent(binaryName)
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }

        return nil
    }

    static func run(
        executablePath: String,
        arguments: [String],
        extraPathEntries: [String] = []
    ) async throws -> SubprocessResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments

            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let standardPaths = [
                "\(home)/.local/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin",
            ] + extraPathEntries
            let existingPath = env["PATH"] ?? ""
            let existingParts = existingPath.split(separator: ":").map(String.init)
            var merged: [String] = []
            for p in existingParts + standardPaths where !p.isEmpty && !merged.contains(p) {
                merged.append(p)
            }
            env["PATH"] = merged.joined(separator: ":")
            process.environment = env

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            final class PipeCollector: @unchecked Sendable {
                let lock = NSLock()
                var stdout = Data()
                var stderr = Data()
            }

            let collector = PipeCollector()
            let readGroup = DispatchGroup()

            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                collector.lock.lock()
                collector.stdout = data
                collector.lock.unlock()
                readGroup.leave()
            }

            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                collector.lock.lock()
                collector.stderr = data
                collector.lock.unlock()
                readGroup.leave()
            }

            process.terminationHandler = { proc in
                readGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    collector.lock.lock()
                    let out = collector.stdout
                    let err = collector.stderr
                    collector.lock.unlock()
                    continuation.resume(returning: SubprocessResult(
                        exitCode: proc.terminationStatus,
                        stdout: out,
                        stderr: err
                    ))
                }
            }

            do {
                try process.run()
            } catch {
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
    }
}

public final class MlxWhisperTranscriber: TranscriptionEngine, @unchecked Sendable {
    public let binaryPath: String?
    public let modelName: String
    private let cleaner: HallucinationCleaner

    public var backend: STTBackend { .mlxWhisper }

    public init(
        binaryPath: String? = nil,
        modelName: String = "mlx-community/whisper-large-v3-turbo"
    ) {
        self.binaryPath = binaryPath
        self.modelName = modelName
        self.cleaner = HallucinationCleaner()
    }

    public func resolvedBinaryPath() -> String? {
        PipelineSubprocessRunner.findExecutable(
            explicitPath: binaryPath,
            binaryName: "mlx_whisper",
            preferredPaths: [
                "~/.local/bin/mlx_whisper",
                "/opt/homebrew/bin/mlx_whisper",
                "/usr/local/bin/mlx_whisper",
            ]
        )
    }

    public func isAvailable() async -> Bool {
        resolvedBinaryPath() != nil
    }

    public func preload() async {
        // Subprocess CLI — no in-process model state to warm
    }

    public func transcribe(wavURL: URL) async throws -> TranscriptResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        if let metrics = HallucinationCleaner.audioMetrics(for: wavURL) {
            if metrics.duration < 0.3 || metrics.peakWindowRMS < 0.003 {
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
                return TranscriptResult(
                    backend: .mlxWhisper,
                    modelName: modelName,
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
            throw SubprocessTranscriptionError.binaryNotFound(name: "mlx_whisper")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-mlx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let args = [
            wavURL.path,
            "--model", modelName,
            "--output-format", "json",
            "--output-dir", tempDir.path,
            "--word-timestamps", "True",
            "--condition-on-previous-text", "False",
            "--hallucination-silence-threshold", "1.0",
        ]

        let result = try await PipelineSubprocessRunner.run(executablePath: executable, arguments: args)
        guard result.exitCode == 0 else {
            let errText = String(data: result.stderr, encoding: .utf8) ?? ""
            throw SubprocessTranscriptionError.processFailed(
                executable: "mlx_whisper",
                exitCode: result.exitCode,
                stderr: errText
            )
        }

        let expectedJSON = tempDir.appendingPathComponent(
            wavURL.deletingPathExtension().lastPathComponent + ".json"
        )
        let jsonURL: URL
        if FileManager.default.fileExists(atPath: expectedJSON.path) {
            jsonURL = expectedJSON
        } else if let found = (try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        ))?.first(where: { $0.pathExtension.lowercased() == "json" }) {
            jsonURL = found
        } else {
            throw SubprocessTranscriptionError.missingOutputFile(tempDir)
        }

        let data = try Data(contentsOf: jsonURL)
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
        let parsed = try Self.parseMlxWhisperJSON(data, modelName: modelName, processingTimeMs: max(0, elapsedMs))

        let (cleanedSegments, cleanedWords) = cleaner.clean(
            segments: parsed.segments,
            words: parsed.words,
            wavURL: wavURL
        )
        let fullText = cleanedSegments.map(\.text).joined(separator: " ")

        return TranscriptResult(
            backend: .mlxWhisper,
            modelName: modelName,
            fullText: fullText,
            segments: cleanedSegments,
            words: cleanedWords,
            processingTimeMs: max(0, elapsedMs),
            note: cleanedSegments.isEmpty ? "No speech detected after silence filtering." : nil
        )
    }

    // MARK: - Pure JSON Parser

    private struct RawMlxOutput: Decodable {
        let text: String?
        let segments: [RawMlxSegment]?
    }

    private struct RawMlxSegment: Decodable {
        let text: String
        let start: Double
        let end: Double
        let words: [RawMlxWord]?
    }

    private struct RawMlxWord: Decodable {
        let word: String
        let start: Double
        let end: Double
        let probability: Double?
        let confidence: Double?
    }

    public static func parseMlxWhisperJSON(
        _ data: Data,
        modelName: String,
        processingTimeMs: Int
    ) throws -> TranscriptResult {
        let decoded: RawMlxOutput
        do {
            decoded = try JSONDecoder().decode(RawMlxOutput.self, from: data)
        } catch {
            throw SubprocessTranscriptionError.invalidJSON(error.localizedDescription)
        }

        var segments: [TranscriptSegment] = []
        var allWords: [TranscriptWord] = []

        for rawSeg in decoded.segments ?? [] {
            let cleanText = rawSeg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let segStart = max(0.0, rawSeg.start)
            let segEnd = max(segStart, rawSeg.end)

            var segWords: [TranscriptWord] = []
            if let rawWords = rawSeg.words, !rawWords.isEmpty {
                for rw in rawWords {
                    let token = rw.word.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { continue }
                    let wStart = max(0.0, rw.start)
                    let wEnd = max(wStart, rw.end)
                    segWords.append(
                        TranscriptWord(
                            word: token,
                            start: wStart,
                            end: wEnd,
                            confidence: rw.probability ?? rw.confidence
                        )
                    )
                }
            } else if !cleanText.isEmpty {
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
            let interpolated = interpolateWords(text: topText, start: 0.0, end: 0.0)
            segments.append(TranscriptSegment(text: topText, start: 0.0, end: 0.0, words: interpolated))
            allWords = interpolated
        }

        let fullText: String
        if !segments.isEmpty {
            fullText = segments.map(\.text).joined(separator: " ")
        } else {
            fullText = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        return TranscriptResult(
            backend: .mlxWhisper,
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
