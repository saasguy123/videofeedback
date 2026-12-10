@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Foundation

public enum MP4WriterError: Error, LocalizedError, Sendable {
    case invalidDimensions(Int, Int)
    case cannotAddVideoInput
    case cannotAddAudioInput
    case startWritingFailed(String)
    case finishFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions(let w, let h):
            return "Invalid video dimensions for MP4 writer: \(w)x\(h)."
        case .cannotAddVideoInput:
            return "Unable to attach H.264 video input to AVAssetWriter."
        case .cannotAddAudioInput:
            return "Unable to attach AAC audio input to AVAssetWriter."
        case .startWritingFailed(let msg):
            return "AVAssetWriter failed to start writing: \(msg)"
        case .finishFailed(let msg):
            return "AVAssetWriter failed to finish writing: \(msg)"
        }
    }
}

/// Pure, deterministic PTS stitcher that collapses pause intervals across video and audio streams
/// so resumed samples seamlessly follow pre-pause samples with monotonic timestamps and zero gaps.
public struct PauseTimestampStitcher: Sendable {
    public enum StreamKind: Sendable {
        case video
        case audio
        case systemAudio
    }

    private static let commonTimescale: CMTimeScale = 1_000_000_000

    public private(set) var isPaused: Bool = false
    public private(set) var totalPausedDuration: CMTime = .zero
    public private(set) var pauseStartPTS: CMTime?
    public private(set) var basePTS: CMTime?
    public private(set) var lastVideoAdjustedPTS: CMTime?
    public private(set) var lastAudioAdjustedPTS: CMTime?
    public private(set) var lastSystemAudioAdjustedPTS: CMTime?
    public private(set) var recordedDuration: CMTime = .zero
    public let nominalFrameDuration: CMTime

    private var lastOriginalPTS: CMTime?
    private var maxMediaEndAdjustedPTS: CMTime = .zero
    private var needsResumeAlignment: Bool = false

    public init(nominalFrameDuration: CMTime = CMTime(value: 1, timescale: 30)) {
        self.nominalFrameDuration = Self.normalize(nominalFrameDuration)
    }

    public mutating func pause(at hostPTS: CMTime? = nil) {
        guard !isPaused else { return }
        isPaused = true
        if let hostPTS, hostPTS.isValid, !hostPTS.isIndefinite {
            let normHost = Self.normalize(hostPTS)
            pauseStartPTS = normHost
            if let base = basePTS {
                let pauseAdjusted = CMTimeSubtract(CMTimeSubtract(normHost, base), totalPausedDuration)
                if pauseAdjusted > maxMediaEndAdjustedPTS {
                    maxMediaEndAdjustedPTS = pauseAdjusted
                    recordedDuration = max(recordedDuration, maxMediaEndAdjustedPTS)
                }
            }
        } else {
            pauseStartPTS = lastOriginalPTS
        }
    }

    public mutating func resume() {
        guard isPaused else { return }
        isPaused = false
        if basePTS != nil {
            needsResumeAlignment = true
        }
    }

    /// Transforms an incoming sample's original presentation timestamp into the continuous
    /// stitched timeline (rebased to `CMTime.zero`). Returns `nil` when paused or when a
    /// sample would violate per-track monotonicity.
    public mutating func adjust(
        pts: CMTime,
        duration: CMTime = .invalid,
        kind: StreamKind
    ) -> CMTime? {
        guard !isPaused, pts.isValid, !pts.isIndefinite else { return nil }
        let normPTS = Self.normalize(pts)

        if basePTS == nil {
            basePTS = normPTS
            totalPausedDuration = .zero
            needsResumeAlignment = false
            pauseStartPTS = nil
        }

        guard let base = basePTS else { return nil }

        if needsResumeAlignment {
            let elapsedFromBase = CMTimeSubtract(normPTS, base)
            let desiredTotalPaused = CMTimeSubtract(elapsedFromBase, maxMediaEndAdjustedPTS)
            if desiredTotalPaused > totalPausedDuration {
                totalPausedDuration = desiredTotalPaused
            }
            needsResumeAlignment = false
            pauseStartPTS = nil
        }

        let adjusted = CMTimeSubtract(CMTimeSubtract(normPTS, base), totalPausedDuration)
        if adjusted < .zero {
            return nil
        }

        // Enforce strict per-track monotonicity for AVAssetWriter compatibility
        switch kind {
        case .video:
            if let last = lastVideoAdjustedPTS, adjusted <= last {
                return nil
            }
            lastVideoAdjustedPTS = adjusted
        case .audio:
            if let last = lastAudioAdjustedPTS, adjusted <= last {
                return nil
            }
            lastAudioAdjustedPTS = adjusted
        case .systemAudio:
            if let last = lastSystemAudioAdjustedPTS, adjusted <= last {
                return nil
            }
            lastSystemAudioAdjustedPTS = adjusted
        }

        lastOriginalPTS = normPTS

        let sampleDur: CMTime
        if duration.isValid && !duration.isIndefinite && duration > .zero {
            sampleDur = Self.normalize(duration)
        } else {
            switch kind {
            case .video:
                sampleDur = nominalFrameDuration
            case .audio, .systemAudio:
                sampleDur = CMTime(value: 20_000_000, timescale: Self.commonTimescale) // 20ms fallback
            }
        }

        let mediaEnd = CMTimeAdd(adjusted, sampleDur)
        if mediaEnd > maxMediaEndAdjustedPTS {
            maxMediaEndAdjustedPTS = mediaEnd
        }
        if maxMediaEndAdjustedPTS > recordedDuration {
            recordedDuration = maxMediaEndAdjustedPTS
        }

        return adjusted
    }

    /// Computes the current stitched timeline seconds for an arbitrary host clock timestamp
    /// (freezes cleanly while paused).
    public func timelineSeconds(forHostPTS hostPTS: CMTime) -> TimeInterval {
        if isPaused || needsResumeAlignment {
            return max(0.0, CMTimeGetSeconds(recordedDuration))
        }
        guard let base = basePTS, hostPTS.isValid, !hostPTS.isIndefinite else {
            return max(0.0, CMTimeGetSeconds(recordedDuration))
        }
        let normHost = Self.normalize(hostPTS)
        let current = CMTimeSubtract(CMTimeSubtract(normHost, base), totalPausedDuration)
        let best = max(current, recordedDuration)
        let sec = CMTimeGetSeconds(best)
        return sec.isFinite ? max(0.0, sec) : 0.0
    }

    private static func normalize(_ time: CMTime) -> CMTime {
        if time.timescale == commonTimescale {
            return time
        }
        return CMTimeConvertScale(time, timescale: commonTimescale, method: .roundHalfAwayFromZero)
    }
}

/// Real-time hardware H.264 + AAC MP4 segment writer with zero-gap pause/resume timestamp stitching.
public final class MP4SegmentWriter: @unchecked Sendable {
    public let outputURL: URL
    public let width: Int
    public let height: Int

    private let lock = NSLock()
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let systemAudioInput: AVAssetWriterInput?

    private var stitcher = PauseTimestampStitcher()
    private var sessionStarted: Bool = false
    private var isFinished: Bool = false

    /// True once the first video frame has started the AVAssetWriter session (timeline t=0.0).
    public var hasStartedSession: Bool {
        lock.withLock { sessionStarted }
    }

    public init(
        outputURL: URL,
        width: Int,
        height: Int,
        includeAudio: Bool,
        includeSystemAudio: Bool = false
    ) throws {
        let evenWidth = max(2, width & ~1)
        let evenHeight = max(2, height & ~1)
        guard evenWidth >= 2, evenHeight >= 2 else {
            throw MP4WriterError.invalidDimensions(width, height)
        }

        self.outputURL = outputURL
        self.width = evenWidth
        self.height = evenHeight

        let parent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        assetWriter.shouldOptimizeForNetworkUse = false

        let bitrate = max(2_500_000, min(14_000_000, evenWidth * evenHeight * 4))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenWidth,
            AVVideoHeightKey: evenHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(vInput) else {
            throw MP4WriterError.cannotAddVideoInput
        }
        assetWriter.add(vInput)

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]

        var primaryAudio: AVAssetWriterInput?
        if includeAudio {
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            aInput.expectsMediaDataInRealTime = true
            guard assetWriter.canAdd(aInput) else {
                throw MP4WriterError.cannotAddAudioInput
            }
            assetWriter.add(aInput)
            primaryAudio = aInput
        }

        var secondaryAudio: AVAssetWriterInput?
        if includeSystemAudio {
            let sInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            sInput.expectsMediaDataInRealTime = true
            guard assetWriter.canAdd(sInput) else {
                throw MP4WriterError.cannotAddAudioInput
            }
            assetWriter.add(sInput)
            secondaryAudio = sInput
        }

        self.writer = assetWriter
        self.videoInput = vInput
        self.audioInput = primaryAudio
        self.systemAudioInput = secondaryAudio
    }

    public func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isFinished, !stitcher.isPaused else { return }
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            guard let adjustedPTS = stitcher.adjust(pts: pts, duration: dur, kind: .video) else {
                return
            }

            if !sessionStarted {
                if writer.status == .unknown {
                    guard writer.startWriting() else { return }
                }
                guard writer.status == .writing else { return }
                writer.startSession(atSourceTime: adjustedPTS)
                sessionStarted = true
            }

            guard writer.status == .writing, videoInput.isReadyForMoreMediaData else { return }
            if let retimed = Self.retimeSampleBuffer(sampleBuffer, to: adjustedPTS) {
                _ = videoInput.append(retimed)
            }
        }
    }

    public func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isFinished, !stitcher.isPaused, sessionStarted, let audioInput else { return }
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
            guard writer.status == .writing, audioInput.isReadyForMoreMediaData else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            guard let adjustedPTS = stitcher.adjust(pts: pts, duration: dur, kind: .audio) else {
                return
            }

            if let retimed = Self.retimeSampleBuffer(sampleBuffer, to: adjustedPTS) {
                _ = audioInput.append(retimed)
            }
        }
    }

    public func appendSystemAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isFinished, !stitcher.isPaused, sessionStarted else { return }
            guard let targetInput = systemAudioInput ?? audioInput else { return }
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
            guard writer.status == .writing, targetInput.isReadyForMoreMediaData else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            guard let adjustedPTS = stitcher.adjust(pts: pts, duration: dur, kind: .systemAudio) else {
                return
            }

            if let retimed = Self.retimeSampleBuffer(sampleBuffer, to: adjustedPTS) {
                _ = targetInput.append(retimed)
            }
        }
    }

    public func pause() {
        lock.withLock {
            guard !isFinished else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            stitcher.pause(at: now)
        }
    }

    public func resume() {
        lock.withLock {
            guard !isFinished else { return }
            stitcher.resume()
        }
    }

    public var recordedDurationSeconds: TimeInterval {
        lock.withLock {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            return stitcher.timelineSeconds(forHostPTS: now)
        }
    }

    public func finish() async throws -> URL {
        let shouldFinishWriting = prepareFinishSync()
        guard shouldFinishWriting else {
            return outputURL
        }

        await writer.finishWriting()

        let status = writer.status
        if status == .completed {
            return outputURL
        } else {
            let msg = writer.error?.localizedDescription ?? "Writer ended with status \(status.rawValue)"
            throw MP4WriterError.finishFailed(msg)
        }
    }

    public func cancelAndDelete() {
        lock.withLock {
            guard !isFinished else { return }
            isFinished = true
            if writer.status == .writing {
                writer.cancelWriting()
            }
        }
        try? FileManager.default.removeItem(at: outputURL)
    }

    // MARK: - Helpers

    private func prepareFinishSync() -> Bool {
        lock.withLock {
            guard !isFinished else { return false }
            isFinished = true
            guard sessionStarted, writer.status == .writing else {
                if writer.status == .writing {
                    writer.cancelWriting()
                }
                return false
            }
            videoInput.markAsFinished()
            audioInput?.markAsFinished()
            systemAudioInput?.markAsFinished()
            return true
        }
    }

    private static func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, to adjustedPTS: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sampleBuffer),
            presentationTimeStamp: adjustedPTS,
            decodeTimeStamp: .invalid
        )
        var originalTiming = CMSampleTimingInfo()
        if CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &originalTiming) == noErr {
            timing.duration = originalTiming.duration
        }

        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        guard status == noErr else { return nil }
        return copy
    }
}
