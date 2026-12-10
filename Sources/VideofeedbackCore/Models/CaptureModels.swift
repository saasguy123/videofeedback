import Foundation
import CoreGraphics

// MARK: - Capture & App Configuration

public enum CaptureMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case fullDisplay
    case window
    case area

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fullDisplay: return "Display"
        case .window: return "Window"
        case .area: return "Area"
        }
    }
}

public enum CountdownDuration: Int, Codable, CaseIterable, Sendable, Identifiable {
    case off = 0
    case three = 3
    case five = 5

    public var id: Int { rawValue }

    public var label: String {
        rawValue == 0 ? "Off" : "\(rawValue)s"
    }
}

public enum STTBackend: String, Codable, CaseIterable, Sendable, Identifiable {
    case fluidAudioParakeet
    case mlxWhisper
    case spokenlyCLI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fluidAudioParakeet: return "Parakeet CoreML (Local, Fastest)"
        case .mlxWhisper: return "MLX Whisper (large-v3-turbo)"
        case .spokenlyCLI: return "Spokenly CLI (Local Daemon)"
        }
    }
}

public struct CaptureRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct WindowTarget: Codable, Equatable, Sendable, Identifiable {
    public var windowID: UInt32
    public var pid: Int32
    public var appName: String
    public var bundleIdentifier: String?
    public var title: String
    public var frame: CaptureRect
    public var displayID: UInt32?

    public var id: UInt32 { windowID }

    public init(
        windowID: UInt32,
        pid: Int32,
        appName: String,
        bundleIdentifier: String? = nil,
        title: String,
        frame: CaptureRect,
        displayID: UInt32? = nil
    ) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.frame = frame
        self.displayID = displayID
    }
}

public struct DisplayTarget: Codable, Equatable, Sendable, Identifiable {
    public var displayID: UInt32
    public var name: String
    public var frame: CaptureRect
    public var scaleFactor: Double

    public var id: UInt32 { displayID }

    public init(displayID: UInt32, name: String, frame: CaptureRect, scaleFactor: Double = 2.0) {
        self.displayID = displayID
        self.name = name
        self.frame = frame
        self.scaleFactor = scaleFactor
    }
}

public struct CaptureSelection: Equatable, Sendable {
    public var mode: CaptureMode
    public var displayID: UInt32?
    public var window: WindowTarget?
    /// When true in `.window` mode, isolate only that window via desktop-independent window capture.
    /// When false (default), capture the screen region matching the window (following moves) so popups/menus on top are captured too.
    public var focusWindowOnly: Bool
    public var areaRect: CaptureRect?
    public var captureSystemAudio: Bool
    public var captureMicrophone: Bool
    public var microphoneDeviceID: String?

    public init(
        mode: CaptureMode = .fullDisplay,
        displayID: UInt32? = nil,
        window: WindowTarget? = nil,
        focusWindowOnly: Bool = false,
        areaRect: CaptureRect? = nil,
        captureSystemAudio: Bool = false,
        captureMicrophone: Bool = true,
        microphoneDeviceID: String? = nil
    ) {
        self.mode = mode
        self.displayID = displayID
        self.window = window
        self.focusWindowOnly = focusWindowOnly
        self.areaRect = areaRect
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.microphoneDeviceID = microphoneDeviceID
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var countdown: CountdownDuration
    public var sttBackend: STTBackend
    public var captureSystemAudio: Bool
    public var focusWindowOnly: Bool
    public var retentionDays: Int
    public var maxPrunedFrames: Int
    public var settleDelayMs: Int
    public var globalShortcutKeyCode: UInt32
    public var globalShortcutModifiers: UInt32
    public var recordingsDirectoryPath: String?

    public init(
        countdown: CountdownDuration = .three,
        sttBackend: STTBackend = .fluidAudioParakeet,
        captureSystemAudio: Bool = false,
        focusWindowOnly: Bool = false,
        retentionDays: Int = 14,
        maxPrunedFrames: Int = 48,
        settleDelayMs: Int = 340,
        globalShortcutKeyCode: UInt32 = 15, // 'R'
        globalShortcutModifiers: UInt32 = 2304, // cmdKey (256) | optionKey (2048)
        recordingsDirectoryPath: String? = nil
    ) {
        self.countdown = countdown
        self.sttBackend = sttBackend
        self.captureSystemAudio = captureSystemAudio
        self.focusWindowOnly = focusWindowOnly
        self.retentionDays = retentionDays
        self.maxPrunedFrames = maxPrunedFrames
        self.settleDelayMs = settleDelayMs
        self.globalShortcutKeyCode = globalShortcutKeyCode
        self.globalShortcutModifiers = globalShortcutModifiers
        self.recordingsDirectoryPath = recordingsDirectoryPath
    }
}

public enum RecordingPhase: Equatable, Sendable {
    case idle
    case selectingWindow
    case selectingArea
    case countdown(remaining: Int)
    case recording
    case paused
    case finalizing
}

// MARK: - Live Context & Still Capture

public struct NormalizedPoint: Codable, Equatable, Sendable {
    /// 0.0 ... 1.0 relative to captured region width
    public var x: Double
    /// 0.0 ... 1.0 relative to captured region height (top-left origin)
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
    }
}

public struct ScreenPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum ContextEventKind: String, Codable, Sendable {
    case click
    case rightClick
    case scroll
    case keyPress
    case appSwitch
    case stillCaptured
}

public struct AccessibilityTargetInfo: Codable, Equatable, Sendable {
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var label: String?
    public var valuePreview: String?

    public init(
        role: String? = nil,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        valuePreview: String? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.valuePreview = valuePreview
    }

    public var displayName: String? {
        let parts = [label, title, role].compactMap { s -> String? in
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public struct ContextEvent: Codable, Equatable, Sendable {
    public var timestamp: TimeInterval
    public var kind: ContextEventKind
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?
    public var browserURL: String?
    public var cursorScreen: ScreenPoint?
    public var cursorNormalized: NormalizedPoint?
    public var clickedElement: AccessibilityTargetInfo?

    public init(
        timestamp: TimeInterval,
        kind: ContextEventKind,
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        cursorScreen: ScreenPoint? = nil,
        cursorNormalized: NormalizedPoint? = nil,
        clickedElement: AccessibilityTargetInfo? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.cursorScreen = cursorScreen
        self.cursorNormalized = cursorNormalized
        self.clickedElement = clickedElement
    }
}

public enum StillTrigger: String, Codable, Sendable {
    case initial
    case visualChange
    case clickSettled
    case scrollSettled
    case periodic
    case final
}

/// An in-RAM captured UI still recorded live during capture (never re-decoded from MP4).
public struct CapturedStill: Sendable {
    public var id: UUID
    /// Recording timeline seconds (excluding paused intervals).
    public var timestamp: TimeInterval
    public var trigger: StillTrigger
    public var width: Int
    public var height: Int
    /// Clean full-resolution JPEG/PNG encoded bytes held compactly in RAM so long sessions stay memory-safe.
    public var imageData: Data
    /// 64-bit difference hash (dHash) for fast deduplication & visual similarity checks.
    public var perceptualHash: UInt64
    /// Normalized visual difference score (0.0 ... 1.0) vs previous captured still.
    public var visualDiffScore: Double
    public var appName: String?
    public var windowTitle: String?
    public var browserURL: String?
    public var cursorNormalized: NormalizedPoint?
    public var clickedElement: AccessibilityTargetInfo?

    public init(
        id: UUID = UUID(),
        timestamp: TimeInterval,
        trigger: StillTrigger,
        width: Int,
        height: Int,
        imageData: Data,
        perceptualHash: UInt64,
        visualDiffScore: Double,
        appName: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        cursorNormalized: NormalizedPoint? = nil,
        clickedElement: AccessibilityTargetInfo? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.trigger = trigger
        self.width = width
        self.height = height
        self.imageData = imageData
        self.perceptualHash = perceptualHash
        self.visualDiffScore = visualDiffScore
        self.appName = appName
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.cursorNormalized = cursorNormalized
        self.clickedElement = clickedElement
    }
}

/// Output metadata for a pruned, persisted full-res still and its contact-sheet tile placement.
public struct PersistedFrame: Codable, Equatable, Sendable {
    /// 1-based global tile index across the session.
    public var tileNumber: Int
    /// 1-based montage sheet index (12 tiles per 4x3 sheet).
    public var montageIndex: Int
    /// 1-based position within that 4x3 sheet (1...12).
    public var positionInMontage: Int
    public var timestamp: TimeInterval
    public var timestampFormatted: String
    public var trigger: StillTrigger
    public var relativePath: String
    public var absolutePath: String
    public var montageRelativePath: String
    public var width: Int
    public var height: Int
    public var appName: String?
    public var windowTitle: String?
    public var browserURL: String?
    public var cursorNormalized: NormalizedPoint?
    public var clickedElement: AccessibilityTargetInfo?

    public init(
        tileNumber: Int,
        montageIndex: Int,
        positionInMontage: Int,
        timestamp: TimeInterval,
        timestampFormatted: String,
        trigger: StillTrigger,
        relativePath: String,
        absolutePath: String,
        montageRelativePath: String,
        width: Int,
        height: Int,
        appName: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        cursorNormalized: NormalizedPoint? = nil,
        clickedElement: AccessibilityTargetInfo? = nil
    ) {
        self.tileNumber = tileNumber
        self.montageIndex = montageIndex
        self.positionInMontage = positionInMontage
        self.timestamp = timestamp
        self.timestampFormatted = timestampFormatted
        self.trigger = trigger
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.montageRelativePath = montageRelativePath
        self.width = width
        self.height = height
        self.appName = appName
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.cursorNormalized = cursorNormalized
        self.clickedElement = clickedElement
    }
}

// MARK: - Transcription Models

public struct TranscriptWord: Codable, Equatable, Sendable {
    public var word: String
    public var start: TimeInterval
    public var end: TimeInterval
    public var confidence: Double?

    public init(word: String, start: TimeInterval, end: TimeInterval, confidence: Double? = nil) {
        self.word = word
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval
    public var words: [TranscriptWord]

    public init(text: String, start: TimeInterval, end: TimeInterval, words: [TranscriptWord] = []) {
        self.text = text
        self.start = start
        self.end = end
        self.words = words
    }
}

public struct TranscriptResult: Codable, Equatable, Sendable {
    public var backend: STTBackend
    public var modelName: String
    public var fullText: String
    public var segments: [TranscriptSegment]
    public var words: [TranscriptWord]
    public var processingTimeMs: Int
    public var note: String?

    public init(
        backend: STTBackend,
        modelName: String,
        fullText: String,
        segments: [TranscriptSegment],
        words: [TranscriptWord],
        processingTimeMs: Int,
        note: String? = nil
    ) {
        self.backend = backend
        self.modelName = modelName
        self.fullText = fullText
        self.segments = segments
        self.words = words
        self.processingTimeMs = processingTimeMs
        self.note = note
    }
}

// MARK: - Fused Timeline & Session Outputs

public struct FusedTimelineEntry: Codable, Equatable, Sendable {
    public var index: Int
    public var start: TimeInterval
    public var end: TimeInterval
    public var startFormatted: String
    public var endFormatted: String
    public var text: String
    public var tileStart: Int?
    public var tileEnd: Int?
    public var framePaths: [String]
    public var montagePaths: [String]
    public var activeApp: String?
    public var windowTitle: String?
    public var browserURL: String?
    public var cursorNormalized: NormalizedPoint?
    public var clickedElements: [String]
    public var words: [TranscriptWord]

    public init(
        index: Int,
        start: TimeInterval,
        end: TimeInterval,
        startFormatted: String,
        endFormatted: String,
        text: String,
        tileStart: Int? = nil,
        tileEnd: Int? = nil,
        framePaths: [String] = [],
        montagePaths: [String] = [],
        activeApp: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        cursorNormalized: NormalizedPoint? = nil,
        clickedElements: [String] = [],
        words: [TranscriptWord] = []
    ) {
        self.index = index
        self.start = start
        self.end = end
        self.startFormatted = startFormatted
        self.endFormatted = endFormatted
        self.text = text
        self.tileStart = tileStart
        self.tileEnd = tileEnd
        self.framePaths = framePaths
        self.montagePaths = montagePaths
        self.activeApp = activeApp
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.cursorNormalized = cursorNormalized
        self.clickedElements = clickedElements
        self.words = words
    }
}

public struct SessionMetadata: Codable, Equatable, Sendable {
    public var sessionID: String
    public var createdAt: Date
    public var durationSeconds: TimeInterval
    public var captureMode: CaptureMode
    public var focusWindowOnly: Bool
    public var targetApp: String?
    public var targetWindowTitle: String?
    public var systemAudioEnabled: Bool
    public var accessibilityEnabled: Bool
    public var sttBackend: STTBackend
    public var sttModel: String
    public var rawStillsCaptured: Int
    public var keptFramesCount: Int
    public var montageCount: Int
    public var finalizeDurationMs: Int

    public init(
        sessionID: String,
        createdAt: Date,
        durationSeconds: TimeInterval,
        captureMode: CaptureMode,
        focusWindowOnly: Bool,
        targetApp: String? = nil,
        targetWindowTitle: String? = nil,
        systemAudioEnabled: Bool,
        accessibilityEnabled: Bool,
        sttBackend: STTBackend,
        sttModel: String,
        rawStillsCaptured: Int,
        keptFramesCount: Int,
        montageCount: Int,
        finalizeDurationMs: Int
    ) {
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.captureMode = captureMode
        self.focusWindowOnly = focusWindowOnly
        self.targetApp = targetApp
        self.targetWindowTitle = targetWindowTitle
        self.systemAudioEnabled = systemAudioEnabled
        self.accessibilityEnabled = accessibilityEnabled
        self.sttBackend = sttBackend
        self.sttModel = sttModel
        self.rawStillsCaptured = rawStillsCaptured
        self.keptFramesCount = keptFramesCount
        self.montageCount = montageCount
        self.finalizeDurationMs = finalizeDurationMs
    }
}

public struct ReviewDocument: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var metadata: SessionMetadata
    public var files: SessionFilePaths
    public var frames: [PersistedFrame]
    public var timeline: [FusedTimelineEntry]
    public var contextEvents: [ContextEvent]
    public var transcript: TranscriptResult

    public init(
        schemaVersion: Int = 1,
        metadata: SessionMetadata,
        files: SessionFilePaths,
        frames: [PersistedFrame],
        timeline: [FusedTimelineEntry],
        contextEvents: [ContextEvent],
        transcript: TranscriptResult
    ) {
        self.schemaVersion = schemaVersion
        self.metadata = metadata
        self.files = files
        self.frames = frames
        self.timeline = timeline
        self.contextEvents = contextEvents
        self.transcript = transcript
    }
}

public struct SessionFilePaths: Codable, Equatable, Sendable {
    public var folder: String
    public var video: String
    public var framesDir: String
    public var montagesDir: String
    public var montages: [String]
    public var transcript: String
    public var reviewJSON: String
    public var reportMarkdown: String
    public var clipboardText: String

    public init(
        folder: String,
        video: String,
        framesDir: String,
        montagesDir: String,
        montages: [String],
        transcript: String,
        reviewJSON: String,
        reportMarkdown: String,
        clipboardText: String
    ) {
        self.folder = folder
        self.video = video
        self.framesDir = framesDir
        self.montagesDir = montagesDir
        self.montages = montages
        self.transcript = transcript
        self.reviewJSON = reviewJSON
        self.reportMarkdown = reportMarkdown
        self.clipboardText = clipboardText
    }
}

public struct RecordingResult: Sendable {
    public var sessionDirectory: URL
    public var videoURL: URL
    public var tempWavURL: URL?
    public var durationSeconds: TimeInterval
    public var selection: CaptureSelection
    public var capturedStills: [CapturedStill]
    public var contextEvents: [ContextEvent]
    public var accessibilityEnabled: Bool

    public init(
        sessionDirectory: URL,
        videoURL: URL,
        tempWavURL: URL?,
        durationSeconds: TimeInterval,
        selection: CaptureSelection,
        capturedStills: [CapturedStill],
        contextEvents: [ContextEvent],
        accessibilityEnabled: Bool
    ) {
        self.sessionDirectory = sessionDirectory
        self.videoURL = videoURL
        self.tempWavURL = tempWavURL
        self.durationSeconds = durationSeconds
        self.selection = selection
        self.capturedStills = capturedStills
        self.contextEvents = contextEvents
        self.accessibilityEnabled = accessibilityEnabled
    }
}

public struct SessionSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sessionID }
    public var sessionID: String
    public var folderPath: String
    public var createdAt: Date
    public var durationSeconds: TimeInterval
    public var captureMode: CaptureMode
    public var targetApp: String?
    public var frameCount: Int
    public var montageCount: Int
    public var transcriptPreview: String
    public var clipboardTextPath: String
    public var firstMontagePath: String?

    public init(
        sessionID: String,
        folderPath: String,
        createdAt: Date,
        durationSeconds: TimeInterval,
        captureMode: CaptureMode,
        targetApp: String? = nil,
        frameCount: Int,
        montageCount: Int,
        transcriptPreview: String,
        clipboardTextPath: String,
        firstMontagePath: String? = nil
    ) {
        self.sessionID = sessionID
        self.folderPath = folderPath
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.captureMode = captureMode
        self.targetApp = targetApp
        self.frameCount = frameCount
        self.montageCount = montageCount
        self.transcriptPreview = transcriptPreview
        self.clipboardTextPath = clipboardTextPath
        self.firstMontagePath = firstMontagePath
    }
}

// MARK: - Formatting Helpers

public enum TimeFormatter {
    public static func mmss(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func precise(_ seconds: TimeInterval) -> String {
        let clamped = max(0.0, seconds)
        let mins = Int(clamped) / 60
        let rem = clamped - Double(mins * 60)
        return String(format: "%02d:%04.1f", mins, rem)
    }
}
