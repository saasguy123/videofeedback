import FluidAudio
import Foundation

public final class FluidAudioTranscriber: TranscriptionEngine, @unchecked Sendable {
    public let modelsDirectory: URL?
    public let modelName: String = "parakeet-tdt-0.6b-v3"
    private let state: ManagerActor
    private let cleaner: HallucinationCleaner

    public var backend: STTBackend { .fluidAudioParakeet }

    public init(modelsDirectory: URL? = nil) {
        self.modelsDirectory = modelsDirectory
        self.state = ManagerActor(customDirectory: modelsDirectory)
        self.cleaner = HallucinationCleaner()
    }

    public func isAvailable() async -> Bool {
        Self.resolveLocalModelsDirectory(customDirectory: modelsDirectory) != nil
    }

    public func preload() async {
        guard Self.resolveLocalModelsDirectory(customDirectory: modelsDirectory) != nil else {
            return
        }
        _ = try? await state.getOrLoadManager(allowDownload: false)
    }

    public func transcribe(wavURL: URL) async throws -> TranscriptResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        // Pre-check WAV audio duration and energy so silent/tiny clips finish instantly
        // without triggering ASRError.invalidAudioData
        if let metrics = HallucinationCleaner.audioMetrics(for: wavURL) {
            if metrics.duration < 0.3 || metrics.peakWindowRMS < 0.003 {
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
                return TranscriptResult(
                    backend: .fluidAudioParakeet,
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

        let manager = try await state.getOrLoadManager(allowDownload: true)
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let asrResult = try await manager.transcribe(wavURL, decoderState: &decoderState)

        let rawWords: [TranscriptWord]
        if let tokenTimings = asrResult.tokenTimings, !tokenTimings.isEmpty {
            let wordTimings = buildWordTimings(from: tokenTimings)
            rawWords = wordTimings.compactMap { wt -> TranscriptWord? in
                let trimmed = wt.word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return TranscriptWord(
                    word: trimmed,
                    start: max(0.0, wt.startTime),
                    end: max(wt.startTime, wt.endTime)
                )
            }
        } else {
            let fallbackText = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if fallbackText.isEmpty {
                rawWords = []
            } else {
                rawWords = Self.interpolateWords(
                    text: fallbackText,
                    start: 0.0,
                    end: max(asrResult.duration, 0.1)
                )
            }
        }

        let initialSegments: [TranscriptSegment]
        if !rawWords.isEmpty {
            initialSegments = HallucinationCleaner.buildSentenceSegments(from: rawWords)
        } else {
            let fallbackText = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
            initialSegments = fallbackText.isEmpty
                ? []
                : [TranscriptSegment(text: fallbackText, start: 0.0, end: max(asrResult.duration, 0.0), words: [])]
        }

        let (cleanedSegments, cleanedWords) = cleaner.clean(
            segments: initialSegments,
            words: rawWords,
            wavURL: wavURL
        )

        let fullText = cleanedSegments.map(\.text).joined(separator: " ")
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())

        return TranscriptResult(
            backend: .fluidAudioParakeet,
            modelName: modelName,
            fullText: fullText,
            segments: cleanedSegments,
            words: cleanedWords,
            processingTimeMs: max(0, elapsedMs),
            note: cleanedSegments.isEmpty ? "No speech detected after silence filtering." : nil
        )
    }

    // MARK: - Local Model Directory Resolution

    public static func candidateLocalDirectories(customDirectory: URL? = nil) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)

        var dirs: [URL] = []
        if let customDirectory {
            dirs.append(customDirectory)
        }
        dirs.append(appSupport.appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3", isDirectory: true))
        dirs.append(appSupport.appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3-coreml", isDirectory: true))
        dirs.append(appSupport.appendingPathComponent("Spokenly/Models/parakeet-tdt-0.6b-v3-coreml", isDirectory: true))
        dirs.append(AsrModels.defaultCacheDirectory(for: .v3))
        return dirs
    }

    public static func resolveLocalModelsDirectory(customDirectory: URL? = nil) -> URL? {
        for candidate in candidateLocalDirectories(customDirectory: customDirectory) {
            if hasLocalParakeetV3Files(at: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func hasLocalParakeetV3Files(at directory: URL) -> Bool {
        let fm = FileManager.default
        let resolved = directory.resolvingSymlinksInPath()
        let requiredFiles = [
            "Preprocessor.mlmodelc",
            "Encoder.mlmodelc",
            "Decoder.mlmodelc",
            "JointDecisionv3.mlmodelc",
            "parakeet_vocab.json",
        ]
        let directMatch = requiredFiles.allSatisfy { name in
            fm.fileExists(atPath: resolved.appendingPathComponent(name).path)
        }
        if directMatch {
            return true
        }
        return AsrModels.modelsExist(at: directory, version: .v3)
    }

    private static func interpolateWords(text: String, start: TimeInterval, end: TimeInterval) -> [TranscriptWord] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let totalChars = max(1, tokens.reduce(0) { $0 + $1.count })
        let span = max(0.0, end - start)
        var cursor = start
        var words: [TranscriptWord] = []
        words.reserveCapacity(tokens.count)

        for (index, token) in tokens.enumerated() {
            let isLast = index == tokens.count - 1
            let dur = span * (Double(token.count) / Double(totalChars))
            let wordEnd = isLast ? end : (cursor + dur)
            words.append(TranscriptWord(word: token, start: cursor, end: max(wordEnd, cursor)))
            cursor = wordEnd
        }
        return words
    }

    // MARK: - Warm Manager Actor

    private actor ManagerActor {
        private let customDirectory: URL?
        private var cachedManager: AsrManager?
        private var inFlightLoad: Task<AsrManager, Error>?

        init(customDirectory: URL?) {
            self.customDirectory = customDirectory
        }

        func getOrLoadManager(allowDownload: Bool) async throws -> AsrManager {
            if let cachedManager {
                return cachedManager
            }
            if let inFlightLoad {
                return try await inFlightLoad.value
            }

            let customDir = self.customDirectory
            let task = Task<AsrManager, Error> {
                let models: AsrModels
                if let localDir = FluidAudioTranscriber.resolveLocalModelsDirectory(customDirectory: customDir) {
                    let resolvedDir = localDir.resolvingSymlinksInPath()
                    models = try await Task.detached(priority: .userInitiated) {
                        try AsrModels.loadLocal(from: resolvedDir, version: .v3)
                    }.value
                } else if allowDownload {
                    models = try await AsrModels.downloadAndLoad(version: .v3)
                } else {
                    throw ASRError.modelLoadFailed
                }
                return AsrManager(config: .default, models: models)
            }

            inFlightLoad = task
            do {
                let manager = try await task.value
                cachedManager = manager
                inFlightLoad = nil
                return manager
            } catch {
                inFlightLoad = nil
                throw error
            }
        }
    }
}
