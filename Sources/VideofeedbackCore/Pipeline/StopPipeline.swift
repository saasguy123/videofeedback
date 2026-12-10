import Foundation

public final class StopPipeline: StopPipelineProtocol, @unchecked Sendable {
    public let transcriber: any TranscriptionEngine
    public let framePruner: FramePruner
    public let contactSheetBuilder: ContactSheetBuilder
    public let timelineFuser: TimelineFuser

    public init(
        transcriber: any TranscriptionEngine = TranscriberRouter(),
        framePruner: FramePruner = FramePruner(),
        contactSheetBuilder: ContactSheetBuilder = ContactSheetBuilder(),
        timelineFuser: TimelineFuser = TimelineFuser()
    ) {
        self.transcriber = transcriber
        self.framePruner = framePruner
        self.contactSheetBuilder = contactSheetBuilder
        self.timelineFuser = timelineFuser
    }

    public func preloadTranscriber() async {
        await transcriber.preload()
    }

    public func finalize(
        recording: RecordingResult,
        settings: AppSettings
    ) async throws -> ReviewDocument {
        let startTime = CFAbsoluteTimeGetCurrent()
        let sessionDir = recording.sessionDirectory
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        if let router = transcriber as? TranscriberRouter {
            router.updatePreferredBackend(settings.sttBackend)
        }

        // Run visual pruning + full-res frames/ + 4x3 montages/ IN PARALLEL with local STT!
        let stills = recording.capturedStills
        let maxFrames = settings.maxPrunedFrames
        let totalDuration = recording.durationSeconds
        let pruner = self.framePruner
        let sheetBuilder = self.contactSheetBuilder

        async let visualOutput: (frames: [PersistedFrame], montageURLs: [URL]) = Task.detached(
            priority: .userInitiated
        ) {
            let pruned = pruner.prune(
                stills: stills,
                maxFrames: maxFrames,
                totalDuration: totalDuration
            )
            return try sheetBuilder.writeFramesAndMontages(
                stills: pruned,
                sessionDirectory: sessionDir
            )
        }.value

        async let transcriptOutput: TranscriptResult = runTranscriptionAndDeleteTempWav(
            tempWavURL: recording.tempWavURL,
            preferredBackend: settings.sttBackend
        )

        // Await transcription first (never throws; guarantees temp WAV deletion in defer even if visuals fail)
        let transcript = await transcriptOutput
        let (frames, montageURLs) = try await visualOutput

        let timeline = timelineFuser.fuse(
            frames: frames,
            transcript: transcript,
            contextEvents: recording.contextEvents
        )

        let framesDirURL = sessionDir.appendingPathComponent("frames", isDirectory: true)
        let montagesDirURL = sessionDir.appendingPathComponent("montages", isDirectory: true)
        let transcriptURL = sessionDir.appendingPathComponent("transcript.txt")
        let reviewJSONURL = sessionDir.appendingPathComponent("review.json")
        let reportMarkdownURL = sessionDir.appendingPathComponent("report.md")
        let clipboardTextURL = sessionDir.appendingPathComponent("clipboard.txt")

        let filePaths = SessionFilePaths(
            folder: sessionDir.path,
            video: recording.videoURL.path,
            framesDir: framesDirURL.path,
            montagesDir: montagesDirURL.path,
            montages: montageURLs.map(\.path),
            transcript: transcriptURL.path,
            reviewJSON: reviewJSONURL.path,
            reportMarkdown: reportMarkdownURL.path,
            clipboardText: clipboardTextURL.path
        )

        let targetApp = recording.selection.window?.appName
            ?? timeline.compactMap(\.activeApp).first
            ?? frames.compactMap(\.appName).first
        let targetWindowTitle = recording.selection.window?.title
            ?? timeline.compactMap(\.windowTitle).first
            ?? frames.compactMap(\.windowTitle).first

        let finalizeDurationMs = max(
            1,
            Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
        )

        let metadata = SessionMetadata(
            sessionID: sessionDir.lastPathComponent,
            createdAt: Date(),
            durationSeconds: recording.durationSeconds,
            captureMode: recording.selection.mode,
            focusWindowOnly: recording.selection.focusWindowOnly,
            targetApp: targetApp,
            targetWindowTitle: targetWindowTitle,
            systemAudioEnabled: recording.selection.captureSystemAudio,
            accessibilityEnabled: recording.accessibilityEnabled,
            sttBackend: transcript.backend,
            sttModel: transcript.modelName,
            rawStillsCaptured: recording.capturedStills.count,
            keptFramesCount: frames.count,
            montageCount: montageURLs.count,
            finalizeDurationMs: finalizeDurationMs
        )

        let document = ReviewDocument(
            schemaVersion: 1,
            metadata: metadata,
            files: filePaths,
            frames: frames,
            timeline: timeline,
            contextEvents: recording.contextEvents,
            transcript: transcript
        )

        let transcriptText = timelineFuser.renderTranscriptText(transcript)
        let reportMarkdown = timelineFuser.renderReportMarkdown(document: document)
        let clipboardText = timelineFuser.renderClipboardText(document: document)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let reviewJSONData = try encoder.encode(document)

        try transcriptText.write(to: transcriptURL, atomically: true, encoding: .utf8)
        try reviewJSONData.write(to: reviewJSONURL, options: [.atomic])
        try reportMarkdown.write(to: reportMarkdownURL, atomically: true, encoding: .utf8)
        try clipboardText.write(to: clipboardTextURL, atomically: true, encoding: .utf8)

        return document
    }

    private func runTranscriptionAndDeleteTempWav(
        tempWavURL: URL?,
        preferredBackend: STTBackend
    ) async -> TranscriptResult {
        defer {
            if let wavURL = tempWavURL {
                try? FileManager.default.removeItem(at: wavURL)
            }
        }

        guard let wavURL = tempWavURL, FileManager.default.fileExists(atPath: wavURL.path) else {
            return TranscriptResult(
                backend: preferredBackend,
                modelName: "none",
                fullText: "",
                segments: [],
                words: [],
                processingTimeMs: 0,
                note: "Microphone audio was disabled or no WAV file was recorded."
            )
        }

        do {
            return try await transcriber.transcribe(wavURL: wavURL)
        } catch {
            return TranscriptResult(
                backend: transcriber.backend,
                modelName: "none",
                fullText: "",
                segments: [],
                words: [],
                processingTimeMs: 0,
                note: "Transcription skipped due to error: \(error.localizedDescription)"
            )
        }
    }
}
