import AppKit
import AVFoundation
import Combine
import Foundation
import VideofeedbackCore

enum LauncherTab: String, CaseIterable, Identifiable {
    case record
    case recordings
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .record: return "Record"
        case .recordings: return "Recordings"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .record: return "record.circle"
        case .recordings: return "film.stack"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct ToastBanner: Equatable, Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String?
    let folderPath: String?
    let isError: Bool

    init(title: String, subtitle: String? = nil, folderPath: String? = nil, isError: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.folderPath = folderPath
        self.isError = isError
    }
}

@MainActor
final class AppController: ObservableObject {
    // MARK: - Core Dependencies

    let settingsStore: SettingsStore
    let engine: ScreenCaptureEngine
    let transcriber: TranscriberRouter
    let stopPipeline: StopPipeline
    private(set) var sessionStore: SessionStore
    let hotKeyManager: GlobalHotKeyManager

    // MARK: - Published UI State

    @Published var settings: AppSettings
    @Published var activeTab: LauncherTab = .record
    @Published var phase: RecordingPhase = .idle

    @Published var captureMode: CaptureMode = .fullDisplay
    @Published var displays: [DisplayTarget] = []
    @Published var selectedDisplayID: UInt32?
    @Published var selectedWindow: WindowTarget?
    @Published var focusWindowOnly: Bool
    @Published var selectedAreaRect: CaptureRect?
    @Published var selectedAreaDisplayID: UInt32?

    @Published var microphones: [AudioInputDevice] = []
    @Published var selectedMicrophoneID: String?
    @Published var isMicrophoneEnabled: Bool = true
    @Published var captureSystemAudio: Bool
    @Published var micLevel: Float = 0.0

    @Published var elapsedSeconds: TimeInterval = 0
    @Published var capturedStillsCount: Int = 0
    @Published var sessions: [SessionSummary] = []
    @Published var sttAvailability: [STTBackend: Bool] = [:]

    @Published var hasScreenPermission: Bool = false
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false

    @Published var copiedSessionID: String?
    @Published var toast: ToastBanner?
    @Published var errorMessage: String?
    @Published var isLauncherVisible: Bool = false
    @Published var isRecordingShortcut: Bool = false
    @Published private(set) var isStartingRecording: Bool = false

    // MARK: - Callbacks wired by AppDelegate / PanelCoordinator

    var onShowLauncher: (() -> Void)?
    var onActivateLauncherForInput: (() -> Void)?
    var onHideLauncher: (() -> Void)?
    var onShowRecordingPill: ((UInt32?) -> Void)?
    var onHideRecordingPill: (() -> Void)?
    var onShowCountdown: ((UInt32?) -> Void)?
    var onHideCountdown: (() -> Void)?
    var onShowToast: ((ToastBanner) -> Void)?
    var onHideToast: (() -> Void)?
    var onPhaseChanged: ((RecordingPhase) -> Void)?

    // MARK: - Private Runtime State

    private let ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    private var lastExternalApp: NSRunningApplication?
    private var appActivationObserver: NSObjectProtocol?

    private var windowPicker: WindowPickerOverlayController?
    private var areaPicker: AreaPickerOverlayController?

    private var isMicMonitoringActive: Bool = false
    private var elapsedTimer: Timer?
    private var accumulatedRecordedSeconds: TimeInterval = 0
    private var activeSegmentStartDate: Date?
    private var countdownTask: Task<Void, Never>?
    private var countdownEscapeMonitor: Any?
    private var toastDismissTask: Task<Void, Never>?
    private var copiedResetTask: Task<Void, Never>?
    private var dailyCleanupTimer: Timer?
    private var shortcutCaptureMonitor: Any?

    // MARK: - Init

    init() {
        let store = SettingsStore()
        let loaded = store.load()

        self.settingsStore = store
        self.settings = loaded
        self.focusWindowOnly = loaded.focusWindowOnly
        self.captureSystemAudio = loaded.captureSystemAudio

        self.engine = ScreenCaptureEngine()
        let router = TranscriberRouter(preferredBackend: loaded.sttBackend)
        self.transcriber = router
        self.stopPipeline = StopPipeline(transcriber: router)

        let customRoot = loaded.recordingsDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.sessionStore = SessionStore(rootDirectory: customRoot)
        self.hotKeyManager = GlobalHotKeyManager()

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID {
            self.lastExternalApp = frontmost
        }
    }

    // MARK: - Lifecycle

    func bootstrap() {
        startTrackingFrontmostApp()
        registerGlobalShortcut()
        refreshPermissions()
        refreshMicrophones()
        refreshSessions()

        // Run retention cleanup immediately on launch and schedule daily automatic cleanup.
        runRetentionCleanup()
        scheduleDailyCleanup()

        // Warm-preload local STT backend + query displays and backend availability in background.
        Task { [weak self] in
            guard let self else { return }
            await self.refreshDisplays()
            await self.refreshSTTAvailability()
            await self.stopPipeline.preloadTranscriber()
        }
    }

    func shutdown() {
        stopMicMonitoring()
        stopShortcutRecording()
        cancelCountdownInternal()
        windowPicker?.cancel()
        areaPicker?.cancel()
        hotKeyManager.unregister()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        dailyCleanupTimer?.invalidate()
        dailyCleanupTimer = nil
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivationObserver = nil
        }
    }

    // MARK: - Launcher Visibility & Live Mic Meter

    func toggleLauncher() {
        if isLauncherVisible {
            hideLauncher()
        } else {
            showLauncher(tab: nil)
        }
    }

    func showLauncher(tab: LauncherTab? = nil) {
        if let tab {
            activeTab = tab
        }
        isLauncherVisible = true
        refreshPermissions()
        refreshMicrophones()
        refreshSessions()
        Task { [weak self] in
            await self?.refreshDisplays()
            await self?.refreshSTTAvailability()
        }
        onShowLauncher?()
        updateMicMonitoringState()
    }

    func hideLauncher() {
        stopShortcutRecording()
        isLauncherVisible = false
        stopMicMonitoring()
        onHideLauncher?()
    }

    func updateMicMonitoringState() {
        let shouldMonitor = isLauncherVisible
            && phase == .idle
            && isMicrophoneEnabled
            && hasMicPermission

        if shouldMonitor {
            startMicMonitoring()
        } else {
            stopMicMonitoring()
        }
    }

    private func startMicMonitoring() {
        stopMicMonitoring()
        do {
            try engine.audioManager.startMonitoring(deviceID: selectedMicrophoneID) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.isMicMonitoringActive else { return }
                    let clamped = min(max(level, 0.0), 1.0)
                    // Fast attack, smooth decay for responsive natural VU meter feel.
                    if clamped > self.micLevel {
                        self.micLevel = self.micLevel * 0.3 + clamped * 0.7
                    } else {
                        self.micLevel = self.micLevel * 0.72 + clamped * 0.28
                    }
                }
            }
            isMicMonitoringActive = true
        } catch {
            isMicMonitoringActive = false
            micLevel = 0
        }
    }

    private func stopMicMonitoring() {
        if isMicMonitoringActive {
            engine.audioManager.stopMonitoring()
            isMicMonitoringActive = false
        }
        micLevel = 0
    }

    // MARK: - Frontmost App Tracking (Focus Restoration)

    private func startTrackingFrontmostApp() {
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            Task { @MainActor [weak self] in
                guard let self, let pid, pid != self.ownPID,
                      let app = NSRunningApplication(processIdentifier: pid) else { return }
                self.lastExternalApp = app
            }
        }
    }

    // MARK: - Global Hotkey

    var formattedShortcut: String {
        ShortcutFormatter.format(
            keyCode: settings.globalShortcutKeyCode,
            modifiers: settings.globalShortcutModifiers
        )
    }

    func registerGlobalShortcut() {
        hotKeyManager.register(
            keyCode: settings.globalShortcutKeyCode,
            modifiers: settings.globalShortcutModifiers
        ) { [weak self] in
            self?.handleGlobalShortcutTriggered()
        }
    }

    func handleGlobalShortcutTriggered() {
        switch phase {
        case .recording, .paused:
            stopRecording()
        case .countdown:
            cancelCountdown()
        case .selectingWindow:
            windowPicker?.cancel()
        case .selectingArea:
            areaPicker?.cancel()
        case .finalizing:
            break
        case .idle:
            guard !isStartingRecording else { return }
            refreshPermissions()
            if hasScreenPermission && isCurrentSelectionReady {
                startRecordingFlow()
            } else {
                showLauncher(tab: .record)
            }
        }
    }

    func startShortcutRecording() {
        stopShortcutRecording()
        hotKeyManager.unregisterPrimary()
        // Activate Videofeedback & make launcher key so local keyDown monitor captures
        // the shortcut and Esc reliably even when another app was previously active.
        NSApplication.shared.activate()
        onActivateLauncherForInput?()
        isRecordingShortcut = true
        shortcutCaptureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = ShortcutFormatter.carbonModifiers(from: event.modifierFlags)
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                if keyCode == 53 { // Esc cancels shortcut edit
                    self.stopShortcutRecording()
                    self.registerGlobalShortcut()
                    return true
                }
                guard modifiers != 0 else {
                    return true // Require at least one modifier key
                }
                self.settings.globalShortcutKeyCode = UInt32(keyCode)
                self.settings.globalShortcutModifiers = modifiers
                self.persistSettings()
                self.stopShortcutRecording()
                self.registerGlobalShortcut()
                return true
            }
            return consumed ? nil : event
        }
    }

    func stopShortcutRecording() {
        if let monitor = shortcutCaptureMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutCaptureMonitor = nil
        }
        isRecordingShortcut = false
    }

    func resetGlobalShortcutToDefault() {
        stopShortcutRecording()
        settings.globalShortcutKeyCode = ShortcutFormatter.defaultKeyCode
        settings.globalShortcutModifiers = ShortcutFormatter.defaultModifiers
        persistSettings()
        registerGlobalShortcut()
    }

    // MARK: - Capture Mode & Selection

    var isCurrentSelectionReady: Bool {
        switch captureMode {
        case .fullDisplay:
            return true
        case .window:
            return selectedWindow != nil
        case .area:
            return selectedAreaRect != nil
        }
    }

    func selectCaptureMode(_ mode: CaptureMode) {
        captureMode = mode
        errorMessage = nil

        switch mode {
        case .fullDisplay:
            break
        case .window:
            if selectedWindow == nil {
                beginWindowSelection()
            }
        case .area:
            if selectedAreaRect == nil {
                beginAreaSelection()
            }
        }
    }

    func beginWindowSelection() {
        guard phase == .idle else { return }
        captureMode = .window
        errorMessage = nil
        setPhase(.selectingWindow)
        hideLauncher()

        let picker = WindowPickerOverlayController(windowTracker: engine.windowTracker)
        self.windowPicker = picker
        picker.begin(
            onSelect: { [weak self] target in
                guard let self else { return }
                self.selectedWindow = target
                self.windowPicker = nil
                self.setPhase(.idle)
                self.showLauncher(tab: .record)
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.windowPicker = nil
                self.setPhase(.idle)
                self.showLauncher(tab: .record)
            }
        )
    }

    func beginAreaSelection() {
        guard phase == .idle else { return }
        captureMode = .area
        errorMessage = nil
        setPhase(.selectingArea)
        hideLauncher()

        let picker = AreaPickerOverlayController()
        self.areaPicker = picker
        picker.begin(
            onSelect: { [weak self] rect, displayID in
                guard let self else { return }
                self.selectedAreaRect = rect
                self.selectedAreaDisplayID = displayID
                self.areaPicker = nil
                self.setPhase(.idle)
                self.showLauncher(tab: .record)
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.areaPicker = nil
                self.setPhase(.idle)
                self.showLauncher(tab: .record)
            }
        )
    }

    // MARK: - Audio & Settings Mutations

    func toggleMicrophone() {
        isMicrophoneEnabled.toggle()
        if isMicrophoneEnabled && !hasMicPermission {
            requestMicrophonePermission()
        } else {
            updateMicMonitoringState()
        }
    }

    func selectMicrophone(_ deviceID: String?) {
        selectedMicrophoneID = deviceID
        updateMicMonitoringState()
    }

    func setSystemAudioEnabled(_ enabled: Bool) {
        captureSystemAudio = enabled
        settings.captureSystemAudio = enabled
        persistSettings()
    }

    func setFocusWindowOnly(_ enabled: Bool) {
        focusWindowOnly = enabled
        settings.focusWindowOnly = enabled
        persistSettings()
    }

    func setCountdown(_ duration: CountdownDuration) {
        settings.countdown = duration
        persistSettings()
    }

    func setRetentionDays(_ days: Int) {
        settings.retentionDays = max(0, min(days, 365))
        persistSettings()
        runRetentionCleanup()
    }

    func setSTTBackend(_ backend: STTBackend) {
        settings.sttBackend = backend
        persistSettings()
        transcriber.updatePreferredBackend(backend)
        Task { [weak self] in
            await self?.refreshSTTAvailability()
            await self?.stopPipeline.preloadTranscriber()
        }
    }

    private func persistSettings() {
        settingsStore.save(settings)
    }

    // MARK: - Recording Flow (Countdown -> Focus Restore -> Frame 1)

    func startRecordingFlow() {
        guard phase == .idle && !isStartingRecording else { return }
        errorMessage = nil
        refreshPermissions()

        guard hasScreenPermission else {
            _ = ScreenCaptureEngine.requestScreenRecordingPermission()
            refreshPermissions()
            errorMessage = "Screen Recording permission is required. Enable Videofeedback in System Settings."
            showLauncher(tab: .record)
            return
        }

        if captureMode == .window && selectedWindow == nil {
            beginWindowSelection()
            return
        }
        if captureMode == .area && selectedAreaRect == nil {
            beginAreaSelection()
            return
        }

        // Resolve target app BEFORE hiding launcher so focus returns to it right before frame 1.
        let liveFrontmostExternal: NSRunningApplication?
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID {
            liveFrontmostExternal = frontmost
        } else {
            liveFrontmostExternal = nil
        }
        let fallbackExternal = liveFrontmostExternal ?? lastExternalApp

        let targetApp: NSRunningApplication?
        if captureMode == .window, let win = selectedWindow {
            targetApp = NSRunningApplication(processIdentifier: win.pid) ?? fallbackExternal
        } else {
            targetApp = fallbackExternal
        }

        let targetDisplayID = resolvedTargetDisplayID()
        isStartingRecording = true

        Task { [weak self] in
            guard let self else { return }
            defer { self.isStartingRecording = false }

            // Request microphone access cleanly if enabled and undetermined.
            if self.isMicrophoneEnabled && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                self.hasMicPermission = granted
            }

            self.stopMicMonitoring()
            self.hideLauncher()

            let seconds = self.settings.countdown.rawValue
            if seconds > 0 {
                let completed = await self.runCountdown(seconds: seconds, displayID: targetDisplayID)
                guard completed else {
                    self.setPhase(.idle)
                    self.showLauncher(tab: .record)
                    return
                }
            }

            // Restore focus to the user's target app right before frame 1 begins.
            await self.restoreFocus(to: targetApp)

            await self.beginEngineCapture(displayID: targetDisplayID)
        }
    }

    private func restoreFocus(to targetApp: NSRunningApplication?) async {
        guard let targetApp, !targetApp.isTerminated else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.processIdentifier {
            return
        }

        // Cooperative activation handoff (macOS 14+, zero deprecation warnings).
        NSApplication.shared.yieldActivation(to: targetApp)
        _ = targetApp.activate()
        try? await Task.sleep(for: .milliseconds(60))

        // If Videofeedback was not the active app (e.g., global hotkey triggered while App A
        // was frontmost targeting App B's window), ask LaunchServices to activate App B.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != targetApp.processIdentifier,
           let bundleURL = targetApp.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
            try? await Task.sleep(for: .milliseconds(80))
        } else {
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    func cancelCountdown() {
        cancelCountdownInternal()
        setPhase(.idle)
        showLauncher(tab: .record)
    }

    private func runCountdown(seconds: Int, displayID: UInt32?) async -> Bool {
        cancelCountdownInternal()
        setPhase(.countdown(remaining: seconds))
        onShowCountdown?(displayID)

        // Register a temporary Carbon global Esc hotkey (works even while another app is active,
        // without requiring Accessibility permissions or disturbing the primary global shortcut).
        hotKeyManager.registerEscapeCancelHandler { [weak self] in
            self?.cancelCountdown()
        }

        countdownEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated {
                    self?.cancelCountdown()
                }
                return nil
            }
            return event
        }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            for remaining in stride(from: seconds, through: 1, by: -1) {
                if Task.isCancelled { return }
                self.setPhase(.countdown(remaining: remaining))
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }
        countdownTask = task
        await task.value

        let wasCancelled = task.isCancelled
        cleanupCountdownUI()
        return !wasCancelled
    }

    private func cancelCountdownInternal() {
        countdownTask?.cancel()
        countdownTask = nil
        cleanupCountdownUI()
    }

    private func cleanupCountdownUI() {
        hotKeyManager.unregisterEscapeCancelHandler()
        if let monitor = countdownEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            countdownEscapeMonitor = nil
        }
        onHideCountdown?()
    }

    private func beginEngineCapture(displayID: UInt32?) async {
        // Refresh tracked window coordinates right before starting in case it moved since picking.
        var activeWindow = selectedWindow
        if captureMode == .window, let win = activeWindow,
           let latestFrame = engine.windowTracker.currentFrame(forWindowID: win.windowID) {
            activeWindow?.frame = latestFrame
            selectedWindow = activeWindow
        }

        var createdSessionDir: URL?
        do {
            let sessionDir = try sessionStore.createSessionDirectory(date: Date())
            createdSessionDir = sessionDir
            let selection = CaptureSelection(
                mode: captureMode,
                displayID: displayID,
                window: activeWindow,
                focusWindowOnly: focusWindowOnly,
                areaRect: selectedAreaRect,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: isMicrophoneEnabled && hasMicPermission,
                microphoneDeviceID: selectedMicrophoneID
            )

            capturedStillsCount = 0
            elapsedSeconds = 0
            accumulatedRecordedSeconds = 0

            try await engine.startRecording(
                selection: selection,
                sessionDirectory: sessionDir,
                settings: settings
            ) { [weak self] count in
                Task { @MainActor [weak self] in
                    self?.capturedStillsCount = count
                }
            }

            activeSegmentStartDate = Date()
            setPhase(.recording)
            startElapsedTimer()
            onShowRecordingPill?(displayID)
        } catch {
            if let createdSessionDir {
                try? FileManager.default.removeItem(at: createdSessionDir)
                refreshSessions()
            }
            setPhase(.idle)
            errorMessage = "Could not start recording: \(error.localizedDescription)"
            showLauncher(tab: .record)
        }
    }

    // MARK: - Pause / Resume / Stop / Discard

    func togglePauseResume() {
        switch phase {
        case .recording:
            pauseRecording()
        case .paused:
            resumeRecording()
        default:
            break
        }
    }

    func pauseRecording() {
        guard phase == .recording else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.engine.pauseRecording()
                if let start = self.activeSegmentStartDate {
                    self.accumulatedRecordedSeconds += Date().timeIntervalSince(start)
                    self.activeSegmentStartDate = nil
                }
                self.elapsedSeconds = self.accumulatedRecordedSeconds
                self.setPhase(.paused)
            } catch {
                self.showToast(ToastBanner(title: "Pause failed", subtitle: error.localizedDescription, isError: true))
            }
        }
    }

    func resumeRecording() {
        guard phase == .paused else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.engine.resumeRecording()
                self.activeSegmentStartDate = Date()
                self.setPhase(.recording)
            } catch {
                self.showToast(ToastBanner(title: "Resume failed", subtitle: error.localizedDescription, isError: true))
            }
        }
    }

    func stopRecording() {
        guard phase == .recording || phase == .paused else { return }
        stopElapsedTimer()
        setPhase(.finalizing)

        Task { [weak self] in
            guard let self else { return }
            do {
                let recording = try await self.engine.stopRecording()
                let document = try await self.stopPipeline.finalize(recording: recording, settings: self.settings)

                // Copy clipboard.txt straight to NSPasteboard — ZERO export screen!
                let clipboardURL = URL(fileURLWithPath: document.files.clipboardText)
                if let clipboardText = try? String(contentsOf: clipboardURL, encoding: .utf8),
                   !clipboardText.isEmpty {
                    Self.writeToClipboard(clipboardText)
                }

                self.refreshSessions()
                self.setPhase(.idle)
                self.onHideRecordingPill?()

                let frameCount = document.metadata.keptFramesCount
                let ms = document.metadata.finalizeDurationMs
                let frameWord = frameCount == 1 ? "frame" : "frames"
                self.showToast(
                    ToastBanner(
                        title: "Copied for AI",
                        subtitle: "\(frameCount) \(frameWord) · \(ms)ms",
                        folderPath: document.files.folder
                    )
                )
            } catch {
                self.setPhase(.idle)
                self.onHideRecordingPill?()
                self.errorMessage = "Finalizing failed: \(error.localizedDescription)"
                self.showToast(
                    ToastBanner(
                        title: "Recording failed",
                        subtitle: error.localizedDescription,
                        isError: true
                    )
                )
            }
        }
    }

    func discardRecording() {
        guard phase == .recording || phase == .paused else { return }
        stopElapsedTimer()
        Task { [weak self] in
            guard let self else { return }
            await self.engine.discardRecording()
            self.elapsedSeconds = 0
            self.accumulatedRecordedSeconds = 0
            self.activeSegmentStartDate = nil
            self.capturedStillsCount = 0
            self.setPhase(.idle)
            self.onHideRecordingPill?()
            self.showToast(ToastBanner(title: "Recording discarded"), duration: 2.0)
        }
    }

    // MARK: - Sessions & Clipboard

    func refreshSessions() {
        do {
            sessions = try sessionStore.listSessions()
        } catch {
            sessions = []
        }
    }

    func copyForAI(_ session: SessionSummary) {
        do {
            let text = try sessionStore.readClipboardText(for: session)
            Self.writeToClipboard(text)
            copiedSessionID = session.id
            copiedResetTask?.cancel()
            copiedResetTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                if self?.copiedSessionID == session.id {
                    self?.copiedSessionID = nil
                }
            }
            if !isLauncherVisible {
                showToast(ToastBanner(title: "Copied for AI", subtitle: session.targetApp ?? session.captureMode.displayName, folderPath: session.folderPath))
            }
        } catch {
            showToast(ToastBanner(title: "Could not copy", subtitle: error.localizedDescription, isError: true))
        }
    }

    func copyLatestForAI() {
        refreshSessions()
        guard let latest = sessions.first else {
            showToast(ToastBanner(title: "No recordings yet", isError: true), duration: 2.0)
            return
        }
        copyForAI(latest)
    }

    func openSessionFolder(_ session: SessionSummary) {
        openFolder(path: session.folderPath)
    }

    func openFolder(path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            openRecordingsRootFolder()
        }
    }

    func openRecordingsRootFolder() {
        let root = sessionStore.rootDirectory
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    func deleteSession(_ session: SessionSummary) {
        do {
            try sessionStore.deleteSession(session)
            refreshSessions()
        } catch {
            showToast(ToastBanner(title: "Delete failed", subtitle: error.localizedDescription, isError: true))
        }
    }

    private func runRetentionCleanup() {
        _ = try? sessionStore.cleanupExpiredSessions(retentionDays: settings.retentionDays, now: Date())
        refreshSessions()
    }

    private func scheduleDailyCleanup() {
        dailyCleanupTimer?.invalidate()
        dailyCleanupTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.runRetentionCleanup()
            }
        }
    }

    private static func writeToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - Devices, Displays, Permissions, STT Status

    func refreshDisplays() async {
        do {
            let found = try await engine.listDisplays()
            displays = found
            if let current = selectedDisplayID, found.contains(where: { $0.displayID == current }) {
                return
            }
            selectedDisplayID = found.first?.displayID
        } catch {
            // Fallback using NSScreen metadata if Screen Recording permission is not yet granted.
            let fallback: [DisplayTarget] = NSScreen.screens.enumerated().compactMap { index, screen in
                guard let id = ScreenCoordinateConverter.displayID(for: screen) else { return nil }
                let cgRect = ScreenCoordinateConverter.cgRect(fromAppKit: screen.frame)
                return DisplayTarget(
                    displayID: id,
                    name: screen.localizedName.isEmpty ? "Display \(index + 1)" : screen.localizedName,
                    frame: CaptureRect(cgRect),
                    scaleFactor: Double(screen.backingScaleFactor)
                )
            }
            displays = fallback
            if selectedDisplayID == nil {
                selectedDisplayID = fallback.first?.displayID
            }
        }
    }

    func refreshMicrophones() {
        let found = engine.audioManager.availableMicrophones()
        microphones = found
        if let selected = selectedMicrophoneID, found.contains(where: { $0.id == selected }) {
            return
        }
        selectedMicrophoneID = found.first(where: { $0.isDefault })?.id ?? found.first?.id
    }

    func refreshSTTAvailability() async {
        sttAvailability = await transcriber.availabilityStatus()
    }

    func refreshPermissions() {
        hasScreenPermission = ScreenCaptureEngine.hasScreenRecordingPermission()
        hasMicPermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        hasAccessibilityPermission = ContextTracker.isAccessibilityTrusted(prompt: false)
    }

    func requestScreenRecordingPermission() {
        _ = ScreenCaptureEngine.requestScreenRecordingPermission()
        refreshPermissions()
        if !hasScreenPermission {
            openSystemSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
    }

    func requestMicrophonePermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            hasMicPermission = true
            updateMicMonitoringState()
        case .notDetermined:
            Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self else { return }
                self.hasMicPermission = granted
                self.updateMicMonitoringState()
            }
        default:
            openSystemSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }

    func requestAccessibilityPermission() {
        let trusted = ContextTracker.isAccessibilityTrusted(prompt: true)
        hasAccessibilityPermission = trusted
        if !trusted {
            openSystemSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
    }

    func openSystemSettingsPane(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Helpers

    private func resolvedTargetDisplayID() -> UInt32? {
        switch captureMode {
        case .fullDisplay:
            return selectedDisplayID ?? displays.first?.displayID
        case .window:
            if let displayID = selectedWindow?.displayID {
                return displayID
            }
            if let frame = selectedWindow?.frame.cgRect {
                let appKit = ScreenCoordinateConverter.appKitRect(fromCG: frame)
                return ScreenCoordinateConverter.displayID(containingAppKitRect: appKit)
            }
            return selectedDisplayID ?? displays.first?.displayID
        case .area:
            return selectedAreaDisplayID ?? selectedDisplayID ?? displays.first?.displayID
        }
    }

    private func setPhase(_ newPhase: RecordingPhase) {
        phase = newPhase
        onPhaseChanged?(newPhase)
    }

    private func startElapsedTimer() {
        stopElapsedTimer()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording, let start = self.activeSegmentStartDate else { return }
                self.elapsedSeconds = self.accumulatedRecordedSeconds + Date().timeIntervalSince(start)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    func showToast(_ banner: ToastBanner, duration: TimeInterval = 4.5) {
        toast = banner
        onShowToast?(banner)
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.dismissToast()
        }
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        toast = nil
        onHideToast?()
    }
}
