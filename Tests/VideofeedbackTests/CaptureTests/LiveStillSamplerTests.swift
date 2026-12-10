import CoreGraphics
@preconcurrency import CoreVideo
import Foundation
import XCTest
@testable import VideofeedbackCore

final class LiveStillSamplerTests: XCTestCase {
    // MARK: - Synthetic Frame Builders

    private func makeCGImage(
        width: Int = 640,
        height: Int = 360,
        bgGray: CGFloat = 0.15,
        highlightRect: CGRect? = nil,
        highlightGray: CGFloat = 0.95
    ) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(red: bgGray, green: bgGray, blue: bgGray, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        if let rect = highlightRect {
            ctx.setFillColor(red: highlightGray, green: highlightGray, blue: highlightGray, alpha: 1.0)
            ctx.fill(rect)
        }
        return ctx.makeImage()!
    }

    private func makeBGRAPixelBuffer(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                let px = x * 4
                row[px] = luma
                row[px + 1] = luma
                row[px + 2] = luma
                row[px + 3] = 255
            }
        }
        return buffer
    }

    private func makeContext(_ timestamp: TimeInterval, clickedTitle: String? = nil) -> ContextEvent {
        ContextEvent(
            timestamp: timestamp,
            kind: clickedTitle != nil ? .click : .stillCaptured,
            appName: "TestApp",
            windowTitle: "Main Window",
            clickedElement: clickedTitle.map { AccessibilityTargetInfo(role: "AXButton", title: $0) }
        )
    }

    // MARK: - Tests

    func testFineRegionalVisualChangeDetection() {
        let sampler = LiveStillSampler(
            settleDelayMs: 300,
            changeThreshold: 0.012,
            minIntervalSeconds: 0.25,
            periodicIntervalSeconds: 30.0
        )

        let baseFrame = makeCGImage(bgGray: 0.15)
        // A small 72x48 UI toast (~1.5% of 640x360 screen) — global mean diff is ~0.011 (< 0.012)
        // but regional tile diff is huge (~0.5+ >> 0.012 * 2.5 = 0.030).
        let smallToastFrame = makeCGImage(
            bgGray: 0.15,
            highlightRect: CGRect(x: 40, y: 30, width: 72, height: 48),
            highlightGray: 0.90
        )

        XCTAssertTrue(sampler.processCGImage(baseFrame, timestamp: 0.0, context: makeContext(0.0)))
        XCTAssertEqual(sampler.capturedCount, 1)

        // Toast appears at t=1.0 -> triggers settle-wait, does not capture mid-transition
        XCTAssertFalse(sampler.processCGImage(smallToastFrame, timestamp: 1.0, context: makeContext(1.0)))
        XCTAssertEqual(sampler.capturedCount, 1)

        // Still settling at t=1.2 (200ms < 300ms)
        XCTAssertFalse(sampler.processCGImage(smallToastFrame, timestamp: 1.2, context: makeContext(1.2)))
        XCTAssertEqual(sampler.capturedCount, 1)

        // Settled at t=1.35 (350ms >= 300ms) -> regional change MUST be captured!
        XCTAssertTrue(sampler.processCGImage(smallToastFrame, timestamp: 1.35, context: makeContext(1.35)))
        XCTAssertEqual(sampler.capturedCount, 2)

        let stills = sampler.finalizeAndCollect(finalCGImage: nil, timestamp: 1.35, context: makeContext(1.35))
        XCTAssertEqual(stills[0].trigger, .initial)
        XCTAssertEqual(stills[1].trigger, .visualChange)
        // Verify valid JPEG bytes (SOI marker 0xFF 0xD8)
        XCTAssertGreaterThan(stills[1].imageData.count, 100)
        XCTAssertEqual(stills[1].imageData[0], 0xFF)
        XCTAssertEqual(stills[1].imageData[1], 0xD8)
    }

    func testSettleWaitSuppressesMidAnimationAndCapturesSettledClick() {
        let sampler = LiveStillSampler(
            settleDelayMs: 340,
            changeThreshold: 0.012,
            minIntervalSeconds: 0.25,
            periodicIntervalSeconds: 30.0
        )

        let screenA = makeCGImage(bgGray: 0.10)
        XCTAssertTrue(sampler.processCGImage(screenA, timestamp: 0.0, context: makeContext(0.0)))
        XCTAssertEqual(sampler.capturedCount, 1)

        // User clicks "Save Changes" at t=0.50
        let clickEvent = makeContext(0.50, clickedTitle: "Save Changes")
        sampler.noteInteraction(kind: .click, timestamp: 0.50, event: clickEvent)

        // Animation frames at 0.55, 0.65, 0.75, 0.85 — UI is actively transitioning
        let anim1 = makeCGImage(bgGray: 0.25)
        let anim2 = makeCGImage(bgGray: 0.45)
        let anim3 = makeCGImage(bgGray: 0.65)
        let settledB = makeCGImage(bgGray: 0.85)

        XCTAssertFalse(sampler.processCGImage(anim1, timestamp: 0.55, context: makeContext(0.55)))
        XCTAssertFalse(sampler.processCGImage(anim2, timestamp: 0.65, context: makeContext(0.65)))
        XCTAssertFalse(sampler.processCGImage(anim3, timestamp: 0.75, context: makeContext(0.75)))
        XCTAssertFalse(sampler.processCGImage(settledB, timestamp: 0.85, context: makeContext(0.85)))
        XCTAssertEqual(sampler.capturedCount, 1, "Must not capture mid-animation frames")

        // Still within settle window at t=1.05 (200ms after last motion at 0.85 < 340ms)
        XCTAssertFalse(sampler.processCGImage(settledB, timestamp: 1.05, context: makeContext(1.05)))
        XCTAssertEqual(sampler.capturedCount, 1)

        // Settled at t=1.21 (360ms >= 340ms) -> captures crisp settled frame with click metadata!
        XCTAssertTrue(sampler.processCGImage(settledB, timestamp: 1.21, context: makeContext(1.21)))
        XCTAssertEqual(sampler.capturedCount, 2)

        let stills = sampler.finalizeAndCollect(finalCGImage: nil, timestamp: 1.21, context: makeContext(1.21))
        XCTAssertEqual(stills.count, 2)
        XCTAssertEqual(stills[1].trigger, .clickSettled)
        XCTAssertEqual(stills[1].clickedElement?.title, "Save Changes")
        XCTAssertEqual(stills[1].timestamp, 1.21, accuracy: 0.001)
    }

    func testTransientRevertingMotionDoesNotCaptureDuplicate() {
        let sampler = LiveStillSampler(
            settleDelayMs: 320,
            changeThreshold: 0.012,
            minIntervalSeconds: 0.25,
            periodicIntervalSeconds: 30.0
        )

        let steady = makeCGImage(bgGray: 0.20)
        let flash = makeCGImage(bgGray: 0.90)

        XCTAssertTrue(sampler.processCGImage(steady, timestamp: 0.0, context: makeContext(0.0)))
        XCTAssertFalse(sampler.processCGImage(flash, timestamp: 1.0, context: makeContext(1.0)))
        XCTAssertFalse(sampler.processCGImage(steady, timestamp: 1.1, context: makeContext(1.1)))
        XCTAssertFalse(sampler.processCGImage(steady, timestamp: 1.5, context: makeContext(1.5)))
        XCTAssertEqual(sampler.capturedCount, 1)
    }

    func testLongHourRecordingNeverStopsEarlyAndMaintainsUniformCoverage() {
        let maxStills = 40
        let sampler = LiveStillSampler(
            settleDelayMs: 300,
            changeThreshold: 0.012,
            minIntervalSeconds: 0.25,
            periodicIntervalSeconds: 60.0,
            maxInRamStills: maxStills
        )

        // Pre-build 8 distinct UI screens to cycle through rapidly across 1,080 frames over 3,600 seconds (60 minutes)
        let screens: [CGImage] = (0..<8).map { i in
            let rect = CGRect(x: CGFloat(i * 70 + 20), y: CGFloat((i % 4) * 70 + 20), width: 120, height: 80)
            return makeCGImage(
                bgGray: CGFloat(0.10 + Double(i) * 0.10),
                highlightRect: rect,
                highlightGray: i % 2 == 0 ? 0.95 : 0.05
            )
        }

        // Initial frame at t=0
        XCTAssertTrue(sampler.processCGImage(screens[0], timestamp: 0.0, context: makeContext(0.0)))

        // 360 visual events over 60 minutes (every 10 seconds), 3 frames per event = 1,081 frames processed
        var framesProcessed = 1
        for step in 1...360 {
            let t = Double(step) * 10.0
            let img = screens[step % screens.count]
            _ = sampler.processCGImage(img, timestamp: t, context: makeContext(t))
            _ = sampler.processCGImage(img, timestamp: t + 0.15, context: makeContext(t + 0.15))
            _ = sampler.processCGImage(img, timestamp: t + 0.40, context: makeContext(t + 0.40))
            framesProcessed += 3

            // RAM cap must NEVER be exceeded at any point during the hour
            XCTAssertLessThanOrEqual(sampler.capturedCount, maxStills)
        }

        XCTAssertGreaterThan(framesProcessed, 1_000)

        let finalImage = makeCGImage(bgGray: 0.50, highlightRect: CGRect(x: 200, y: 120, width: 200, height: 120))
        let stills = sampler.finalizeAndCollect(finalCGImage: finalImage, timestamp: 3_602.0, context: makeContext(3_602.0))

        XCTAssertLessThanOrEqual(stills.count, maxStills)
        XCTAssertGreaterThanOrEqual(stills.count, maxStills / 2)

        // Preserves start (t=0) and keeps capturing all the way through minute 60 (t=3602)
        XCTAssertEqual(stills.first?.timestamp ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(stills.last?.timestamp ?? -1, 3_602.0, accuracy: 0.001)
        XCTAssertEqual(stills.last?.trigger, .final)

        // Timestamps strictly increasing
        for i in 1..<stills.count {
            XCTAssertGreaterThan(stills[i].timestamp, stills[i - 1].timestamp)
        }

        // Verify uniform coverage across every 10-minute band of the 60-minute session
        for band in 0..<6 {
            let lo = Double(band * 600)
            let hi = Double((band + 1) * 600)
            let inBand = stills.filter { $0.timestamp >= lo && $0.timestamp <= hi }
            XCTAssertGreaterThanOrEqual(
                inBand.count,
                2,
                "Expected uniform coverage in minutes \(band * 10)...\((band + 1) * 10), found \(inBand.count)"
            )
        }
    }

    func testPixelBufferProcessingAndMaxLongEdgeDownscaling() {
        let sampler = LiveStillSampler(settleDelayMs: 300)
        // 2560x1440 BGRA CVPixelBuffer should encode downscaled to 1920x1080 JPEG
        let pb = makeBGRAPixelBuffer(width: 2560, height: 1440, luma: 128)
        XCTAssertTrue(sampler.processFrame(pb, timestamp: 0.0, context: makeContext(0.0)))

        let stills = sampler.finalizeAndCollect(finalPixelBuffer: nil, timestamp: 0.0, context: makeContext(0.0))
        XCTAssertEqual(stills.count, 1)
        XCTAssertEqual(stills[0].width, 1920)
        XCTAssertEqual(stills[0].height, 1080)
        XCTAssertEqual(stills[0].imageData[0], 0xFF)
        XCTAssertEqual(stills[0].imageData[1], 0xD8)
    }
}
