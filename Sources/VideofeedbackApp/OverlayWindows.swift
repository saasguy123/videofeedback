import AppKit
import CoreGraphics
import Foundation
import VideofeedbackCore

// MARK: - Coordinate Conversion (AppKit bottom-left <-> CoreGraphics top-left)

@MainActor
enum ScreenCoordinateConverter {
    static var primaryDisplayHeight: CGFloat {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if bounds.height > 0 {
            return bounds.height
        }
        return NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 0
    }

    static func cgPoint(fromAppKit point: NSPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    static func cgRect(fromAppKit rect: NSRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    static func appKitRect(fromCG rect: CGRect) -> NSRect {
        NSRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    static func displayID(for screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func screen(forDisplayID displayID: UInt32) -> NSScreen? {
        NSScreen.screens.first { Self.displayID(for: $0) == displayID }
    }

    static func displayID(containingAppKitRect rect: NSRect) -> UInt32? {
        var bestScreen: NSScreen?
        var bestArea: CGFloat = -1
        for screen in NSScreen.screens {
            let inter = screen.frame.intersection(rect)
            let area = inter.isNull ? 0 : (inter.width * inter.height)
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        return bestScreen.flatMap { displayID(for: $0) }
    }
}

// MARK: - Window Picker Overlay

/// Full-desktop transparent overlay (`sharingType = .none`) that highlights hovered macOS
/// windows via `WindowTracker.window(atScreenPoint:excludingPID:)` and selects on click.
@MainActor
final class WindowPickerOverlayController {
    private let windowTracker: WindowTracker
    private let ownPID: Int32 = ProcessInfo.processInfo.processIdentifier

    private var panels: [OverlayPanel] = []
    private var views: [WindowHighlightOverlayView] = []
    private var keyMonitor: Any?
    private var mouseMoveMonitor: Any?
    private var hoveredWindow: WindowTarget?
    private var lastCursorScreenID: UInt32?

    private var onSelect: ((WindowTarget) -> Void)?
    private var onCancel: (() -> Void)?

    init(windowTracker: WindowTracker) {
        self.windowTracker = windowTracker
    }

    func begin(
        onSelect: @escaping (WindowTarget) -> Void,
        onCancel: @escaping () -> Void
    ) {
        cleanup()
        self.onSelect = onSelect
        self.onCancel = onCancel

        for screen in NSScreen.screens {
            let panel = OverlayPanel(screenFrame: screen.frame)
            let overlayView = WindowHighlightOverlayView(screenFrame: screen.frame)
            overlayView.onHoverScreenPoint = { [weak self] appKitPoint in
                self?.updateHover(atAppKitPoint: appKitPoint)
            }
            overlayView.onClick = { [weak self] appKitPoint in
                self?.handleClick(atAppKitPoint: appKitPoint)
            }
            overlayView.onRightClick = { [weak self] in
                self?.cancel()
            }
            panel.contentView = overlayView
            panel.onEscapeKey = { [weak self] in
                self?.cancel()
            }
            panel.orderFrontRegardless()
            panels.append(panel)
            views.append(overlayView)
        }

        // Activate app & make the panel under the cursor key so Escape always cancels cleanly.
        // Safe for focus restoration because AppController ignores ownPID when tracking lastExternalApp.
        NSApplication.shared.activate()
        let cursor = NSEvent.mouseLocation
        if let activePanel = panels.first(where: { $0.frame.contains(cursor) }) ?? panels.first {
            activePanel.makeKeyAndOrderFront(nil)
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                MainActor.assumeIsolated {
                    self?.cancel()
                }
                return nil
            }
            return event
        }

        mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                let location = NSEvent.mouseLocation
                self?.updateHover(atAppKitPoint: location)
            }
        }

        NSCursor.pointingHand.push()
        updateHover(atAppKitPoint: cursor)
    }

    func cancel() {
        let cancelCallback = onCancel
        cleanup()
        cancelCallback?()
    }

    private func updateHover(atAppKitPoint point: NSPoint) {
        let cgPoint = ScreenCoordinateConverter.cgPoint(fromAppKit: point)
        let target = windowTracker.window(atScreenPoint: cgPoint, excludingPID: ownPID)
        let cursorScreenID = NSScreen.screens
            .first(where: { $0.frame.contains(point) })
            .flatMap { ScreenCoordinateConverter.displayID(for: $0) }

        guard target != hoveredWindow || cursorScreenID != lastCursorScreenID else { return }
        hoveredWindow = target
        lastCursorScreenID = cursorScreenID

        let appKitHighlightRect = target.map {
            ScreenCoordinateConverter.appKitRect(fromCG: $0.frame.cgRect)
        }
        for view in views {
            view.updateHighlight(window: target, globalAppKitRect: appKitHighlightRect)
        }
    }

    private func handleClick(atAppKitPoint point: NSPoint) {
        updateHover(atAppKitPoint: point)
        guard let target = hoveredWindow else {
            return
        }
        let selectCallback = onSelect
        cleanup()
        selectCallback?(target)
    }

    private func cleanup() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMoveMonitor {
            NSEvent.removeMonitor(mouseMoveMonitor)
            self.mouseMoveMonitor = nil
        }
        if !panels.isEmpty {
            NSCursor.pop()
        }
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        views.removeAll()
        hoveredWindow = nil
        lastCursorScreenID = nil
        onSelect = nil
        onCancel = nil
    }
}

@MainActor
private final class WindowHighlightOverlayView: NSView {
    private let screenFrame: NSRect
    private var hoveredWindow: WindowTarget?
    private var highlightGlobalRect: NSRect?
    private var trackingArea: NSTrackingArea?

    var onHoverScreenPoint: ((NSPoint) -> Void)?
    var onClick: ((NSPoint) -> Void)?
    var onRightClick: (() -> Void)?

    init(screenFrame: NSRect) {
        self.screenFrame = screenFrame
        super.init(frame: NSRect(origin: .zero, size: screenFrame.size))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func updateHighlight(window: WindowTarget?, globalAppKitRect: NSRect?) {
        self.hoveredWindow = window
        self.highlightGlobalRect = globalAppKitRect
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        onHoverScreenPoint?(NSEvent.mouseLocation)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(NSEvent.mouseLocation)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        // Subtle scrim across desktop; punch out hovered window if it intersects this screen.
        let scrimPath = NSBezierPath(rect: bounds)
        var localHighlight: NSRect?

        if let globalRect = highlightGlobalRect {
            let converted = NSRect(
                x: globalRect.origin.x - screenFrame.origin.x,
                y: globalRect.origin.y - screenFrame.origin.y,
                width: globalRect.size.width,
                height: globalRect.size.height
            )
            let clipped = converted.intersection(bounds)
            if !clipped.isNull && clipped.width > 2 && clipped.height > 2 {
                localHighlight = clipped
                let cutout = NSBezierPath(roundedRect: clipped, xRadius: 10, yRadius: 10)
                scrimPath.append(cutout)
                scrimPath.windingRule = .evenOdd
            }
        }

        NSColor.black.withAlphaComponent(0.24).setFill()
        scrimPath.fill()

        if let rect = localHighlight, let window = hoveredWindow {
            // Soft outer glow
            let outerGlow = NSBezierPath(roundedRect: rect.insetBy(dx: -2, dy: -2), xRadius: 12, yRadius: 12)
            NSColor.systemCyan.withAlphaComponent(0.32).setStroke()
            outerGlow.lineWidth = 6
            outerGlow.stroke()

            // Crisp glowing border
            let borderPath = NSBezierPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
            NSColor.systemCyan.withAlphaComponent(0.95).setStroke()
            borderPath.lineWidth = 3
            borderPath.stroke()

            // Subtle blue tint inside
            NSColor.systemCyan.withAlphaComponent(0.06).setFill()
            borderPath.fill()

            drawWindowBadge(window: window, in: rect)
        }

        // Top-center instruction pill on the screen containing the cursor
        if screenFrame.contains(NSEvent.mouseLocation) {
            drawInstructionPill("Click a window to capture  ·  Esc to cancel")
        }
    }

    private func drawWindowBadge(window: WindowTarget, in rect: NSRect) {
        let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleSegment: String
        if trimmedTitle.isEmpty {
            titleSegment = window.appName
        } else {
            let short = trimmedTitle.count > 44 ? String(trimmedTitle.prefix(43)) + "…" : trimmedTitle
            titleSegment = "\(window.appName) — \(short)"
        }
        let dimSegment = "\(Int(window.frame.width)) × \(Int(window.frame.height))"

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72),
        ]

        let titleStr = NSAttributedString(string: titleSegment, attributes: titleAttrs)
        let subStr = NSAttributedString(string: dimSegment, attributes: subAttrs)
        let titleSize = titleStr.size()
        let subSize = subStr.size()

        let padX: CGFloat = 14
        let padY: CGFloat = 9
        let spacing: CGFloat = 2
        let pillWidth = min(max(titleSize.width, subSize.width) + padX * 2, max(180, rect.width - 24))
        let pillHeight = titleSize.height + subSize.height + spacing + padY * 2

        let pillX = min(max(rect.midX - pillWidth / 2, 16), bounds.width - pillWidth - 16)
        let preferredY = rect.midY - pillHeight / 2
        let pillY = min(max(preferredY, 16), bounds.height - pillHeight - 64)
        let pillRect = NSRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)

        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 12, yRadius: 12)
        NSColor(calibratedWhite: 0.08, alpha: 0.88).setFill()
        pillPath.fill()
        NSColor.systemCyan.withAlphaComponent(0.55).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        titleStr.draw(
            in: NSRect(
                x: pillRect.minX + padX,
                y: pillRect.minY + padY + subSize.height + spacing,
                width: pillWidth - padX * 2,
                height: titleSize.height
            )
        )
        subStr.draw(
            at: NSPoint(
                x: pillRect.minX + padX,
                y: pillRect.minY + padY
            )
        )
    }

    private func drawInstructionPill(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let padX: CGFloat = 16
        let padY: CGFloat = 8
        let rect = NSRect(
            x: (bounds.width - (size.width + padX * 2)) / 2,
            y: bounds.height - 84,
            width: size.width + padX * 2,
            height: size.height + padY * 2
        )
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor(calibratedWhite: 0.08, alpha: 0.86).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 1
        path.stroke()

        str.draw(at: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }
}

// MARK: - Area Picker Overlay

/// Full-desktop crosshair drag-selection overlay (`sharingType = .none`) with dimmed backdrop,
/// live dimension badge (`W × H`), and Escape to cancel.
@MainActor
final class AreaPickerOverlayController {
    private var panels: [OverlayPanel] = []
    private var keyMonitor: Any?

    private var onSelect: ((CaptureRect, UInt32?) -> Void)?
    private var onCancel: (() -> Void)?

    func begin(
        onSelect: @escaping (CaptureRect, UInt32?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        cleanup()
        self.onSelect = onSelect
        self.onCancel = onCancel

        for screen in NSScreen.screens {
            let panel = OverlayPanel(screenFrame: screen.frame)
            let displayID = ScreenCoordinateConverter.displayID(for: screen)
            let areaView = AreaDragOverlayView(screenFrame: screen.frame, displayID: displayID)
            areaView.onSelectionComplete = { [weak self] appKitGlobalRect, displayID in
                let cgRect = ScreenCoordinateConverter.cgRect(fromAppKit: appKitGlobalRect)
                let resolvedDisplayID = displayID ?? ScreenCoordinateConverter.displayID(containingAppKitRect: appKitGlobalRect)
                let callback = self?.onSelect
                self?.cleanup()
                callback?(CaptureRect(cgRect), resolvedDisplayID)
            }
            areaView.onRightClick = { [weak self] in
                self?.cancel()
            }
            panel.contentView = areaView
            panel.onEscapeKey = { [weak self] in
                self?.cancel()
            }
            panel.orderFrontRegardless()
            panels.append(panel)
        }

        // Activate app & make the panel under the cursor key so Escape always cancels cleanly.
        NSApplication.shared.activate()
        let cursor = NSEvent.mouseLocation
        if let activePanel = panels.first(where: { $0.frame.contains(cursor) }) ?? panels.first {
            activePanel.makeKeyAndOrderFront(nil)
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated {
                    self?.cancel()
                }
                return nil
            }
            return event
        }

        NSCursor.crosshair.push()
    }

    func cancel() {
        let cancelCallback = onCancel
        cleanup()
        cancelCallback?()
    }

    private func cleanup() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if !panels.isEmpty {
            NSCursor.pop()
        }
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        onSelect = nil
        onCancel = nil
    }
}

@MainActor
private final class AreaDragOverlayView: NSView {
    private let screenFrame: NSRect
    private let displayID: UInt32?
    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?

    var onSelectionComplete: ((NSRect, UInt32?) -> Void)?
    var onRightClick: (() -> Void)?

    init(screenFrame: NSRect, displayID: UInt32?) {
        self.screenFrame = screenFrame
        self.displayID = displayID
        super.init(frame: NSRect(origin: .zero, size: screenFrame.size))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = pt
        dragCurrent = pt
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let clamped = NSPoint(
            x: min(max(pt.x, 0), bounds.width),
            y: min(max(pt.y, 0), bounds.height)
        )
        dragCurrent = clamped
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let rect = currentSelectionRect else {
            dragStart = nil
            dragCurrent = nil
            needsDisplay = true
            return
        }
        if rect.width >= 32 && rect.height >= 32 {
            // Ensure even dimensions for clean H.264 video capture
            let evenWidth = floor(rect.width / 2) * 2
            let evenHeight = floor(rect.height / 2) * 2
            let globalAppKitRect = NSRect(
                x: screenFrame.origin.x + rect.origin.x,
                y: screenFrame.origin.y + rect.origin.y,
                width: max(32, evenWidth),
                height: max(32, evenHeight)
            )
            onSelectionComplete?(globalAppKitRect, displayID)
        } else {
            dragStart = nil
            dragCurrent = nil
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    private var currentSelectionRect: NSRect? {
        guard let start = dragStart, let current = dragCurrent else { return nil }
        let x = min(start.x, current.x)
        let y = min(start.y, current.y)
        let w = abs(current.x - start.x)
        let h = abs(current.y - start.y)
        return NSRect(x: x, y: y, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        let scrim = NSBezierPath(rect: bounds)
        if let rect = currentSelectionRect, rect.width > 1 && rect.height > 1 {
            scrim.append(NSBezierPath(rect: rect))
            scrim.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.38).setFill()
        scrim.fill()

        if let rect = currentSelectionRect, rect.width > 1 && rect.height > 1 {
            // Selection border
            let border = NSBezierPath(rect: rect.insetBy(dx: 0.75, dy: 0.75))
            NSColor.white.withAlphaComponent(0.95).setStroke()
            border.lineWidth = 1.5
            border.stroke()

            // Corner accents
            let handleSize: CGFloat = 6
            NSColor.systemCyan.setFill()
            let corners = [
                NSPoint(x: rect.minX, y: rect.minY),
                NSPoint(x: rect.maxX, y: rect.minY),
                NSPoint(x: rect.minX, y: rect.maxY),
                NSPoint(x: rect.maxX, y: rect.maxY),
            ]
            for pt in corners {
                NSBezierPath(
                    ovalIn: NSRect(
                        x: pt.x - handleSize / 2,
                        y: pt.y - handleSize / 2,
                        width: handleSize,
                        height: handleSize
                    )
                ).fill()
            }

            drawDimensionBadge(for: rect)
        } else {
            drawInstructionPill("Drag to select capture area  ·  Esc to cancel")
        }
    }

    private func drawDimensionBadge(for rect: NSRect) {
        let text = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        let badgeWidth = size.width + padX * 2
        let badgeHeight = size.height + padY * 2

        var badgeX = rect.midX - badgeWidth / 2
        var badgeY = rect.minY - badgeHeight - 10
        if badgeY < 14 {
            badgeY = rect.maxY + 10
        }
        if badgeY + badgeHeight > bounds.height - 14 {
            badgeY = rect.minY + 10
        }
        badgeX = min(max(badgeX, 12), bounds.width - badgeWidth - 12)

        let badgeRect = NSRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)
        let path = NSBezierPath(roundedRect: badgeRect, xRadius: 7, yRadius: 7)
        NSColor(calibratedWhite: 0.08, alpha: 0.90).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        path.lineWidth = 1
        path.stroke()

        str.draw(at: NSPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY))
    }

    private func drawInstructionPill(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let padX: CGFloat = 16
        let padY: CGFloat = 8
        let rect = NSRect(
            x: (bounds.width - (size.width + padX * 2)) / 2,
            y: bounds.height - 84,
            width: size.width + padX * 2,
            height: size.height + padY * 2
        )
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor(calibratedWhite: 0.08, alpha: 0.86).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 1
        path.stroke()

        str.draw(at: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }
}
