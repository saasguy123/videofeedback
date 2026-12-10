import AppKit
import SwiftUI

/// Custom NSHostingView that accepts first mouse click immediately so controls inside
/// floating panels respond on the very first click even when Videofeedback is not active.
@MainActor
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Always-on-top translucent floating panel that is strictly excluded from screen recordings
/// via `sharingType = .none`.
@MainActor
final class FloatingPanel: NSPanel {
    private let allowKeyFocus: Bool

    init(
        contentRect: NSRect,
        level: NSWindow.Level = .floating,
        allowKeyFocus: Bool = true,
        isMovableByBackground: Bool = true,
        ignoresMouseEvents: Bool = false
    ) {
        self.allowKeyFocus = allowKeyFocus
        let mask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .fullSizeContentView]
        super.init(
            contentRect: contentRect,
            styleMask: mask,
            backing: .buffered,
            defer: false
        )

        // CRITICAL: Invisible in ScreenCaptureKit / CGWindowList screen recordings.
        self.sharingType = .none

        self.level = level
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.becomesKeyOnlyIfNeeded = !allowKeyFocus
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = isMovableByBackground
        self.ignoresMouseEvents = ignoresMouseEvents
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.animationBehavior = .utilityWindow
        self.appearance = NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool {
        allowKeyFocus
    }

    override var canBecomeMain: Bool {
        false
    }

    /// Replaces the panel's content view with a SwiftUI root view sized smoothly to fit.
    func setRootView<Content: View>(_ rootView: Content) {
        let hostingView = FirstClickHostingView(rootView: rootView)
        hostingView.sizingOptions = [.preferredContentSize]
        self.contentView = hostingView
        let fitSize = hostingView.fittingSize
        if fitSize.width > 0 && fitSize.height > 0 {
            self.setContentSize(fitSize)
        }
    }
}

/// Full-screen transparent overlay panel used for interactive Window and Area picking.
/// Strictly invisible in recordings via `sharingType = .none`.
@MainActor
final class OverlayPanel: NSPanel {
    var onEscapeKey: (() -> Void)?

    init(screenFrame: NSRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.sharingType = .none
        self.level = .screenSaver
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.animationBehavior = .none
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscapeKey?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapeKey?()
    }
}

/// Native macOS dark HUD frosted visual effect backdrop for SwiftUI views inside FloatingPanel.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var cornerRadius: CGFloat = 16

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.layer?.cornerRadius = cornerRadius
    }
}
