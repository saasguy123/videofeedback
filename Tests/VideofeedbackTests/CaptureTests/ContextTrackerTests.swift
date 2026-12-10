import CoreGraphics
import Foundation
import XCTest
@testable import VideofeedbackCore

final class ContextTrackerTests: XCTestCase {
    private final class EventCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ContextEvent] = []

        func append(_ event: ContextEvent) {
            lock.withLock { items.append(event) }
        }

        var events: [ContextEvent] {
            lock.withLock { items }
        }
    }

    func testPauseSuppressesContextEventsAndCallbacks() {
        let tracker = ContextTracker()
        let collector = EventCollector()

        tracker.start(
            captureRectProvider: { CGRect(x: 0, y: 0, width: 1440, height: 900) },
            timelineSecondsProvider: { 1.0 },
            onActivity: { event in
                collector.append(event)
            }
        )

        XCTAssertFalse(tracker.isPaused)

        let beforePause = ContextEvent(
            timestamp: 1.0,
            kind: .click,
            appName: "Safari",
            browserURL: "https://example.com/active"
        )
        XCTAssertTrue(tracker.recordEventIfActive(beforePause))

        // Pause: clicks, scrolls, keypresses, and app switches during pause MUST be ignored
        tracker.setPaused(true)
        XCTAssertTrue(tracker.isPaused)

        let pausedClick = ContextEvent(
            timestamp: 2.0,
            kind: .click,
            appName: "1Password",
            browserURL: "https://private.example.com"
        )
        let pausedAppSwitch = ContextEvent(
            timestamp: 2.5,
            kind: .appSwitch,
            appName: "Messages"
        )
        XCTAssertFalse(tracker.recordEventIfActive(pausedClick))
        XCTAssertFalse(tracker.recordEventIfActive(pausedAppSwitch))

        // Resume: subsequent events are recorded again
        tracker.setPaused(false)
        XCTAssertFalse(tracker.isPaused)

        let afterResume = ContextEvent(
            timestamp: 3.0,
            kind: .scroll,
            appName: "Safari",
            browserURL: "https://example.com/active"
        )
        XCTAssertTrue(tracker.recordEventIfActive(afterResume))

        let collected = tracker.stop()
        XCTAssertFalse(tracker.isPaused)
        XCTAssertEqual(collected, [beforePause, afterResume])
        XCTAssertEqual(collector.events, [beforePause, afterResume])

        // Stopped tracker must not accept events
        XCTAssertFalse(tracker.recordEventIfActive(beforePause))
    }

    func testStartResetsPausedState() {
        let tracker = ContextTracker()
        tracker.setPaused(true)
        XCTAssertTrue(tracker.isPaused)

        tracker.start(
            captureRectProvider: { CGRect(x: 0, y: 0, width: 1000, height: 800) },
            timelineSecondsProvider: { 0.0 },
            onActivity: { _ in }
        )
        XCTAssertFalse(tracker.isPaused)

        let ev = ContextEvent(timestamp: 0.5, kind: .click, appName: "Xcode")
        XCTAssertTrue(tracker.recordEventIfActive(ev))

        let collected = tracker.stop()
        XCTAssertEqual(collected, [ev])
    }
}
