@preconcurrency import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Enumerates displays and windows via ScreenCaptureKit and performs fast CGWindowList
/// hit-testing and frame tracking in CG top-left global screen coordinates.
public final class WindowTracker: Sendable {
    private static let minimumWindowWidth: CGFloat = 80
    private static let minimumWindowHeight: CGFloat = 60

    private static let excludedBundleIDs: Set<String> = [
        "com.apple.WindowManager",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.SystemUIServer",
        "com.apple.Spotlight",
    ]

    private static let excludedOwnerNames: Set<String> = [
        "Window Server",
        "WindowManager",
        "Dock",
        "Control Center",
        "Notification Center",
        "SystemUIServer",
    ]

    public init() {}

    public func listDisplays() async throws -> [DisplayTarget] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let screenInfo = await MainActor.run { () -> [UInt32: (name: String, scale: Double)] in
            var map: [UInt32: (name: String, scale: Double)] = [:]
            for screen in NSScreen.screens {
                if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[number.uint32Value] = (
                        name: screen.localizedName,
                        scale: Double(screen.backingScaleFactor)
                    )
                }
            }
            return map
        }

        let mainDisplayID = CGMainDisplayID()
        let targets = content.displays.enumerated().map { idx, display -> DisplayTarget in
            let info = screenInfo[display.displayID]
            let name = info?.name ?? (display.displayID == mainDisplayID ? "Main Display" : "Display \(idx + 1)")
            let scale = info?.scale ?? 2.0
            return DisplayTarget(
                displayID: display.displayID,
                name: name,
                frame: CaptureRect(display.frame),
                scaleFactor: scale
            )
        }

        return targets.sorted { lhs, rhs in
            if lhs.displayID == mainDisplayID { return true }
            if rhs.displayID == mainDisplayID { return false }
            if lhs.frame.x != rhs.frame.x { return lhs.frame.x < rhs.frame.x }
            return lhs.frame.y < rhs.frame.y
        }
    }

    public func listWindows(excludingPID: Int32) async throws -> [WindowTarget] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let zOrder = Self.frontToBackWindowOrder()
        let displays = content.displays

        var results: [(order: Int, target: WindowTarget)] = []
        results.reserveCapacity(content.windows.count)

        for window in content.windows {
            guard window.isOnScreen, window.windowLayer == 0 else { continue }
            guard let app = window.owningApplication else { continue }
            let pid = app.processID
            if excludingPID > 0 && pid == excludingPID { continue }

            let bundleID = app.bundleIdentifier
            if Self.excludedBundleIDs.contains(bundleID) { continue }
            if Self.excludedOwnerNames.contains(app.applicationName) { continue }

            let frame = window.frame
            guard frame.width >= Self.minimumWindowWidth,
                  frame.height >= Self.minimumWindowHeight else {
                continue
            }

            let titleTrimmed = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let appName = app.applicationName.isEmpty ? "Application" : app.applicationName
            let displayID = Self.bestDisplayID(for: frame, in: displays)

            let target = WindowTarget(
                windowID: window.windowID,
                pid: pid,
                appName: appName,
                bundleIdentifier: bundleID.isEmpty ? nil : bundleID,
                title: titleTrimmed.isEmpty ? appName : titleTrimmed,
                frame: CaptureRect(frame),
                displayID: displayID
            )
            let rank = zOrder[window.windowID] ?? Int.max
            results.append((order: rank, target: target))
        }

        return results.sorted { $0.order < $1.order }.map(\.target)
    }

    /// Fast front-to-back window hit test at `point` in CG top-left global screen coordinates.
    public func window(atScreenPoint point: CGPoint, excludingPID: Int32) -> WindowTarget? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            if excludingPID > 0 && pid == excludingPID { continue }

            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            guard bounds.width >= Self.minimumWindowWidth,
                  bounds.height >= Self.minimumWindowHeight else {
                continue
            }
            guard bounds.contains(point) else { continue }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if Self.excludedOwnerNames.contains(ownerName) { continue }

            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            if let bundleID, Self.excludedBundleIDs.contains(bundleID) { continue }

            guard let windowNumber = info[kCGWindowNumber as String] as? UInt32 else { continue }
            let rawTitle = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let appName = ownerName.isEmpty ? (NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Application") : ownerName
            let displayID = Self.displayID(containing: bounds)

            return WindowTarget(
                windowID: windowNumber,
                pid: pid,
                appName: appName,
                bundleIdentifier: bundleID,
                title: rawTitle.isEmpty ? appName : rawTitle,
                frame: CaptureRect(bounds),
                displayID: displayID
            )
        }

        return nil
    }

    /// Fast single-window bounds lookup in CG top-left global screen coordinates for live window tracking.
    public func currentFrame(forWindowID windowID: UInt32) -> CaptureRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowID)) as? [[String: Any]],
              let info = list.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict),
              bounds.width > 1,
              bounds.height > 1 else {
            return nil
        }
        return CaptureRect(bounds)
    }

    // MARK: - Helpers

    private static func frontToBackWindowOrder() -> [UInt32: Int] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var order: [UInt32: Int] = [:]
        order.reserveCapacity(list.count)
        for (idx, info) in list.enumerated() {
            if let num = info[kCGWindowNumber as String] as? UInt32 {
                order[num] = idx
            }
        }
        return order
    }

    private static func bestDisplayID(for rect: CGRect, in displays: [SCDisplay]) -> UInt32? {
        var bestID: UInt32?
        var bestArea: CGFloat = 0
        for display in displays {
            let intersection = rect.intersection(display.frame)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    bestID = display.displayID
                }
            }
        }
        return bestID ?? displays.first?.displayID
    }

    private static func displayID(containing rect: CGRect) -> UInt32? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return CGMainDisplayID()
        }
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &activeIDs, &count) == .success else {
            return CGMainDisplayID()
        }

        var bestID: CGDirectDisplayID?
        var bestArea: CGFloat = 0
        for id in activeIDs.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            let inter = rect.intersection(bounds)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestID = id
                }
            }
        }
        return bestID ?? CGMainDisplayID()
    }
}
