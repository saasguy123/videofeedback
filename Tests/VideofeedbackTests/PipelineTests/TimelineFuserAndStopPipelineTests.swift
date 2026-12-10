import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import VideofeedbackCore

private final class MockPipelineTranscriber: TranscriptionEngine, @unchecked Sendable {
    let backend: STTBackend = .fluidAudioParakeet
    let result: TranscriptResult
    private(set) var receivedWavURL: URL?

    init(result: TranscriptResult) {
        self.result = result
    }

    func isAvailable() async -> Bool { true }
    func preload() async {}

    func transcribe(wavURL: URL) async throws -> TranscriptResult {
        receivedWavURL = wavURL
        return result
    }
}

final class TimelineFuserAndStopPipelineTests: XCTestCase {
    private func makeTestJPEG(r: CGFloat, g: CGFloat, b: CGFloat) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 320,
            height: 180,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    func testEndToEndStopPipelineProducesAll7OutputsDeletesTempWavAndFusesContext() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-e2e-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = SessionStore(rootDirectory: rootDir)
        let sessionDir = try store.createSessionDirectory(date: Date())

        // Create dummy recording.mp4 and temp mic_16k_mono.wav
        let videoURL = sessionDir.appendingPathComponent("recording.mp4")
        try Data("fake-mp4-bytes".utf8).write(to: videoURL)
        let tempWavURL = sessionDir.appendingPathComponent("mic_16k_mono.wav")
        try Data("fake-wav-bytes".utf8).write(to: tempWavURL)

        let still1Data = try makeTestJPEG(r: 0.1, g: 0.2, b: 0.6)
        let still2Data = try makeTestJPEG(r: 0.2, g: 0.6, b: 0.2)
        let still3Data = try makeTestJPEG(r: 0.6, g: 0.2, b: 0.2)

        let stills: [CapturedStill] = [
            CapturedStill(
                timestamp: 0.2,
                trigger: .initial,
                width: 320,
                height: 180,
                imageData: still1Data,
                perceptualHash: 0x0000_0000_0000_0001,
                visualDiffScore: 1.0,
                appName: "Google Chrome",
                windowTitle: "Pricing Page",
                browserURL: "https://app.example.com/pricing",
                cursorNormalized: NormalizedPoint(x: 0.25, y: 0.30)
            ),
            CapturedStill(
                timestamp: 3.1,
                trigger: .clickSettled,
                width: 320,
                height: 180,
                imageData: still2Data,
                perceptualHash: 0xFFFF_0000_0000_0002,
                visualDiffScore: 0.40,
                appName: "Google Chrome",
                windowTitle: "Checkout",
                browserURL: "https://app.example.com/checkout",
                cursorNormalized: NormalizedPoint(x: 0.72, y: 0.65),
                clickedElement: AccessibilityTargetInfo(role: "AXButton", title: "Upgrade Plan")
            ),
            CapturedStill(
                timestamp: 9.0,
                trigger: .visualChange,
                width: 320,
                height: 180,
                imageData: still3Data,
                perceptualHash: 0x0000_FFFF_FFFF_0003,
                visualDiffScore: 0.50,
                appName: "Google Chrome",
                windowTitle: "Confirmation",
                browserURL: "https://app.example.com/checkout/done",
                cursorNormalized: NormalizedPoint(x: 0.50, y: 0.50)
            ),
        ]

        let events: [ContextEvent] = [
            ContextEvent(
                timestamp: 2.9,
                kind: .click,
                appName: "Google Chrome",
                bundleIdentifier: "com.google.Chrome",
                windowTitle: "Checkout",
                browserURL: "https://app.example.com/checkout",
                cursorScreen: ScreenPoint(x: 720, y: 540),
                cursorNormalized: NormalizedPoint(x: 0.72, y: 0.65),
                clickedElement: AccessibilityTargetInfo(role: "AXButton", title: "Upgrade Plan")
            ),
        ]

        let mockTranscript = TranscriptResult(
            backend: .fluidAudioParakeet,
            modelName: "parakeet-tdt-0.6b-v3",
            fullText: "Here is the pricing page. When I click Upgrade Plan the checkout jumps. Even with no new still here it stays grounded.",
            segments: [
                TranscriptSegment(
                    text: "Here is the pricing page.",
                    start: 0.0,
                    end: 1.5,
                    words: [
                        TranscriptWord(word: "Here", start: 0.0, end: 0.3),
                        TranscriptWord(word: "is", start: 0.3, end: 0.5),
                        TranscriptWord(word: "the", start: 0.5, end: 0.7),
                        TranscriptWord(word: "pricing", start: 0.7, end: 1.1),
                        TranscriptWord(word: "page.", start: 1.1, end: 1.5),
                    ]
                ),
                TranscriptSegment(
                    text: "When I click Upgrade Plan the checkout jumps.",
                    start: 2.5,
                    end: 4.0,
                    words: [
                        TranscriptWord(word: "When", start: 2.5, end: 2.8),
                        TranscriptWord(word: "I", start: 2.8, end: 2.9),
                        TranscriptWord(word: "click", start: 2.9, end: 3.1),
                        TranscriptWord(word: "Upgrade", start: 3.1, end: 3.4),
                        TranscriptWord(word: "Plan", start: 3.4, end: 3.6),
                        TranscriptWord(word: "the", start: 3.6, end: 3.7),
                        TranscriptWord(word: "checkout", start: 3.7, end: 3.85),
                        TranscriptWord(word: "jumps.", start: 3.85, end: 4.0),
                    ]
                ),
                // Window [5.5, 6.8] has NO frame inside [5.0, 7.3] -> must fall back to nearest frame before midpoint (Tile #2)!
                TranscriptSegment(
                    text: "Even with no new still here it stays grounded.",
                    start: 5.5,
                    end: 6.8,
                    words: []
                ),
            ],
            words: [],
            processingTimeMs: 42
        )

        let mockTranscriber = MockPipelineTranscriber(result: mockTranscript)
        let pipeline = StopPipeline(transcriber: mockTranscriber)

        let recording = RecordingResult(
            sessionDirectory: sessionDir,
            videoURL: videoURL,
            tempWavURL: tempWavURL,
            durationSeconds: 10.0,
            selection: CaptureSelection(mode: .fullDisplay),
            capturedStills: stills,
            contextEvents: events,
            accessibilityEnabled: true
        )

        let document = try await pipeline.finalize(recording: recording, settings: AppSettings())

        // 1. Temp WAV MUST be deleted immediately!
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempWavURL.path), "Temp WAV must never linger after Stop")
        XCTAssertEqual(mockTranscriber.receivedWavURL, tempWavURL)

        // 2. Confirm all 7 required outputs exist
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: document.files.video))
        XCTAssertTrue(fm.fileExists(atPath: document.files.framesDir))
        XCTAssertTrue(fm.fileExists(atPath: document.files.montagesDir))
        XCTAssertEqual(document.files.montages.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: document.files.montages[0]))
        XCTAssertTrue(fm.fileExists(atPath: document.files.transcript))
        XCTAssertTrue(fm.fileExists(atPath: document.files.reviewJSON))
        XCTAssertTrue(fm.fileExists(atPath: document.files.reportMarkdown))
        XCTAssertTrue(fm.fileExists(atPath: document.files.clipboardText))
        XCTAssertEqual(document.frames.count, 3)

        // 3. Verify fused sentence -> tile / app / URL / clicked element mapping
        XCTAssertEqual(document.timeline.count, 3)

        XCTAssertEqual(document.timeline[0].tileStart, 1)
        XCTAssertEqual(document.timeline[0].tileEnd, 1)
        XCTAssertEqual(document.timeline[0].activeApp, "Google Chrome")
        XCTAssertEqual(document.timeline[0].browserURL, "https://app.example.com/pricing")

        XCTAssertEqual(document.timeline[1].tileStart, 2)
        XCTAssertEqual(document.timeline[1].tileEnd, 2)
        XCTAssertEqual(document.timeline[1].browserURL, "https://app.example.com/checkout")
        XCTAssertTrue(document.timeline[1].clickedElements.contains(where: { $0.contains("Upgrade Plan") }))

        // Fallback grounding for sentence #3 (no frame inside [5.0, 7.3] -> Tile #2)
        XCTAssertEqual(document.timeline[2].tileStart, 2)
        XCTAssertEqual(document.timeline[2].tileEnd, 2)

        // 4. Verify review.json round-trips cleanly
        let jsonData = try Data(contentsOf: URL(fileURLWithPath: document.files.reviewJSON))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ReviewDocument.self, from: jsonData)
        XCTAssertEqual(decoded.metadata.sessionID, document.metadata.sessionID)
        XCTAssertEqual(decoded.timeline.count, 3)
        XCTAssertGreaterThanOrEqual(decoded.metadata.finalizeDurationMs, 1)

        // 5. Verify report.md and clipboard.txt content
        let reportText = try String(contentsOfFile: document.files.reportMarkdown, encoding: .utf8)
        XCTAssertTrue(reportText.contains("Upgrade Plan"))
        XCTAssertTrue(reportText.contains("https://app.example.com/checkout"))
        XCTAssertTrue(reportText.contains("Tile #2"))

        let clipboardText = try String(contentsOfFile: document.files.clipboardText, encoding: .utf8)
        XCTAssertTrue(clipboardText.contains(document.files.reportMarkdown))
        XCTAssertTrue(clipboardText.contains(document.files.montages[0]))
        XCTAssertTrue(clipboardText.contains(document.files.reviewJSON))
        XCTAssertTrue(clipboardText.contains(document.files.framesDir))
        XCTAssertTrue(clipboardText.contains(document.files.transcript))
        XCTAssertTrue(clipboardText.contains(document.files.video))

        // 6. Verify SessionStore listing & clipboard reading
        let listed = try store.listSessions()
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].sessionID, document.metadata.sessionID)
        XCTAssertEqual(listed[0].frameCount, 3)
        XCTAssertEqual(listed[0].montageCount, 1)
        XCTAssertEqual(try store.readClipboardText(for: listed[0]), clipboardText)
    }

    func testSilentRecordingProducesActionableTimelineFromFrames() {
        let fuser = TimelineFuser()
        let frames = [
            PersistedFrame(
                tileNumber: 1,
                montageIndex: 1,
                positionInMontage: 1,
                timestamp: 0.5,
                timestampFormatted: "00:00",
                trigger: .clickSettled,
                relativePath: "frames/frame_001.jpg",
                absolutePath: "/tmp/frames/frame_001.jpg",
                montageRelativePath: "montages/montage_01.jpg",
                width: 1280,
                height: 720,
                appName: "Figma",
                windowTitle: "Hero Layout",
                cursorNormalized: NormalizedPoint(x: 0.4, y: 0.5),
                clickedElement: AccessibilityTargetInfo(role: "AXButton", title: "Export")
            ),
        ]
        let emptyTranscript = TranscriptResult(
            backend: .fluidAudioParakeet,
            modelName: "none",
            fullText: "",
            segments: [],
            words: [],
            processingTimeMs: 2,
            note: "Silent recording"
        )

        let entries = fuser.fuse(frames: frames, transcript: emptyTranscript, contextEvents: [])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].tileStart, 1)
        XCTAssertEqual(entries[0].activeApp, "Figma")
        XCTAssertTrue(entries[0].text.contains("Export"))
    }

    func testSessionStore14DayCleanupAndSorting() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-store-cleanup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = SessionStore(rootDirectory: rootDir)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let twentyDaysAgo = now.addingTimeInterval(-20 * 86_400)
        let fifteenDaysAgo = now.addingTimeInterval(-15 * 86_400)
        let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
        let oneDayAgo = now.addingTimeInterval(-1 * 86_400)

        let dirOld1 = try store.createSessionDirectory(date: twentyDaysAgo)
        let dirOld2 = try store.createSessionDirectory(date: fifteenDaysAgo)
        let dirRecent1 = try store.createSessionDirectory(date: tenDaysAgo)
        let dirRecent2 = try store.createSessionDirectory(date: oneDayAgo)
        // Same-second collision creates distinct folder with _02 suffix
        let dirCollision = try store.createSessionDirectory(date: oneDayAgo)
        XCTAssertNotEqual(dirRecent2, dirCollision)
        XCTAssertTrue(dirCollision.lastPathComponent.hasSuffix("_02"))

        // Write dummy recording.mp4 in each so fallback listing recognizes them
        for dir in [dirOld1, dirOld2, dirRecent1, dirRecent2, dirCollision] {
            try Data("mp4".utf8).write(to: dir.appendingPathComponent("recording.mp4"))
        }

        // retentionDays == 0 disables cleanup
        let disabledDeleted = try store.cleanupExpiredSessions(retentionDays: 0, now: now)
        XCTAssertEqual(disabledDeleted, 0)

        // Default 14-day retention removes the 20d and 15d folders, keeping 10d and 1d folders
        let deleted = try store.cleanupExpiredSessions(retentionDays: 14, now: now)
        XCTAssertEqual(deleted, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirOld1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirOld2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirRecent1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirRecent2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirCollision.path))

        // Listing should be sorted newest-first
        let sessions = try store.listSessions()
        XCTAssertEqual(sessions.count, 3)
        XCTAssertGreaterThanOrEqual(sessions[0].createdAt, sessions[1].createdAt)
        XCTAssertGreaterThanOrEqual(sessions[1].createdAt, sessions[2].createdAt)

        // Explicit delete removes one session
        try store.deleteSession(sessions[0])
        XCTAssertEqual(try store.listSessions().count, 2)
    }
}
