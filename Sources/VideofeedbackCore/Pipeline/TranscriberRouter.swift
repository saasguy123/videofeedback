import Foundation

public final class TranscriberRouter: TranscriptionEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var _preferredBackend: STTBackend
    private let engines: [STTBackend: any TranscriptionEngine]

    public var backend: STTBackend {
        lock.lock()
        defer { lock.unlock() }
        return _preferredBackend
    }

    public init(
        preferredBackend: STTBackend = .fluidAudioParakeet,
        fluidAudio: FluidAudioTranscriber = FluidAudioTranscriber(),
        mlxWhisper: MlxWhisperTranscriber = MlxWhisperTranscriber(),
        spokenly: SpokenlyTranscriber = SpokenlyTranscriber()
    ) {
        self._preferredBackend = preferredBackend
        self.engines = [
            .fluidAudioParakeet: fluidAudio,
            .mlxWhisper: mlxWhisper,
            .spokenlyCLI: spokenly,
        ]
    }

    /// Dependency-injection initializer for testing custom/mock STT engine sets.
    public init(
        preferredBackend: STTBackend,
        engines: [STTBackend: any TranscriptionEngine]
    ) {
        self._preferredBackend = preferredBackend
        self.engines = engines
    }

    public func updatePreferredBackend(_ backend: STTBackend) {
        lock.lock()
        _preferredBackend = backend
        lock.unlock()
    }

    public func availabilityStatus() async -> [STTBackend: Bool] {
        let fluidEngine = engines[.fluidAudioParakeet]
        let mlxEngine = engines[.mlxWhisper]
        let spokenlyEngine = engines[.spokenlyCLI]

        async let fluidReady = fluidEngine?.isAvailable() ?? false
        async let mlxReady = mlxEngine?.isAvailable() ?? false
        async let spokenlyReady = spokenlyEngine?.isAvailable() ?? false

        return await [
            .fluidAudioParakeet: fluidReady,
            .mlxWhisper: mlxReady,
            .spokenlyCLI: spokenlyReady,
        ]
    }

    public func isAvailable() async -> Bool {
        let status = await availabilityStatus()
        return status.values.contains(true)
    }

    public func preload() async {
        let preferred = backend
        if let engine = engines[preferred], await engine.isAvailable() {
            await engine.preload()
            return
        }
        // If preferred isn't locally available, warm Parakeet if present locally as primary fallback
        if preferred != .fluidAudioParakeet,
           let fluid = engines[.fluidAudioParakeet],
           await fluid.isAvailable()
        {
            await fluid.preload()
        }
    }

    public func transcribe(wavURL: URL) async throws -> TranscriptResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let preferred = backend
        let fallbackOrder = orderedBackends(startingWith: preferred)

        var failures: [String] = []

        for candidate in fallbackOrder {
            guard let engine = engines[candidate] else {
                failures.append("\(candidate.rawValue): not configured")
                continue
            }

            guard await engine.isAvailable() else {
                failures.append("\(candidate.rawValue): unavailable")
                continue
            }

            do {
                var result = try await engine.transcribe(wavURL: wavURL)
                if candidate != preferred && result.note == nil {
                    result.note = "Used \(candidate.displayName) fallback (preferred \(preferred.rawValue) unavailable or failed)."
                }
                return result
            } catch {
                failures.append("\(candidate.rawValue): \(error.localizedDescription)")
            }
        }

        // Graceful degradation: never crash Stop if all local STT engines fail or are absent
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
        let reason = failures.isEmpty ? "no local STT backend configured" : failures.joined(separator: "; ")
        return TranscriptResult(
            backend: preferred,
            modelName: "none",
            fullText: "",
            segments: [],
            words: [],
            processingTimeMs: max(0, elapsedMs),
            note: "Local transcription skipped (\(reason)). Video, frames, and contact sheets were saved."
        )
    }

    private func orderedBackends(startingWith preferred: STTBackend) -> [STTBackend] {
        let canonical: [STTBackend] = [.fluidAudioParakeet, .mlxWhisper, .spokenlyCLI]
        var order: [STTBackend] = [preferred]
        for candidate in canonical where !order.contains(candidate) {
            order.append(candidate)
        }
        return order
    }
}
