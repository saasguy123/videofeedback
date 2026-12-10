@preconcurrency import CoreMedia
import Foundation
import XCTest
@testable import VideofeedbackCore

final class PauseTimestampStitcherTests: XCTestCase {
    private func cm(_ seconds: Double, timescale: CMTimeScale = 1_000_000_000) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: timescale)
    }

    func testSinglePauseResumeZeroGapAndSyncedAudio() {
        let frameDur = cm(1.0 / 30.0)
        let audioDur = cm(0.020)
        var stitcher = PauseTimestampStitcher(nominalFrameDuration: frameDur)

        // Segment 1: host time 100.000 ... 100.100 (4 video frames + 5 audio packets)
        var videoPTS: [Double] = []
        var audioPTS: [Double] = []

        for i in 0..<4 {
            let t = 100.0 + Double(i) * (1.0 / 30.0)
            if let adj = stitcher.adjust(pts: cm(t), duration: frameDur, kind: .video) {
                videoPTS.append(adj.seconds)
            }
        }
        for i in 0..<5 {
            let t = 100.0 + Double(i) * 0.020
            if let adj = stitcher.adjust(pts: cm(t), duration: audioDur, kind: .audio) {
                audioPTS.append(adj.seconds)
            }
        }

        XCTAssertEqual(videoPTS.count, 4)
        XCTAssertEqual(audioPTS.count, 5)
        XCTAssertEqual(videoPTS[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(videoPTS[3], 0.100, accuracy: 0.0005)

        // Pause for 5 seconds; samples during pause MUST be dropped
        stitcher.pause()
        XCTAssertTrue(stitcher.isPaused)
        XCTAssertNil(stitcher.adjust(pts: cm(102.0), duration: frameDur, kind: .video))
        XCTAssertNil(stitcher.adjust(pts: cm(102.01), duration: audioDur, kind: .audio))
        XCTAssertNil(stitcher.adjust(pts: cm(104.5), duration: frameDur, kind: .video))

        // Timeline freezes cleanly while paused
        let pausedDur = stitcher.recordedDuration.seconds
        XCTAssertEqual(stitcher.timelineSeconds(forHostPTS: cm(104.9)), pausedDur, accuracy: 0.0001)

        // Resume at host time 105.000
        stitcher.resume()
        XCTAssertFalse(stitcher.isPaused)

        for i in 0..<4 {
            let t = 105.0 + Double(i) * (1.0 / 30.0)
            if let adj = stitcher.adjust(pts: cm(t), duration: frameDur, kind: .video) {
                videoPTS.append(adj.seconds)
            }
        }
        for i in 0..<5 {
            let t = 105.0 + Double(i) * 0.020
            if let adj = stitcher.adjust(pts: cm(t), duration: audioDur, kind: .audio) {
                audioPTS.append(adj.seconds)
            }
        }

        XCTAssertEqual(videoPTS.count, 8)
        XCTAssertEqual(audioPTS.count, 10)

        // First post-resume video frame follows immediately after pre-pause end (~0.1333s) with zero gap!
        let stitchGap = videoPTS[4] - videoPTS[3]
        XCTAssertEqual(stitchGap, 1.0 / 30.0, accuracy: 0.001)

        // Video and audio first post-resume packets share the exact same host timestamp -> exact same adjusted PTS!
        XCTAssertEqual(videoPTS[4], audioPTS[5], accuracy: 0.0001)

        // Strict monotonicity across both tracks
        for i in 1..<videoPTS.count {
            XCTAssertGreaterThan(videoPTS[i], videoPTS[i - 1])
        }
        for i in 1..<audioPTS.count {
            XCTAssertGreaterThan(audioPTS[i], audioPTS[i - 1])
        }

        // Total paused duration collapsed (~4.866s)
        XCTAssertGreaterThan(stitcher.totalPausedDuration.seconds, 4.8)
        XCTAssertLessThan(stitcher.totalPausedDuration.seconds, 5.0)
    }

    func testMultiplePauseResumeCyclesMonotonicAndAccurateDuration() {
        let frameDur = cm(1.0 / 30.0)
        let audioDur = cm(0.020)
        var stitcher = PauseTimestampStitcher(nominalFrameDuration: frameDur)

        var hostTime: Double = 500.0
        let pauseGaps: [Double] = [4.5, 12.0, 30.0]

        var allVideoPTS: [Double] = []
        var allAudioPTS: [Double] = []

        func emitActiveSegment(seconds: Double) {
            let start = hostTime
            var vTime = start
            var aTime = start
            let end = start + seconds

            // Interleave 30fps video & 50Hz audio chronologically
            while vTime < end - 0.0001 || aTime < end - 0.0001 {
                if vTime <= aTime {
                    if let adj = stitcher.adjust(pts: cm(vTime), duration: frameDur, kind: .video) {
                        allVideoPTS.append(adj.seconds)
                    }
                    vTime += 1.0 / 30.0
                } else {
                    if let adj = stitcher.adjust(pts: cm(aTime, timescale: 48_000), duration: audioDur, kind: .audio) {
                        allAudioPTS.append(adj.seconds)
                    }
                    aTime += 0.020
                }
            }
            hostTime = end
        }

        // 4 active 1.0-second segments separated by 3 long pauses (total active = 4.0s, total paused = 46.5s)
        emitActiveSegment(seconds: 1.0)
        for gap in pauseGaps {
            stitcher.pause()
            // Simulate dropped frames mid-pause
            XCTAssertNil(stitcher.adjust(pts: cm(hostTime + gap * 0.5), duration: frameDur, kind: .video))
            XCTAssertNil(stitcher.adjust(pts: cm(hostTime + gap * 0.5), duration: audioDur, kind: .audio))
            hostTime += gap
            stitcher.resume()
            emitActiveSegment(seconds: 1.0)
        }

        XCTAssertEqual(allVideoPTS.count, 120) // 4s * 30fps
        XCTAssertEqual(allAudioPTS.count, 200) // 4s * 50Hz

        // Verify strictly monotonic & zero gaps across all 3 pause boundaries
        for i in 1..<allVideoPTS.count {
            let delta = allVideoPTS[i] - allVideoPTS[i - 1]
            XCTAssertGreaterThan(delta, 0.0)
            XCTAssertLessThan(delta, 0.06, "Unexpected video gap \(delta)s at index \(i)")
        }
        for i in 1..<allAudioPTS.count {
            let delta = allAudioPTS[i] - allAudioPTS[i - 1]
            XCTAssertGreaterThan(delta, 0.0)
            XCTAssertLessThan(delta, 0.05, "Unexpected audio gap \(delta)s at index \(i)")
        }

        // Total recorded duration must equal ~4.0s (NOT 50.5s!)
        XCTAssertEqual(stitcher.recordedDuration.seconds, 4.0, accuracy: 0.06)
        XCTAssertEqual(stitcher.totalPausedDuration.seconds, 46.5, accuracy: 0.08)
    }

    func testPauseEdgeCasesAndStaleSampleRejection() {
        let frameDur = cm(1.0 / 30.0)
        var stitcher = PauseTimestampStitcher(nominalFrameDuration: frameDur)

        // Pause and resume before any sample arrives -> first sample still starts at 0.0
        stitcher.pause()
        stitcher.pause() // idempotent
        XCTAssertNil(stitcher.adjust(pts: cm(10.0), duration: frameDur, kind: .video))
        stitcher.resume()
        stitcher.resume() // idempotent

        let first = stitcher.adjust(pts: cm(20.0), duration: frameDur, kind: .video)
        XCTAssertNotNil(first)
        XCTAssertEqual(first!.seconds, 0.0, accuracy: 0.0001)

        // Duplicate or out-of-order PTS rejected safely
        XCTAssertNil(stitcher.adjust(pts: cm(20.0), duration: frameDur, kind: .video))
        XCTAssertNil(stitcher.adjust(pts: cm(19.9), duration: frameDur, kind: .video))

        // Pause -> resume -> pause again before any sample arrives -> collapses both pause spans
        stitcher.pause()
        stitcher.resume()
        stitcher.pause()
        stitcher.resume()

        let second = stitcher.adjust(pts: cm(35.0), duration: frameDur, kind: .video)
        XCTAssertNotNil(second)
        XCTAssertEqual(second!.seconds, 1.0 / 30.0, accuracy: 0.0005)
    }

    func testSystemAudioFirstAfterResumeStitchesCleanlyWithoutDroppingSubsequentPackets() {
        let frameDur = cm(1.0 / 30.0)
        let audioDur = cm(0.020)
        var stitcher = PauseTimestampStitcher(nominalFrameDuration: frameDur)

        // Segment 1: video, mic audio, and system audio at t=200.000 ... 200.060
        XCTAssertEqual(stitcher.adjust(pts: cm(200.000), duration: frameDur, kind: .video)!.seconds, 0.0, accuracy: 0.0001)
        XCTAssertEqual(stitcher.adjust(pts: cm(200.000), duration: audioDur, kind: .audio)!.seconds, 0.0, accuracy: 0.0001)
        XCTAssertEqual(stitcher.adjust(pts: cm(200.000), duration: audioDur, kind: .systemAudio)!.seconds, 0.0, accuracy: 0.0001)

        XCTAssertEqual(stitcher.adjust(pts: cm(200.020), duration: audioDur, kind: .systemAudio)!.seconds, 0.020, accuracy: 0.0001)
        XCTAssertEqual(stitcher.adjust(pts: cm(200.033), duration: frameDur, kind: .video)!.seconds, 0.033, accuracy: 0.0005)
        XCTAssertEqual(stitcher.adjust(pts: cm(200.040), duration: audioDur, kind: .audio)!.seconds, 0.040, accuracy: 0.0001)
        XCTAssertEqual(stitcher.adjust(pts: cm(200.040), duration: audioDur, kind: .systemAudio)!.seconds, 0.040, accuracy: 0.0001)

        // Pause for 8 seconds
        stitcher.pause()
        XCTAssertNil(stitcher.adjust(pts: cm(204.000), duration: audioDur, kind: .systemAudio))
        stitcher.resume()

        // System audio arrives FIRST after resume (before video or mic!) at host t=208.000
        let sysFirst = stitcher.adjust(pts: cm(208.000), duration: audioDur, kind: .systemAudio)
        XCTAssertNotNil(sysFirst)
        // Must stitch right onto pre-pause end (~0.0663s), NOT jump to +8.0s!
        XCTAssertEqual(sysFirst!.seconds, 0.0663, accuracy: 0.002)

        // Subsequent system audio, video, and mic audio must all be accepted monotonically with exact relative timing
        let vidNext = stitcher.adjust(pts: cm(208.010), duration: frameDur, kind: .video)
        let micNext = stitcher.adjust(pts: cm(208.015), duration: audioDur, kind: .audio)
        let sysSecond = stitcher.adjust(pts: cm(208.020), duration: audioDur, kind: .systemAudio)
        let sysThird = stitcher.adjust(pts: cm(208.040), duration: audioDur, kind: .systemAudio)

        XCTAssertNotNil(vidNext)
        XCTAssertNotNil(micNext)
        XCTAssertNotNil(sysSecond)
        XCTAssertNotNil(sysThird)

        XCTAssertEqual(vidNext!.seconds - sysFirst!.seconds, 0.010, accuracy: 0.0005)
        XCTAssertEqual(micNext!.seconds - sysFirst!.seconds, 0.015, accuracy: 0.0005)
        XCTAssertEqual(sysSecond!.seconds - sysFirst!.seconds, 0.020, accuracy: 0.0005)
        XCTAssertEqual(sysThird!.seconds - sysSecond!.seconds, 0.020, accuracy: 0.0005)
    }

    func testStaticScreenPauseAtHostTimePreservesPrePauseElapsedDuration() {
        let frameDur = cm(1.0 / 30.0)
        var stitcher = PauseTimestampStitcher(nominalFrameDuration: frameDur)

        // Single frame emitted at t=100.000, then screen stays static with mic off for 3.0 seconds
        XCTAssertEqual(stitcher.adjust(pts: cm(100.000), duration: frameDur, kind: .video)!.seconds, 0.0, accuracy: 0.0001)

        // User pauses at host time t=103.000
        stitcher.pause(at: cm(103.000))
        XCTAssertEqual(stitcher.recordedDuration.seconds, 3.0, accuracy: 0.001)

        // Stay paused for 10 seconds, resume, and next frame arrives at t=113.050
        stitcher.resume()
        let resumedFrame = stitcher.adjust(pts: cm(113.050), duration: frameDur, kind: .video)
        XCTAssertNotNil(resumedFrame)
        // Pre-pause 3.0s static duration is preserved, while the 10.05s pause is collapsed
        XCTAssertEqual(resumedFrame!.seconds, 3.0, accuracy: 0.002)
        XCTAssertEqual(stitcher.totalPausedDuration.seconds, 10.05, accuracy: 0.005)
    }
}
