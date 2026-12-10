import AppKit
import SwiftUI
import VideofeedbackCore

// MARK: - Floating Panel Coordinator (All Panels Invisible in Recordings)

@MainActor
final class PanelCoordinator {
    private let controller: AppController

    private var launcherPanel: FloatingPanel?
    private var hasPositionedLauncher: Bool = false
    private var recordingPillPanel: FloatingPanel?
    private var countdownPanel: FloatingPanel?
    private var toastPanel: FloatingPanel?

    init(controller: AppController) {
        self.controller = controller
    }

    func showLauncher() {
        let panel: FloatingPanel
        if let existing = launcherPanel {
            panel = existing
        } else {
            let newPanel = FloatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 376, height: 390),
                level: .floating,
                allowKeyFocus: true,
                isMovableByBackground: true
            )
            newPanel.setRootView(LauncherView(controller: controller))
            launcherPanel = newPanel
            panel = newPanel
        }

        if !hasPositionedLauncher {
            positionLauncherDefault(panel)
            hasPositionedLauncher = true
        }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func activateLauncherForInput() {
        launcherPanel?.makeKeyAndOrderFront(nil)
    }

    func hideLauncher() {
        launcherPanel?.orderOut(nil)
    }

    func showRecordingPill(displayID: UInt32?) {
        let panel: FloatingPanel
        if let existing = recordingPillPanel {
            panel = existing
        } else {
            let newPanel = FloatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 292, height: 44),
                level: .statusBar,
                allowKeyFocus: false,
                isMovableByBackground: true
            )
            newPanel.setRootView(RecordingPillView(controller: controller))
            recordingPillPanel = newPanel
            panel = newPanel
        }

        guard let targetScreen = resolveScreen(forDisplayID: displayID) else {
            panel.orderFrontRegardless()
            return
        }
        let visible = targetScreen.visibleFrame
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - 14
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        panel.orderFrontRegardless()
    }

    func hideRecordingPill() {
        recordingPillPanel?.orderOut(nil)
    }

    func showCountdown(displayID: UInt32?) {
        let panel: FloatingPanel
        if let existing = countdownPanel {
            panel = existing
        } else {
            let newPanel = FloatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 146, height: 146),
                level: .statusBar,
                allowKeyFocus: false,
                isMovableByBackground: false,
                ignoresMouseEvents: true
            )
            newPanel.setRootView(CountdownHUDView(controller: controller))
            countdownPanel = newPanel
            panel = newPanel
        }

        guard let targetScreen = resolveScreen(forDisplayID: displayID) else {
            panel.orderFrontRegardless()
            return
        }
        let frame = targetScreen.frame
        let origin = NSPoint(
            x: (frame.midX - panel.frame.width / 2).rounded(),
            y: (frame.midY - panel.frame.height / 2).rounded()
        )
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func hideCountdown() {
        countdownPanel?.orderOut(nil)
    }

    func showToast(_ banner: ToastBanner) {
        let panel: FloatingPanel
        if let existing = toastPanel {
            panel = existing
        } else {
            let newPanel = FloatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 52),
                level: .statusBar,
                allowKeyFocus: false,
                isMovableByBackground: false
            )
            toastPanel = newPanel
            panel = newPanel
        }

        panel.setRootView(
            ToastHUDView(
                banner: banner,
                onOpenFolder: { [weak self] in
                    if let path = banner.folderPath {
                        self?.controller.openFolder(path: path)
                    }
                },
                onOpenRecordings: { [weak self] in
                    self?.controller.showLauncher(tab: .recordings)
                },
                onDismiss: { [weak self] in
                    self?.controller.dismissToast()
                }
            )
        )

        if let screen = activeCursorScreen() {
            let visible = screen.visibleFrame
            panel.layoutIfNeeded()
            let size = panel.frame.size
            let origin = NSPoint(
                x: (visible.midX - size.width / 2).rounded(),
                y: (visible.maxY - size.height - 16).rounded()
            )
            panel.setFrameOrigin(origin)
        }
        panel.orderFrontRegardless()
    }

    func hideToast() {
        toastPanel?.orderOut(nil)
    }

    private func positionLauncherDefault(_ panel: FloatingPanel) {
        guard let screen = activeCursorScreen() else { return }
        let visible = screen.visibleFrame
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let x = visible.maxX - size.width - 20
        let y = visible.maxY - size.height - 16
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    private func resolveScreen(forDisplayID displayID: UInt32?) -> NSScreen? {
        if let displayID, let matched = ScreenCoordinateConverter.screen(forDisplayID: displayID) {
            return matched
        }
        return activeCursorScreen()
    }

    private func activeCursorScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}

// MARK: - AppDelegate & Menu Bar Status Item

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = AppController()
    private lazy var panels = PanelCoordinator(controller: controller)

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()
    private var pulseTimer: Timer?
    private var pulseBright: Bool = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        wireCallbacks()
        setupStatusBarItem()
        controller.bootstrap()

        // Surface the sleek floating launcher immediately on launch.
        controller.showLauncher(tab: .record)
    }

    func applicationWillTerminate(_ notification: Notification) {
        pulseTimer?.invalidate()
        pulseTimer = nil
        controller.shutdown()
    }

    private func wireCallbacks() {
        controller.onShowLauncher = { [weak self] in
            self?.panels.showLauncher()
        }
        controller.onActivateLauncherForInput = { [weak self] in
            self?.panels.activateLauncherForInput()
        }
        controller.onHideLauncher = { [weak self] in
            self?.panels.hideLauncher()
        }
        controller.onShowRecordingPill = { [weak self] displayID in
            self?.panels.showRecordingPill(displayID: displayID)
        }
        controller.onHideRecordingPill = { [weak self] in
            self?.panels.hideRecordingPill()
        }
        controller.onShowCountdown = { [weak self] displayID in
            self?.panels.showCountdown(displayID: displayID)
        }
        controller.onHideCountdown = { [weak self] in
            self?.panels.hideCountdown()
        }
        controller.onShowToast = { [weak self] banner in
            self?.panels.showToast(banner)
        }
        controller.onHideToast = { [weak self] in
            self?.panels.hideToast()
        }
        controller.onPhaseChanged = { [weak self] phase in
            self?.updateStatusIcon(for: phase)
        }
    }

    // MARK: - Menu Bar Tray

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusMenu.delegate = self
        item.menu = statusMenu
        statusItem = item
        updateStatusIcon(for: .idle)
    }

    private func updateStatusIcon(for phase: RecordingPhase) {
        pulseTimer?.invalidate()
        pulseTimer = nil

        guard let button = statusItem?.button else { return }

        switch phase {
        case .recording:
            pulseBright = true
            applyRecordingPulseIcon(bright: true)
            pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.controller.phase == .recording else { return }
                    self.pulseBright.toggle()
                    self.applyRecordingPulseIcon(bright: self.pulseBright)
                }
            }
        case .paused:
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
            let img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Videofeedback Paused")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
            button.alphaValue = 1.0
        case .finalizing:
            let img = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Videofeedback Finalizing")
            img?.isTemplate = true
            button.image = img
            button.alphaValue = 1.0
        default:
            let img = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Videofeedback")
            img?.isTemplate = true
            button.image = img
            button.alphaValue = 1.0
        }
    }

    private func applyRecordingPulseIcon(bright: Bool) {
        guard let button = statusItem?.button else { return }
        let color: NSColor = bright ? .systemRed : NSColor.systemRed.withAlphaComponent(0.45)
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Videofeedback Recording")?
            .withSymbolConfiguration(config)
        img?.isTemplate = false
        button.image = img
        button.alphaValue = 1.0
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let isRecordingOrPaused = controller.phase == .recording || controller.phase == .paused

        let launcherItem = NSMenuItem(
            title: controller.isLauncherVisible ? "Hide Launcher" : "Show Launcher",
            action: #selector(menuToggleLauncher),
            keyEquivalent: ""
        )
        launcherItem.target = self
        menu.addItem(launcherItem)

        let recordTitle: String
        switch controller.phase {
        case .recording, .paused:
            recordTitle = "Stop Recording (\(controller.formattedShortcut))"
        case .countdown:
            recordTitle = "Cancel Countdown"
        default:
            recordTitle = "Start Recording (\(controller.formattedShortcut))"
        }
        let recordItem = NSMenuItem(
            title: recordTitle,
            action: #selector(menuStartStopRecording),
            keyEquivalent: ""
        )
        recordItem.target = self
        recordItem.isEnabled = controller.phase != .finalizing
            && !(controller.phase == .idle && controller.isStartingRecording)
        menu.addItem(recordItem)

        if isRecordingOrPaused {
            let pauseItem = NSMenuItem(
                title: controller.phase == .paused ? "Resume Recording" : "Pause Recording",
                action: #selector(menuTogglePause),
                keyEquivalent: ""
            )
            pauseItem.target = self
            menu.addItem(pauseItem)

            let discardItem = NSMenuItem(
                title: "Discard Recording",
                action: #selector(menuDiscardRecording),
                keyEquivalent: ""
            )
            discardItem.target = self
            menu.addItem(discardItem)
        }

        menu.addItem(.separator())

        let copyLastItem = NSMenuItem(
            title: "Copy Last for AI",
            action: #selector(menuCopyLastForAI),
            keyEquivalent: ""
        )
        copyLastItem.target = self
        copyLastItem.isEnabled = !controller.sessions.isEmpty
        menu.addItem(copyLastItem)

        let openFolderItem = NSMenuItem(
            title: "Open Recordings Folder",
            action: #selector(menuOpenRecordingsFolder),
            keyEquivalent: ""
        )
        openFolderItem.target = self
        menu.addItem(openFolderItem)

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(menuOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Videofeedback",
            action: #selector(menuQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func menuToggleLauncher() {
        controller.toggleLauncher()
    }

    @objc private func menuStartStopRecording() {
        switch controller.phase {
        case .recording, .paused:
            controller.stopRecording()
        case .countdown:
            controller.cancelCountdown()
        case .idle:
            controller.startRecordingFlow()
        default:
            break
        }
    }

    @objc private func menuTogglePause() {
        controller.togglePauseResume()
    }

    @objc private func menuDiscardRecording() {
        controller.discardRecording()
    }

    @objc private func menuCopyLastForAI() {
        controller.copyLatestForAI()
    }

    @objc private func menuOpenRecordingsFolder() {
        controller.openRecordingsRootFolder()
    }

    @objc private func menuOpenSettings() {
        controller.showLauncher(tab: .settings)
    }

    @objc private func menuQuit() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Application Entry Point

@main
enum VideofeedbackMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
