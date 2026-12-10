@preconcurrency import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

public enum ScreenCaptureError: Error, LocalizedError, Sendable {
    case alreadyRecording
    case notRecording
    case noDisplayAvailable
    case windowNotFound(UInt32)
    case invalidCaptureArea
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A screen recording session is already in progress."
        case .notRecording:
            return "No active screen recording session."
        case .noDisplayAvailable:
            return "No active display was found to capture."
        case .windowNotFound(let id):
            return "Target window (\(id)) could not be found on screen."
        case .invalidCaptureArea:
            return "Selected capture area is empty or outside display bounds."
        case .permissionDenied:
            return "Screen Recording permission is required to capture the screen."
        }
    }
}

/// Native macOS ScreenCaptureKit recording engine supporting Full Display, Window (region-following
/// with popups or focused single-window isolation), and Area capture modes with simultaneous live
/// 16 kHz mono WAV recording, H.264/AAC MP4 writing, pause/resume stitching, and in-RAM still sampling.
public final class ScreenCaptureEngine: ScreenCaptureEngineProtocol, @unchecked Sendable {
    private static let maxOutputWidth: CGFloat = 3840
    private static let maxOutputHeight: CGFloat = 2160

    private final class StreamOutputProxy: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        weak var owner: ScreenCaptureEngine?

        init(owner: ScreenCaptureEngine) {
            self.owner = owner
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            owner?.handleSampleBuffer(sampleBuffer, type: type)
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            owner?.handleStreamStopped(error: error)
        }
    }

    private final class ActiveSession: @unchecked Sendable {
        let selection: CaptureSelection
        let sessionDirectory: URL
        let videoURL: URL
        let wavURL: URL?
        let stream: SCStream
        let streamProxy: StreamOutputProxy
        let writer: MP4SegmentWriter
        let sampler: LiveStillSampler
        let onStillCaptured: (@Sendable (Int) -> Void)?
        let displayFrame: CGRect
        let outputWidth: Int
        let outputHeight: Int
        let includeMic: Bool
        let includeSystemAudio: Bool

        var streamConfiguration: SCStreamConfiguration
        var currentCaptureRect: CGRect
        var isPaused: Bool = false
        var lastPixelBuffer: CVPixelBuffer?
        var lastFrameHostTime: CFAbsoluteTime = 0
        var windowTrackingTask: Task<Void, Never>?
        var settleWatchdogTask: Task<Void, Never>?

        init(
            selection: CaptureSelection,
            sessionDirectory: URL,
            videoURL: URL,
            wavURL: URL?,
            stream: SCStream,
            streamProxy: StreamOutputProxy,
            streamConfiguration: SCStreamConfiguration,
            writer: MP4SegmentWriter,
            sampler: LiveStillSampler,
            onStillCaptured: (@Sendable (Int) -> Void)?,
            displayFrame: CGRect,
            currentCaptureRect: CGRect,
            outputWidth: Int,
            outputHeight: Int,
            includeMic: Bool,
            includeSystemAudio: Bool
        ) {
            self.selection = selection
            self.sessionDirectory = sessionDirectory
            self.videoURL = videoURL
            self.wavURL = wavURL
            self.stream = stream
            self.streamProxy = streamProxy
            self.streamConfiguration = streamConfiguration
            self.writer = writer
            self.sampler = sampler
            self.onStillCaptured = onStillCaptured
            self.displayFrame = displayFrame
            self.currentCaptureRect = currentCaptureRect
            self.outputWidth = outputWidth
            self.outputHeight = outputHeight
            self.includeMic = includeMic
            self.includeSystemAudio = includeSystemAudio
        }
    }

    public let audioManager: AudioCaptureManager
    public let windowTracker: WindowTracker
    private let contextTracker: ContextTracker

    private let lock = NSLock()
    private let videoSampleQueue = DispatchQueue(label: "com.videofeedback.capture.video", qos: .userInteractive)
    private let audioSampleQueue = DispatchQueue(label: "com.videofeedback.capture.audio", qos: .userInteractive)

    private var activeSession: ActiveSession?

    public init(
        audioManager: AudioCaptureManager = AudioCaptureManager(),
        windowTracker: WindowTracker = WindowTracker(),
        contextTracker: ContextTracker = ContextTracker()
    ) {
        self.audioManager = audioManager
        self.windowTracker = windowTracker
        self.contextTracker = contextTracker
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func listDisplays() async throws -> [DisplayTarget] {
        try await windowTracker.listDisplays()
    }

    public func listWindows(excludingPID: Int32) async throws -> [WindowTarget] {
        try await windowTracker.listWindows(excludingPID: excludingPID)
    }

    public func startRecording(
        selection: CaptureSelection,
        sessionDirectory: URL,
        settings: AppSettings,
        onStillCaptured: (@Sendable (Int) -> Void)?
    ) async throws {
        if hasActiveSessionSync() {
            throw ScreenCaptureError.alreadyRecording
        }

        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let scaleByDisplay = await MainActor.run { () -> [UInt32: CGFloat] in
            var map: [UInt32: CGFloat] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[num.uint32Value] = screen.backingScaleFactor
                }
            }
            return map
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }

        let resolved = try Self.resolveCaptureGeometry(
            selection: selection,
            content: content,
            ownApps: ownApps,
            scaleByDisplay: scaleByDisplay,
            windowTracker: windowTracker
        )

        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.queueDepth = 6
        config.width = resolved.pixelWidth
        config.height = resolved.pixelHeight
        config.scalesToFit = true
        if let sourceRect = resolved.sourceRect {
            config.sourceRect = sourceRect
        }
        config.capturesAudio = selection.captureSystemAudio
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let videoURL = sessionDirectory.appendingPathComponent("recording.mp4")
        let wavURL = sessionDirectory.appendingPathComponent("mic_16k_mono.wav")

        let wantsMic = selection.captureMicrophone
        let wantsSysAudio = selection.captureSystemAudio
        let writer = try MP4SegmentWriter(
            outputURL: videoURL,
            width: resolved.pixelWidth,
            height: resolved.pixelHeight,
            includeAudio: wantsMic || wantsSysAudio,
            includeSystemAudio: wantsMic && wantsSysAudio
        )

        let sampler = LiveStillSampler(settleDelayMs: settings.settleDelayMs)
        let proxy = StreamOutputProxy(owner: self)
        let stream = SCStream(filter: resolved.filter, configuration: config, delegate: proxy)

        try stream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: videoSampleQueue)
        if wantsSysAudio {
            try stream.addStreamOutput(proxy, type: .audio, sampleHandlerQueue: audioSampleQueue)
        }

        // Start microphone recording (streams 16 kHz mono WAV + 48 kHz stereo CMSampleBuffers to MP4)
        // Gate WAV/MP4 writes on `writer.hasStartedSession` so WAV t=0.0 aligns 1:1 with frame 1.
        var actualWavURL: URL?
        if wantsMic {
            do {
                try audioManager.startRecording(
                    wavURL: wavURL,
                    deviceID: selection.microphoneDeviceID,
                    shouldCapture: { [weak writer] in
                        writer?.hasStartedSession ?? false
                    },
                    onSampleBuffer: { [weak writer] sampleBuffer in
                        writer?.appendAudioSampleBuffer(sampleBuffer)
                    },
                    onLevel: { _ in }
                )
                actualWavURL = wavURL
            } catch {
                // If microphone hardware is unavailable, proceed gracefully with video-only capture
                actualWavURL = nil
            }
        }

        let session = ActiveSession(
            selection: selection,
            sessionDirectory: sessionDirectory,
            videoURL: videoURL,
            wavURL: actualWavURL,
            stream: stream,
            streamProxy: proxy,
            streamConfiguration: config,
            writer: writer,
            sampler: sampler,
            onStillCaptured: onStillCaptured,
            displayFrame: resolved.displayFrame,
            currentCaptureRect: resolved.captureRect,
            outputWidth: resolved.pixelWidth,
            outputHeight: resolved.pixelHeight,
            includeMic: actualWavURL != nil,
            includeSystemAudio: wantsSysAudio
        )

        setActiveSessionSync(session)

        // Start context tracker (clicks, scrolls, app switches, optional AX metadata)
        contextTracker.start(
            captureRectProvider: { [weak self] in
                self?.currentCaptureRectSync() ?? .zero
            },
            timelineSecondsProvider: { [weak writer] in
                writer?.recordedDurationSeconds ?? 0
            },
            onActivity: { [weak self] event in
                self?.handleContextActivity(event)
            }
        )

        do {
            try await stream.startCapture()
        } catch {
            _ = audioManager.stopRecording()
            _ = contextTracker.stop()
            writer.cancelAndDelete()
            if let actualWavURL {
                try? FileManager.default.removeItem(at: actualWavURL)
            }
            clearActiveSessionSync()
            throw error
        }

        // Start ~10 Hz window-bounds tracking task for Window-region capture (follows drag & resize)
        if selection.mode == .window, let targetWindowID = selection.window?.windowID {
            let followRegion = !selection.focusWindowOnly
            let trackingTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runWindowTrackingLoop(windowID: targetWindowID, updateStreamSourceRect: followRegion)
            }
            setWindowTrackingTaskSync(trackingTask, on: session)
        }

        // Start lightweight settle watchdog so static screens still flush pending settle captures promptly
        let watchdogTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runSettleWatchdogLoop(settleDelaySeconds: sampler.settleDelaySeconds)
        }
        setSettleWatchdogTaskSync(watchdogTask, on: session)
    }

    public func pauseRecording() async throws {
        try pauseSync()
    }

    public func resumeRecording() async throws {
        try resumeSync()
    }

    public func stopRecording() async throws -> RecordingResult {
        guard let session = takeActiveSessionSync() else {
            throw ScreenCaptureError.notRecording
        }

        session.windowTrackingTask?.cancel()
        session.settleWatchdogTask?.cancel()

        try? await session.stream.stopCapture()

        let wavURL = audioManager.stopRecording()
        let events = contextTracker.stop()

        let duration = session.writer.recordedDurationSeconds
        let finalCaptureRect = session.currentCaptureRect
        let finalContext = contextTracker.currentContextSnapshot(
            captureRect: finalCaptureRect,
            timestamp: duration
        )

        let lastPB = clearAndReturnLastPixelBufferSync(from: session)
        let stills = session.sampler.finalizeAndCollect(
            finalPixelBuffer: lastPB,
            timestamp: duration,
            context: finalContext
        )

        let finalVideoURL = try await session.writer.finish()

        return RecordingResult(
            sessionDirectory: session.sessionDirectory,
            videoURL: finalVideoURL,
            tempWavURL: wavURL ?? session.wavURL,
            durationSeconds: duration,
            selection: session.selection,
            capturedStills: stills,
            contextEvents: events,
            accessibilityEnabled: ContextTracker.isAccessibilityTrusted(prompt: false)
        )
    }

    public func discardRecording() async {
        guard let session = takeActiveSessionSync() else { return }

        session.windowTrackingTask?.cancel()
        session.settleWatchdogTask?.cancel()

        try? await session.stream.stopCapture()

        let wavURL = audioManager.stopRecording()
        _ = contextTracker.stop()
        _ = clearAndReturnLastPixelBufferSync(from: session)

        session.writer.cancelAndDelete()

        if let wav = wavURL ?? session.wavURL {
            try? FileManager.default.removeItem(at: wav)
        }
        try? FileManager.default.removeItem(at: session.sessionDirectory)
    }

    // MARK: - Stream & Activity Callbacks

    private func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard let session = currentActiveSessionSync() else { return }

        switch type {
        case .screen:
            guard Self.isCompleteScreenFrame(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }

            let (paused, captureRect) = lock.withLock { () -> (Bool, CGRect) in
                (session.isPaused, session.currentCaptureRect)
            }
            guard !paused else { return }

            session.writer.appendVideoSampleBuffer(sampleBuffer)

            lock.withLock {
                session.lastPixelBuffer = pixelBuffer
                session.lastFrameHostTime = CFAbsoluteTimeGetCurrent()
            }

            let timestamp = session.writer.recordedDurationSeconds
            let context = contextTracker.currentContextSnapshot(captureRect: captureRect, timestamp: timestamp)
            if session.sampler.processFrame(pixelBuffer, timestamp: timestamp, context: context) {
                session.onStillCaptured?(session.sampler.capturedCount)
            }

        case .audio:
            guard !isSessionPausedSync(session) else { return }
            if session.includeMic && session.includeSystemAudio {
                session.writer.appendSystemAudioSampleBuffer(sampleBuffer)
            } else if session.includeSystemAudio {
                session.writer.appendAudioSampleBuffer(sampleBuffer)
            }

        default:
            break
        }
    }

    private func handleContextActivity(_ event: ContextEvent) {
        guard let session = currentActiveSessionSync() else { return }
        guard !isSessionPausedSync(session) else { return }
        session.sampler.noteInteraction(kind: event.kind, timestamp: event.timestamp, event: event)
    }

    private func handleStreamStopped(error: any Error) {
        // Stream may be stopped externally by macOS Stop Sharing UI; keep session state safe for stopRecording()
        _ = error
    }

    // MARK: - Background Tracking & Settle Watchdog

    private func runWindowTrackingLoop(windowID: UInt32, updateStreamSourceRect: Bool) async {
        var lastAppliedRect: CGRect = .zero

        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100)) // ~10 Hz
            guard !Task.isCancelled, let session = currentActiveSessionSync() else { break }

            guard let latestFrame = windowTracker.currentFrame(forWindowID: windowID)?.cgRect else {
                continue
            }

            let movedOrResized = abs(latestFrame.origin.x - lastAppliedRect.origin.x) >= 1.0
                || abs(latestFrame.origin.y - lastAppliedRect.origin.y) >= 1.0
                || abs(latestFrame.width - lastAppliedRect.width) >= 1.0
                || abs(latestFrame.height - lastAppliedRect.height) >= 1.0

            guard movedOrResized else { continue }
            lastAppliedRect = latestFrame

            if updateStreamSourceRect {
                let clamped = latestFrame.intersection(session.displayFrame)
                guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { continue }

                let localRect = CGRect(
                    x: clamped.minX - session.displayFrame.minX,
                    y: clamped.minY - session.displayFrame.minY,
                    width: clamped.width,
                    height: clamped.height
                )

                let updatedConfig = updateCaptureRectAndBuildConfigSync(
                    session: session,
                    newCaptureRect: clamped,
                    newSourceRect: localRect
                )

                try? await session.stream.updateConfiguration(updatedConfig)
            } else {
                updateCaptureRectSync(session: session, newCaptureRect: latestFrame)
            }
        }
    }

    /// Because ScreenCaptureKit only emits frames when screen pixels change, re-feed the most recent
    /// frame if a settle-wait capture is pending and the screen has gone completely static.
    private func runSettleWatchdogLoop(settleDelaySeconds: TimeInterval) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let session = currentActiveSessionSync() else { break }
            guard session.sampler.hasPendingCapture else { continue }

            let snapshot: (pixelBuffer: CVPixelBuffer, captureRect: CGRect, idleElapsed: TimeInterval)? = lock.withLock {
                guard !session.isPaused, let pb = session.lastPixelBuffer else { return nil }
                let elapsed = CFAbsoluteTimeGetCurrent() - session.lastFrameHostTime
                return (pb, session.currentCaptureRect, elapsed)
            }

            guard let snapshot, snapshot.idleElapsed >= settleDelaySeconds else { continue }

            let timestamp = session.writer.recordedDurationSeconds
            let context = contextTracker.currentContextSnapshot(captureRect: snapshot.captureRect, timestamp: timestamp)
            if session.sampler.processFrame(snapshot.pixelBuffer, timestamp: timestamp, context: context) {
                session.onStillCaptured?(session.sampler.capturedCount)
            }
        }
    }

    // MARK: - Geometry Resolution

    private struct ResolvedGeometry {
        let filter: SCContentFilter
        let sourceRect: CGRect?
        let displayFrame: CGRect
        let captureRect: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static func resolveCaptureGeometry(
        selection: CaptureSelection,
        content: SCShareableContent,
        ownApps: [SCRunningApplication],
        scaleByDisplay: [UInt32: CGFloat],
        windowTracker: WindowTracker
    ) throws -> ResolvedGeometry {
        switch selection.mode {
        case .fullDisplay:
            let display = findDisplay(
                preferredID: selection.displayID,
                intersecting: nil,
                in: content.displays
            )
            guard let display else { throw ScreenCaptureError.noDisplayAvailable }
            let scale = scaleByDisplay[display.displayID] ?? 2.0
            let (pw, ph) = computeEvenPixelSize(points: display.frame.size, scale: scale)
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            return ResolvedGeometry(
                filter: filter,
                sourceRect: nil,
                displayFrame: display.frame,
                captureRect: display.frame,
                pixelWidth: pw,
                pixelHeight: ph
            )

        case .window:
            guard let targetWindow = selection.window else {
                throw ScreenCaptureError.windowNotFound(0)
            }
            let scWindow = content.windows.first { $0.windowID == targetWindow.windowID }

            if selection.focusWindowOnly {
                guard let scWindow else {
                    throw ScreenCaptureError.windowNotFound(targetWindow.windowID)
                }
                let display = findDisplay(
                    preferredID: targetWindow.displayID ?? selection.displayID,
                    intersecting: scWindow.frame,
                    in: content.displays
                )
                let scale = display.flatMap { scaleByDisplay[$0.displayID] } ?? 2.0
                let (pw, ph) = computeEvenPixelSize(points: scWindow.frame.size, scale: scale)
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                return ResolvedGeometry(
                    filter: filter,
                    sourceRect: nil,
                    displayFrame: display?.frame ?? scWindow.frame,
                    captureRect: scWindow.frame,
                    pixelWidth: pw,
                    pixelHeight: ph
                )
            } else {
                // Default Window-region mode: capture display region matching the window (so popups/menus appear)
                let liveFrame = windowTracker.currentFrame(forWindowID: targetWindow.windowID)?.cgRect
                    ?? scWindow?.frame
                    ?? targetWindow.frame.cgRect
                guard let display = findDisplay(
                    preferredID: targetWindow.displayID ?? selection.displayID,
                    intersecting: liveFrame,
                    in: content.displays
                ) else {
                    throw ScreenCaptureError.noDisplayAvailable
                }

                let clamped = liveFrame.intersection(display.frame)
                guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
                    throw ScreenCaptureError.invalidCaptureArea
                }

                let localRect = CGRect(
                    x: clamped.minX - display.frame.minX,
                    y: clamped.minY - display.frame.minY,
                    width: clamped.width,
                    height: clamped.height
                )
                let scale = scaleByDisplay[display.displayID] ?? 2.0
                let (pw, ph) = computeEvenPixelSize(points: clamped.size, scale: scale)
                let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

                return ResolvedGeometry(
                    filter: filter,
                    sourceRect: localRect,
                    displayFrame: display.frame,
                    captureRect: clamped,
                    pixelWidth: pw,
                    pixelHeight: ph
                )
            }

        case .area:
            let requestedRect = selection.areaRect?.cgRect
            guard let display = findDisplay(
                preferredID: selection.displayID,
                intersecting: requestedRect,
                in: content.displays
            ) else {
                throw ScreenCaptureError.noDisplayAvailable
            }

            let globalArea = requestedRect ?? display.frame
            let clamped = globalArea.intersection(display.frame)
            guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
                throw ScreenCaptureError.invalidCaptureArea
            }

            let localRect = CGRect(
                x: clamped.minX - display.frame.minX,
                y: clamped.minY - display.frame.minY,
                width: clamped.width,
                height: clamped.height
            )
            let scale = scaleByDisplay[display.displayID] ?? 2.0
            let (pw, ph) = computeEvenPixelSize(points: clamped.size, scale: scale)
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

            return ResolvedGeometry(
                filter: filter,
                sourceRect: localRect,
                displayFrame: display.frame,
                captureRect: clamped,
                pixelWidth: pw,
                pixelHeight: ph
            )
        }
    }

    private static func findDisplay(
        preferredID: UInt32?,
        intersecting rect: CGRect?,
        in displays: [SCDisplay]
    ) -> SCDisplay? {
        if let rect, !rect.isNull, rect.width > 0, rect.height > 0 {
            var bestDisplay: SCDisplay?
            var bestArea: CGFloat = 0
            for d in displays {
                let inter = d.frame.intersection(rect)
                if !inter.isNull {
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        bestDisplay = d
                    }
                }
            }
            if let bestDisplay { return bestDisplay }
        }

        if let preferredID, let exact = displays.first(where: { $0.displayID == preferredID }) {
            return exact
        }

        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private static func computeEvenPixelSize(points: CGSize, scale: CGFloat) -> (Int, Int) {
        var rawW = max(2.0, points.width * max(1.0, scale))
        var rawH = max(2.0, points.height * max(1.0, scale))

        let scaleCap = min(maxOutputWidth / rawW, maxOutputHeight / rawH, 1.0)
        rawW *= scaleCap
        rawH *= scaleCap

        let evenW = max(2, Int(rawW.rounded()) & ~1)
        let evenH = max(2, Int(rawH.rounded()) & ~1)
        return (evenW, evenH)
    }

    private static func isCompleteScreenFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let rawStatus = first[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return false
        }
        return status == .complete
    }

    // MARK: - Synchronous Lock Helpers (Swift 6 Async-Safe)

    private func hasActiveSessionSync() -> Bool {
        lock.withLock { activeSession != nil }
    }

    private func setActiveSessionSync(_ session: ActiveSession) {
        lock.withLock { activeSession = session }
    }

    private func clearActiveSessionSync() {
        lock.withLock { activeSession = nil }
    }

    private func currentActiveSessionSync() -> ActiveSession? {
        lock.withLock { activeSession }
    }

    private func takeActiveSessionSync() -> ActiveSession? {
        lock.withLock {
            let s = activeSession
            activeSession = nil
            return s
        }
    }

    private func currentCaptureRectSync() -> CGRect {
        lock.withLock { activeSession?.currentCaptureRect ?? .zero }
    }

    private func isSessionPausedSync(_ session: ActiveSession) -> Bool {
        lock.withLock { session.isPaused }
    }

    private func pauseSync() throws {
        try lock.withLock {
            guard let session = activeSession else {
                throw ScreenCaptureError.notRecording
            }
            guard !session.isPaused else { return }
            session.isPaused = true
            contextTracker.setPaused(true)
            session.writer.pause()
            audioManager.setPaused(true)
        }
    }

    private func resumeSync() throws {
        try lock.withLock {
            guard let session = activeSession else {
                throw ScreenCaptureError.notRecording
            }
            guard session.isPaused else { return }
            audioManager.setPaused(false)
            session.writer.resume()
            contextTracker.setPaused(false)
            session.isPaused = false
        }
    }

    private func setWindowTrackingTaskSync(_ task: Task<Void, Never>, on session: ActiveSession) {
        lock.withLock { session.windowTrackingTask = task }
    }

    private func setSettleWatchdogTaskSync(_ task: Task<Void, Never>, on session: ActiveSession) {
        lock.withLock { session.settleWatchdogTask = task }
    }

    private func updateCaptureRectSync(session: ActiveSession, newCaptureRect: CGRect) {
        lock.withLock { session.currentCaptureRect = newCaptureRect }
    }

    private func updateCaptureRectAndBuildConfigSync(
        session: ActiveSession,
        newCaptureRect: CGRect,
        newSourceRect: CGRect
    ) -> SCStreamConfiguration {
        lock.withLock {
            session.currentCaptureRect = newCaptureRect
            let cfg = SCStreamConfiguration()
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.showsCursor = true
            cfg.queueDepth = 6
            cfg.width = session.outputWidth
            cfg.height = session.outputHeight
            cfg.scalesToFit = true
            cfg.sourceRect = newSourceRect
            cfg.capturesAudio = session.includeSystemAudio
            cfg.sampleRate = 48_000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
            session.streamConfiguration = cfg
            return cfg
        }
    }

    private func clearAndReturnLastPixelBufferSync(from session: ActiveSession) -> CVPixelBuffer? {
        lock.withLock {
            let pb = session.lastPixelBuffer
            session.lastPixelBuffer = nil
            return pb
        }
    }
}
