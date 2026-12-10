@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// Captures active app, window title, cursor coordinates, interaction events (clicks, scrolls,
/// key-press timestamps without ever logging typed characters), and optional Accessibility metadata
/// (clicked UI element role/title/label and active browser URL) during a recording session.
public final class ContextTracker: @unchecked Sendable {
    private struct CachedAppContext {
        var pid: Int32 = 0
        var appName: String?
        var bundleIdentifier: String?
        var windowTitle: String?
        var browserURL: String?
        var refreshedAt: CFAbsoluteTime = 0
    }

    private static let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "org.chromium.Chromium",
        "company.thebrowser.Browser", // Arc
        "company.thebrowser.dia",     // Dia
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "app.zen-browser.zen",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    private let lock = NSLock()
    private let axQueue = DispatchQueue(label: "com.videofeedback.contexttracker.ax", qos: .utility)

    private var isRunning: Bool = false
    private var _isPaused: Bool = false
    private var captureRectProvider: (@Sendable () -> CGRect)?
    private var timelineSecondsProvider: (@Sendable () -> TimeInterval)?
    private var onActivity: (@Sendable (ContextEvent) -> Void)?

    private var events: [ContextEvent] = []
    private var cachedContext = CachedAppContext()
    private var axRefreshInFlight: Bool = false

    private struct UncheckedBox: @unchecked Sendable {
        let value: Any
    }

    private var globalMonitorToken: UncheckedBox?
    private var workspaceObserverToken: NSObjectProtocol?

    private var lastScrollRecordTime: CFAbsoluteTime = 0
    private var lastKeyRecordTime: CFAbsoluteTime = 0

    public init() {}

    deinit {
        _ = stop()
    }

    public static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if !prompt {
            return AXIsProcessTrusted()
        }
        let options = ["AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue!] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func start(
        captureRectProvider: @escaping @Sendable () -> CGRect,
        timelineSecondsProvider: @escaping @Sendable () -> TimeInterval,
        onActivity: @escaping @Sendable (ContextEvent) -> Void
    ) {
        _ = stop()

        lock.withLock {
            self.isRunning = true
            self._isPaused = false
            self.captureRectProvider = captureRectProvider
            self.timelineSecondsProvider = timelineSecondsProvider
            self.onActivity = onActivity
            self.events = []
            self.cachedContext = CachedAppContext()
            self.lastScrollRecordTime = 0
            self.lastKeyRecordTime = 0
        }

        // Prime initial app/window/URL snapshot asynchronously
        scheduleAXRefreshIfNeeded(force: true)

        // Install global NSEvent monitor and NSWorkspace app-switch observer on main queue
        let installBlock: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.isRunning }) else { return }

            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
            let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handleGlobalEvent(event)
            }

            let observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                self?.handleAppSwitch(notification: notification)
            }

            self.lock.withLock {
                if self.isRunning {
                    self.globalMonitorToken = monitor.map(UncheckedBox.init)
                    self.workspaceObserverToken = observer
                } else {
                    if let monitor { NSEvent.removeMonitor(monitor) }
                    NSWorkspace.shared.notificationCenter.removeObserver(observer)
                }
            }
        }

        if Thread.isMainThread {
            installBlock()
        } else {
            DispatchQueue.main.async(execute: installBlock)
        }
    }

    public var isPaused: Bool {
        lock.withLock { _isPaused }
    }

    public func setPaused(_ paused: Bool) {
        lock.withLock {
            _isPaused = paused
        }
    }

    public func stop() -> [ContextEvent] {
        let (monitorBox, observer, collected): (UncheckedBox?, NSObjectProtocol?, [ContextEvent]) = lock.withLock {
            let m = globalMonitorToken
            let o = workspaceObserverToken
            let ev = events
            isRunning = false
            _isPaused = false
            globalMonitorToken = nil
            workspaceObserverToken = nil
            captureRectProvider = nil
            timelineSecondsProvider = nil
            onActivity = nil
            events = []
            return (m, o, ev)
        }

        if let monitorBox {
            if Thread.isMainThread {
                NSEvent.removeMonitor(monitorBox.value)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(monitorBox.value)
                }
            }
        }

        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }

        return collected.sorted { $0.timestamp < $1.timestamp }
    }

    /// Fast, non-blocking context snapshot safe to call from real-time video frame callbacks.
    public func currentContextSnapshot(captureRect: CGRect, timestamp: TimeInterval) -> ContextEvent {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let pid = frontApp?.processIdentifier ?? 0
        let appName = frontApp?.localizedName
        let bundleID = frontApp?.bundleIdentifier

        let cgPoint = Self.currentCursorCGPoint()
        let (screenPt, normalizedPt) = Self.cursorCoordinates(from: cgPoint, captureRect: captureRect)

        let cached = lock.withLock { cachedContext }
        let now = CFAbsoluteTimeGetCurrent()
        if pid != cached.pid || (now - cached.refreshedAt) > 0.35 {
            scheduleAXRefreshIfNeeded(force: pid != cached.pid)
        }

        let sameApp = (pid != 0 && pid == cached.pid)
        return ContextEvent(
            timestamp: timestamp,
            kind: .stillCaptured,
            appName: appName ?? cached.appName,
            bundleIdentifier: bundleID ?? cached.bundleIdentifier,
            windowTitle: sameApp ? cached.windowTitle : nil,
            browserURL: sameApp ? cached.browserURL : nil,
            cursorScreen: screenPt,
            cursorNormalized: normalizedPt,
            clickedElement: nil
        )
    }

    // MARK: - Event Handlers

    /// Appends an activity event and invokes `onActivity` only while running and not paused.
    @discardableResult
    internal func recordEventIfActive(_ event: ContextEvent) -> Bool {
        let callback: (@Sendable (ContextEvent) -> Void)? = lock.withLock {
            guard isRunning, !_isPaused else { return nil }
            events.append(event)
            return onActivity
        }
        guard let callback else { return false }
        callback(event)
        return true
    }

    private func handleGlobalEvent(_ nsEvent: NSEvent) {
        let (running, paused, rectProvider, timeProvider) = lock.withLock {
            (isRunning, _isPaused, captureRectProvider, timelineSecondsProvider)
        }
        guard running, !paused, let rectProvider, let timeProvider else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let kind: ContextEventKind
        switch nsEvent.type {
        case .leftMouseDown:
            kind = .click
        case .rightMouseDown:
            kind = .rightClick
        case .scrollWheel:
            let shouldSkip = lock.withLock { () -> Bool in
                if now - lastScrollRecordTime < 0.20 { return true }
                lastScrollRecordTime = now
                return false
            }
            if shouldSkip { return }
            kind = .scroll
        case .keyDown:
            // NEVER inspect characters, keyCode, or modifier flags — record only timing & app context.
            let shouldSkip = lock.withLock { () -> Bool in
                if now - lastKeyRecordTime < 0.25 { return true }
                lastKeyRecordTime = now
                return false
            }
            if shouldSkip { return }
            kind = .keyPress
        default:
            return
        }

        let captureRect = rectProvider()
        let timestamp = timeProvider()

        let cgPoint = Self.appKitPointToCGPoint(NSEvent.mouseLocation)
        let (screenPt, normalizedPt) = Self.cursorCoordinates(from: cgPoint, captureRect: captureRect)

        let frontApp = NSWorkspace.shared.frontmostApplication
        let pid = frontApp?.processIdentifier ?? 0
        let appName = frontApp?.localizedName
        let bundleID = frontApp?.bundleIdentifier

        if kind == .click || kind == .rightClick {
            // Query optional Accessibility target info off the main thread so hung apps never stall UI.
            axQueue.async { [weak self] in
                guard let self else { return }
                guard self.lock.withLock({ self.isRunning && !self._isPaused }) else { return }

                let axTrusted = AXIsProcessTrusted()
                var clickedElement: AccessibilityTargetInfo?
                var windowTitle: String?
                var browserURL: String?

                if axTrusted {
                    clickedElement = Self.queryClickedElement(at: cgPoint)
                    if pid > 0 {
                        let (title, url) = Self.queryWindowAndBrowserURL(pid: pid, bundleID: bundleID)
                        windowTitle = title
                        browserURL = url
                        self.lock.withLock {
                            guard self.isRunning, !self._isPaused else { return }
                            self.cachedContext = CachedAppContext(
                                pid: pid,
                                appName: appName,
                                bundleIdentifier: bundleID,
                                windowTitle: title,
                                browserURL: url,
                                refreshedAt: CFAbsoluteTimeGetCurrent()
                            )
                        }
                    }
                } else {
                    let cached = self.lock.withLock { self.cachedContext }
                    if cached.pid == pid {
                        windowTitle = cached.windowTitle
                        browserURL = cached.browserURL
                    }
                }

                let event = ContextEvent(
                    timestamp: timestamp,
                    kind: kind,
                    appName: appName,
                    bundleIdentifier: bundleID,
                    windowTitle: windowTitle,
                    browserURL: browserURL,
                    cursorScreen: screenPt,
                    cursorNormalized: normalizedPt,
                    clickedElement: clickedElement
                )

                _ = self.recordEventIfActive(event)
            }
        } else {
            let cached = lock.withLock { cachedContext }
            let sameApp = (pid != 0 && pid == cached.pid)
            let event = ContextEvent(
                timestamp: timestamp,
                kind: kind,
                appName: appName ?? cached.appName,
                bundleIdentifier: bundleID ?? cached.bundleIdentifier,
                windowTitle: sameApp ? cached.windowTitle : nil,
                browserURL: sameApp ? cached.browserURL : nil,
                cursorScreen: screenPt,
                cursorNormalized: normalizedPt,
                clickedElement: nil
            )
            _ = recordEventIfActive(event)
        }
    }

    private func handleAppSwitch(notification: Notification) {
        let (running, paused, rectProvider, timeProvider) = lock.withLock {
            (isRunning, _isPaused, captureRectProvider, timelineSecondsProvider)
        }
        guard running, !paused, let rectProvider, let timeProvider else { return }

        let app = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            ?? NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? 0
        let appName = app?.localizedName
        let bundleID = app?.bundleIdentifier

        let captureRect = rectProvider()
        let timestamp = timeProvider()
        let cgPoint = Self.currentCursorCGPoint()
        let (screenPt, normalizedPt) = Self.cursorCoordinates(from: cgPoint, captureRect: captureRect)

        axQueue.async { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.isRunning && !self._isPaused }) else { return }

            var windowTitle: String?
            var browserURL: String?

            if AXIsProcessTrusted(), pid > 0 {
                let (title, url) = Self.queryWindowAndBrowserURL(pid: pid, bundleID: bundleID)
                windowTitle = title
                browserURL = url
            }

            self.lock.withLock {
                guard self.isRunning, !self._isPaused else { return }
                self.cachedContext = CachedAppContext(
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: bundleID,
                    windowTitle: windowTitle,
                    browserURL: browserURL,
                    refreshedAt: CFAbsoluteTimeGetCurrent()
                )
            }

            let event = ContextEvent(
                timestamp: timestamp,
                kind: .appSwitch,
                appName: appName,
                bundleIdentifier: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL,
                cursorScreen: screenPt,
                cursorNormalized: normalizedPt,
                clickedElement: nil
            )

            _ = self.recordEventIfActive(event)
        }
    }

    private func scheduleAXRefreshIfNeeded(force: Bool) {
        let shouldDispatch = lock.withLock { () -> Bool in
            if axRefreshInFlight && !force { return false }
            axRefreshInFlight = true
            return true
        }
        guard shouldDispatch else { return }

        axQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock { self.axRefreshInFlight = false }
            }

            let frontApp = NSWorkspace.shared.frontmostApplication
            let pid = frontApp?.processIdentifier ?? 0
            let appName = frontApp?.localizedName
            let bundleID = frontApp?.bundleIdentifier

            var windowTitle: String?
            var browserURL: String?
            if AXIsProcessTrusted(), pid > 0 {
                let (title, url) = Self.queryWindowAndBrowserURL(pid: pid, bundleID: bundleID)
                windowTitle = title
                browserURL = url
            }

            self.lock.withLock {
                self.cachedContext = CachedAppContext(
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: bundleID,
                    windowTitle: windowTitle,
                    browserURL: browserURL,
                    refreshedAt: CFAbsoluteTimeGetCurrent()
                )
            }
        }
    }

    // MARK: - Coordinate Conversion

    private static func currentCursorCGPoint() -> CGPoint? {
        if let event = CGEvent(source: nil) {
            return event.location
        }
        return nil
    }

    private static func appKitPointToCGPoint(_ appKitPoint: NSPoint) -> CGPoint {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    private static func cursorCoordinates(
        from cgPoint: CGPoint?,
        captureRect: CGRect
    ) -> (ScreenPoint?, NormalizedPoint?) {
        guard let pt = cgPoint else { return (nil, nil) }
        let screenPoint = ScreenPoint(x: Double(pt.x), y: Double(pt.y))
        guard captureRect.width > 0, captureRect.height > 0, captureRect.contains(pt) else {
            return (screenPoint, nil)
        }
        let nx = Double((pt.x - captureRect.minX) / captureRect.width)
        let ny = Double((pt.y - captureRect.minY) / captureRect.height)
        return (screenPoint, NormalizedPoint(x: nx, y: ny))
    }

    // MARK: - Accessibility Queries (Guarded by AXIsProcessTrusted)

    private static func queryClickedElement(at cgPoint: CGPoint) -> AccessibilityTargetInfo? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.12)

        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(cgPoint.x),
            Float(cgPoint.y),
            &elementRef
        )
        guard err == .success, let element = elementRef else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.12)

        let role = copyStringAttribute(element, attribute: "AXRole")
        let subrole = copyStringAttribute(element, attribute: "AXSubrole")
        let title = copyStringAttribute(element, attribute: "AXTitle")
        let label = copyStringAttribute(element, attribute: "AXDescription")
            ?? copyStringAttribute(element, attribute: "AXHelp")

        // Privacy rule: NEVER read values of secure/password fields
        var valuePreview: String?
        let isSecure = role == "AXSecureTextField"
            || subrole == "AXSecureTextField"
            || (title?.localizedCaseInsensitiveContains("password") == true)
            || (label?.localizedCaseInsensitiveContains("password") == true)

        if !isSecure {
            if let rawValue = copyStringAttribute(element, attribute: "AXValue") {
                let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    valuePreview = String(trimmed.prefix(80))
                }
            }
        }

        let info = AccessibilityTargetInfo(
            role: role,
            subrole: subrole,
            title: title,
            label: label,
            valuePreview: valuePreview
        )
        if info.role == nil && info.title == nil && info.label == nil && info.valuePreview == nil {
            return nil
        }
        return info
    }

    private static func queryWindowAndBrowserURL(pid: Int32, bundleID: String?) -> (windowTitle: String?, browserURL: String?) {
        guard AXIsProcessTrusted(), pid > 0 else { return (nil, nil) }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.12)

        guard let focusedWindow = copyElementAttribute(appElement, attribute: "AXFocusedWindow")
                ?? copyElementAttribute(appElement, attribute: "AXMainWindow") else {
            return (nil, nil)
        }
        AXUIElementSetMessagingTimeout(focusedWindow, 0.12)

        let windowTitle = copyStringAttribute(focusedWindow, attribute: "AXTitle")
        var browserURL: String?

        if let bundleID, isBrowser(bundleID: bundleID) {
            browserURL = extractBrowserURL(from: focusedWindow)
        }

        return (windowTitle, browserURL)
    }

    private static func isBrowser(bundleID: String) -> Bool {
        if browserBundleIDs.contains(bundleID) { return true }
        let lower = bundleID.lowercased()
        return lower.contains("thebrowser.dia") || lower.contains("chrome") || lower.contains("safari")
    }

    private static func extractBrowserURL(from window: AXUIElement) -> String? {
        // 1. Direct AXDocument or AXURL on window (often populated by Chromium/Arc/Safari)
        if let doc = copyStringAttribute(window, attribute: "AXDocument"), isLikelyURL(doc) {
            return doc
        }
        if let directURL = copyURLStringAttribute(window, attribute: "AXURL"), isLikelyURL(directURL) {
            return directURL
        }

        // 2. Bounded BFS across window chrome (toolbar / address bar / top-level web area)
        // Never descends inside AXWebArea children so huge DOM trees are never traversed.
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var head = 0
        let maxVisited = 80
        let maxDepth = 8

        while head < queue.count && head < maxVisited {
            let (node, depth) = queue[head]
            head += 1

            let role = copyStringAttribute(node, attribute: "AXRole") ?? ""

            if role == "AXWebArea" {
                if let webURL = copyURLStringAttribute(node, attribute: "AXURL"), isLikelyURL(webURL) {
                    return webURL
                }
                // Do not traverse inside DOM subtrees
                continue
            }

            if role == "AXTextField" || role == "AXComboBox" {
                let subrole = copyStringAttribute(node, attribute: "AXSubrole")
                if subrole != "AXSecureTextField" {
                    let identifier = (copyStringAttribute(node, attribute: "AXIdentifier") ?? "").lowercased()
                    let domID = (copyStringAttribute(node, attribute: "AXDOMIdentifier") ?? "").lowercased()
                    let desc = (copyStringAttribute(node, attribute: "AXDescription") ?? "").lowercased()
                    let title = (copyStringAttribute(node, attribute: "AXTitle") ?? "").lowercased()

                    let looksLikeAddressBar = identifier.contains("address")
                        || identifier.contains("url")
                        || domID.contains("url")
                        || desc.contains("address")
                        || desc.contains("url")
                        || desc.contains("location")
                        || desc.contains("website")
                        || title.contains("address")

                    if let value = copyStringAttribute(node, attribute: "AXValue") {
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if (looksLikeAddressBar && isLikelyURL(trimmed)) || trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                            return trimmed
                        }
                    }
                }
            }

            guard depth < maxDepth else { continue }
            guard let children = copyChildren(node) else { continue }
            for child in children {
                if queue.count >= maxVisited { break }
                queue.append((child, depth + 1))
            }
        }

        return nil
    }

    private static func isLikelyURL(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), trimmed.count <= 2048 else { return false }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("file://") {
            return true
        }
        if trimmed.hasPrefix("localhost:") || trimmed == "localhost" {
            return true
        }
        // Bare domain like "github.com/foo/bar" shown in Safari/Chrome address bars
        if let firstSegment = trimmed.split(separator: "/").first,
           firstSegment.contains("."),
           !firstSegment.hasPrefix("."),
           !firstSegment.hasSuffix(".") {
            return true
        }
        return false
    }

    private static func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func copyURLStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let ref = value else { return nil }
        if let url = ref as? URL {
            return url.absoluteString
        }
        if let str = ref as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let ref = value, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func copyChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, "AXChildren" as CFString, &value)
        guard status == .success, let array = value as? [AXUIElement] else { return nil }
        return array
    }
}
