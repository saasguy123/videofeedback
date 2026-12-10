import XCTest
@testable import VideofeedbackCore

final class FramePrunerTests: XCTestCase {
    private func makeStill(
        timestamp: TimeInterval,
        trigger: StillTrigger = .visualChange,
        hash: UInt64,
        diff: Double = 0.05,
        clickedTitle: String? = nil
    ) -> CapturedStill {
        CapturedStill(
            timestamp: timestamp,
            trigger: trigger,
            width: 1280,
            height: 720,
            imageData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            perceptualHash: hash,
            visualDiffScore: diff,
            cursorNormalized: NormalizedPoint(x: 0.5, y: 0.5),
            clickedElement: clickedTitle.map { AccessibilityTargetInfo(role: "AXButton", title: $0) }
        )
    }

    func testDeduplicatesConsecutiveNearIdenticalFramesKeepingClickSettledOrLater() {
        let pruner = FramePruner(dedupHammingThreshold: 4)
        let baseHash: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
        let closeHash: UInt64 = baseHash ^ 0b111 // Hamming distance 3 <= 4
        let farHash: UInt64 = 0x5555_5555_5555_5555 // Hamming distance 64

        let stills: [CapturedStill] = [
            // Visual change followed by near-identical clickSettled -> keep clickSettled
            makeStill(timestamp: 1.0, trigger: .visualChange, hash: baseHash, diff: 0.10),
            makeStill(timestamp: 1.4, trigger: .clickSettled, hash: closeHash, diff: 0.005, clickedTitle: "Save"),
            // Followed by near-identical periodic -> keep the clickSettled!
            makeStill(timestamp: 1.8, trigger: .periodic, hash: baseHash, diff: 0.002),
            // Distinct visual screen -> keep
            makeStill(timestamp: 5.0, trigger: .visualChange, hash: farHash, diff: 0.35),
            // Same tier near-identical -> replace with later settled frame
            makeStill(timestamp: 5.4, trigger: .visualChange, hash: farHash ^ 0b11, diff: 0.004),
            // Same hash, but diff >= 0.015 (e.g. subtle localized edit) -> keep both!
            makeStill(timestamp: 6.0, trigger: .visualChange, hash: farHash ^ 0b11, diff: 0.025),
        ]

        let pruned = pruner.prune(stills: stills, maxFrames: 20, totalDuration: 10.0)

        XCTAssertEqual(pruned.count, 3)
        XCTAssertEqual(pruned[0].timestamp, 1.4, accuracy: 0.001)
        XCTAssertEqual(pruned[0].trigger, .clickSettled)
        XCTAssertEqual(pruned[1].timestamp, 5.4, accuracy: 0.001)
        XCTAssertEqual(pruned[2].timestamp, 6.0, accuracy: 0.001)
    }

    func testLong10MinuteTimeline300FramesStaysEvenlyCoveredAcrossEveryMinute() {
        let pruner = FramePruner(dedupHammingThreshold: 4)
        let totalDuration: TimeInterval = 600.0 // 10 minutes
        var stills: [CapturedStill] = []

        // 300 distinct frames spaced every 2 seconds across 10 full minutes
        for i in 0..<300 {
            let t = Double(i) * 2.0
            let hash = UInt64(i &+ 1) &* 0x9E37_79B9_7F4A_7C15
            let trigger: StillTrigger
            if i == 0 {
                trigger = .initial
            } else if i == 299 {
                trigger = .final
            } else if i % 15 == 7 {
                trigger = .clickSettled
            } else {
                trigger = .visualChange
            }
            stills.append(
                makeStill(
                    timestamp: t,
                    trigger: trigger,
                    hash: hash,
                    diff: trigger == .clickSettled ? 0.20 : 0.08,
                    clickedTitle: trigger == .clickSettled ? "Action \(i)" : nil
                )
            )
        }

        let maxFrames = 48
        let pruned = pruner.prune(stills: stills, maxFrames: maxFrames, totalDuration: totalDuration)

        XCTAssertEqual(pruned.count, maxFrames)
        // Always preserves first and last frames
        XCTAssertEqual(pruned.first?.timestamp ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(pruned.last?.timestamp ?? -1, 598.0, accuracy: 0.001)

        // Strictly sorted timestamps
        for idx in 1..<pruned.count {
            XCTAssertGreaterThan(pruned[idx].timestamp, pruned[idx - 1].timestamp)
        }

        // Every single minute (0..9) must be covered with multiple frames (never stops early!)
        for minute in 0..<10 {
            let start = Double(minute) * 60.0
            let end = Double(minute + 1) * 60.0
            let countInMinute = pruned.filter { $0.timestamp >= start && $0.timestamp < end }.count
            XCTAssertGreaterThanOrEqual(
                countInMinute,
                3,
                "Minute \(minute) should have >= 3 frames, got \(countInMinute)"
            )
        }

        // Click-settled frames should be strongly preferred inside their buckets
        let clickCount = pruned.filter { $0.trigger == .clickSettled }.count
        XCTAssertGreaterThanOrEqual(clickCount, 15)
    }

    func testSortsUnsortedInputAndHandlesEdgeCases() {
        let pruner = FramePruner()
        XCTAssertTrue(pruner.prune(stills: [], maxFrames: 12, totalDuration: 10).isEmpty)
        XCTAssertTrue(pruner.prune(stills: [makeStill(timestamp: 1, hash: 1)], maxFrames: 0, totalDuration: 10).isEmpty)

        let unsorted = [
            makeStill(timestamp: 10.0, hash: 0xFFFF_0000_FFFF_0000),
            makeStill(timestamp: 0.0, hash: 0x0000_FFFF_0000_FFFF),
            makeStill(timestamp: 5.0, hash: 0x0F0F_0F0F_0F0F_0F0F),
        ]
        let prunedTwo = pruner.prune(stills: unsorted, maxFrames: 2, totalDuration: 10.0)
        XCTAssertEqual(prunedTwo.map(\.timestamp), [0.0, 10.0])
    }
}
