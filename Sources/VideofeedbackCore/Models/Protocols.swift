import Foundation

public struct AudioInputDevice: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isDefault: Bool

    public init(id: String, name: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
    }
}

public protocol TranscriptionEngine: Sendable {
    var backend: STTBackend { get }
    func isAvailable() async -> Bool
    func preload() async
    func transcribe(wavURL: URL) async throws -> TranscriptResult
}

public protocol ScreenCaptureEngineProtocol: Sendable {
    func listDisplays() async throws -> [DisplayTarget]
    func listWindows(excludingPID: Int32) async throws -> [WindowTarget]
    func startRecording(
        selection: CaptureSelection,
        sessionDirectory: URL,
        settings: AppSettings,
        onStillCaptured: (@Sendable (Int) -> Void)?
    ) async throws
    func pauseRecording() async throws
    func resumeRecording() async throws
    func stopRecording() async throws -> RecordingResult
    func discardRecording() async
}

public protocol AudioLevelMonitoring: Sendable {
    func availableMicrophones() -> [AudioInputDevice]
    func startMonitoring(deviceID: String?, onLevel: @escaping @Sendable (Float) -> Void) throws
    func stopMonitoring()
}

public protocol StopPipelineProtocol: Sendable {
    func finalize(
        recording: RecordingResult,
        settings: AppSettings
    ) async throws -> ReviewDocument
}

public protocol SessionStoreProtocol: Sendable {
    var rootDirectory: URL { get }
    func createSessionDirectory(date: Date) throws -> URL
    func listSessions() throws -> [SessionSummary]
    func readClipboardText(for session: SessionSummary) throws -> String
    func deleteSession(_ session: SessionSummary) throws
    @discardableResult
    func cleanupExpiredSessions(retentionDays: Int, now: Date) throws -> Int
}
