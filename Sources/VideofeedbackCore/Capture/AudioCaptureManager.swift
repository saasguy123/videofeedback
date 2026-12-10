@preconcurrency import AVFoundation
@preconcurrency import CoreAudio
@preconcurrency import CoreMedia
import Foundation

public enum AudioCaptureError: Error, LocalizedError, Sendable {
    case noInputAvailable
    case invalidInputFormat
    case converterCreationFailed
    case wavCreationFailed(URL)
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noInputAvailable:
            return "No microphone audio input device is available."
        case .invalidInputFormat:
            return "Microphone input returned an invalid audio format."
        case .converterCreationFailed:
            return "Failed to initialize audio format converter."
        case .wavCreationFailed(let url):
            return "Failed to create WAV file at \(url.path)."
        case .engineStartFailed(let message):
            return "Failed to start audio capture engine: \(message)"
        }
    }
}

/// Streams 16 kHz, mono, 16-bit little-endian PCM audio directly to a WAV file on disk
/// without holding recorded audio in RAM. Patches RIFF/data chunk sizes on `finalize()`.
public final class Mono16kWavWriter: @unchecked Sendable {
    public static let sampleRate: UInt32 = 16_000
    public static let channels: UInt16 = 1
    public static let bitsPerSample: UInt16 = 16
    public static let bytesPerSample: UInt32 = 2
    public static let headerSize: Int = 44

    public let url: URL

    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var _dataBytesWritten: UInt64 = 0
    private var _isPaused: Bool = false
    private var isFinalized: Bool = false

    public init(url: URL) throws {
        self.url = url
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw AudioCaptureError.wavCreationFailed(url)
        }
        let handle = try FileHandle(forWritingTo: url)
        self.fileHandle = handle
        let placeholderHeader = Self.makeWavHeader(dataBytes: 0)
        try handle.write(contentsOf: placeholderHeader)
    }

    deinit {
        _ = try? finalize()
    }

    public var isPaused: Bool {
        lock.withLock { _isPaused }
    }

    public func setPaused(_ paused: Bool) {
        lock.withLock {
            _isPaused = paused
        }
    }

    public var dataBytesWritten: UInt64 {
        lock.withLock { _dataBytesWritten }
    }

    public var durationSeconds: TimeInterval {
        let bytes = dataBytesWritten
        return Double(bytes) / Double(Self.sampleRate * Self.bytesPerSample)
    }

    public func append(samples: [Int16]) throws {
        try samples.withUnsafeBufferPointer { buffer in
            try append(int16Samples: buffer)
        }
    }

    public func append(int16Samples: UnsafeBufferPointer<Int16>) throws {
        guard let baseAddress = int16Samples.baseAddress, !int16Samples.isEmpty else { return }
        let byteCount = int16Samples.count * MemoryLayout<Int16>.size
        #if _endian(little)
        let data = Data(bytes: baseAddress, count: byteCount)
        #else
        var leSamples = [Int16](repeating: 0, count: int16Samples.count)
        for i in 0..<int16Samples.count {
            leSamples[i] = int16Samples[i].littleEndian
        }
        let data = leSamples.withUnsafeBytes { Data($0) }
        #endif
        try append(pcmData: data)
    }

    public func append(pcmData: Data) throws {
        guard !pcmData.isEmpty else { return }
        try lock.withLock {
            guard !isFinalized, !_isPaused, let handle = fileHandle else { return }
            try handle.write(contentsOf: pcmData)
            _dataBytesWritten += UInt64(pcmData.count)
        }
    }

    @discardableResult
    public func finalize() throws -> URL {
        try lock.withLock {
            guard !isFinalized else { return url }
            isFinalized = true
            guard let handle = fileHandle else { return url }
            defer {
                try? handle.close()
                fileHandle = nil
            }

            let clampedDataBytes = UInt32(min(_dataBytesWritten, UInt64(UInt32.max - 36)))
            let riffChunkSize = clampedDataBytes &+ 36

            var riffSizeLE = riffChunkSize.littleEndian
            var dataSizeLE = clampedDataBytes.littleEndian

            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: Data(bytes: &riffSizeLE, count: 4))

            try handle.seek(toOffset: 40)
            try handle.write(contentsOf: Data(bytes: &dataSizeLE, count: 4))

            try handle.synchronize()
            return url
        }
    }

    public static func makeWavHeader(dataBytes: UInt32) -> Data {
        var header = Data(capacity: headerSize)
        let byteRate = sampleRate * UInt32(channels) * bytesPerSample
        let blockAlign = UInt16(channels) * UInt16(bytesPerSample)
        let riffSize = dataBytes &+ 36

        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(&header, riffSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(&header, UInt32(16))                        // Subchunk1Size (PCM)
        appendLE(&header, UInt16(1))                         // AudioFormat = 1 (PCM)
        appendLE(&header, channels)                          // NumChannels = 1
        appendLE(&header, sampleRate)                        // SampleRate = 16000
        appendLE(&header, byteRate)                          // ByteRate = 32000
        appendLE(&header, blockAlign)                        // BlockAlign = 2
        appendLE(&header, bitsPerSample)                     // BitsPerSample = 16
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(&header, dataBytes)                         // Subchunk2Size
        return header
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Manages microphone enumeration, live pre-recording RMS level metering, and
/// dual-output recording (16 kHz mono Int16 WAV for instant STT + 48 kHz stereo Float32 CMSampleBuffer for MP4).
public final class AudioCaptureManager: AudioLevelMonitoring, @unchecked Sendable {
    private enum Mode {
        case idle
        case monitoring
        case recording
    }

    private final class RecordingState: @unchecked Sendable {
        let wavWriter: Mono16kWavWriter
        let wavConverter: AVAudioConverter
        let wavFormat: AVAudioFormat
        let mp4Converter: AVAudioConverter
        let mp4Format: AVAudioFormat
        let mp4FormatDescription: CMAudioFormatDescription
        let shouldCapture: (@Sendable () -> Bool)?
        let onSampleBuffer: @Sendable (CMSampleBuffer) -> Void
        let onLevel: @Sendable (Float) -> Void

        var isPaused: Bool = false
        var needsPTSAnchor: Bool = true
        var segmentAnchorHostPTS: CMTime = .zero
        var samplesEmittedSinceAnchor: Int64 = 0

        init(
            wavWriter: Mono16kWavWriter,
            wavConverter: AVAudioConverter,
            wavFormat: AVAudioFormat,
            mp4Converter: AVAudioConverter,
            mp4Format: AVAudioFormat,
            mp4FormatDescription: CMAudioFormatDescription,
            shouldCapture: (@Sendable () -> Bool)?,
            onSampleBuffer: @escaping @Sendable (CMSampleBuffer) -> Void,
            onLevel: @escaping @Sendable (Float) -> Void
        ) {
            self.wavWriter = wavWriter
            self.wavConverter = wavConverter
            self.wavFormat = wavFormat
            self.mp4Converter = mp4Converter
            self.mp4Format = mp4Format
            self.mp4FormatDescription = mp4FormatDescription
            self.shouldCapture = shouldCapture
            self.onSampleBuffer = onSampleBuffer
            self.onLevel = onLevel
        }
    }

    private let lock = NSLock()
    private var mode: Mode = .idle
    private var engine: AVAudioEngine?
    private var recordingState: RecordingState?
    private var monitorLevelCallback: (@Sendable (Float) -> Void)?

    public init() {}

    deinit {
        stopMonitoring()
        _ = stopRecording()
    }

    public func availableMicrophones() -> [AudioInputDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let defaultUID = Self.defaultInputDeviceUID() ?? AVCaptureDevice.default(for: .audio)?.uniqueID

        let devices = discovery.devices.map { device in
            AudioInputDevice(
                id: device.uniqueID,
                name: device.localizedName,
                isDefault: device.uniqueID == defaultUID
            )
        }

        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func startMonitoring(deviceID: String?, onLevel: @escaping @Sendable (Float) -> Void) throws {
        try lock.withLock {
            monitorLevelCallback = onLevel

            // If recording is already running, mirror live levels without disrupting recording.
            if mode == .recording {
                return
            }

            teardownEngineLocked()

            let newEngine = AVAudioEngine()
            configureInputDevice(on: newEngine, deviceID: deviceID)

            let inputNode = newEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw AudioCaptureError.invalidInputFormat
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                let level = Self.computeNormalizedRMS(buffer)
                let cb = self?.lock.withLock { self?.monitorLevelCallback }
                cb?(level)
            }

            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                throw AudioCaptureError.engineStartFailed(error.localizedDescription)
            }

            engine = newEngine
            mode = .monitoring
        }
    }

    public func stopMonitoring() {
        lock.withLock {
            monitorLevelCallback = nil
            if mode == .monitoring {
                teardownEngineLocked()
                mode = .idle
            }
        }
    }

    public func startRecording(
        wavURL: URL,
        deviceID: String?,
        shouldCapture: (@Sendable () -> Bool)? = nil,
        onSampleBuffer: @escaping @Sendable (CMSampleBuffer) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        try lock.withLock {
            // Clean up any existing monitoring or prior recording engine first.
            if let existingState = recordingState {
                _ = try? existingState.wavWriter.finalize()
                recordingState = nil
            }
            teardownEngineLocked()
            mode = .idle

            let newEngine = AVAudioEngine()
            configureInputDevice(on: newEngine, deviceID: deviceID)

            let inputNode = newEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw AudioCaptureError.invalidInputFormat
            }

            guard let wavFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(Mono16kWavWriter.sampleRate),
                channels: AVAudioChannelCount(Mono16kWavWriter.channels),
                interleaved: true
            ),
            let mp4Format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 2,
                interleaved: true
            ),
            let wavConverter = AVAudioConverter(from: inputFormat, to: wavFormat),
            let mp4Converter = AVAudioConverter(from: inputFormat, to: mp4Format) else {
                throw AudioCaptureError.converterCreationFailed
            }

            var formatDesc: CMAudioFormatDescription?
            let descStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: mp4Format.streamDescription,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
            guard descStatus == noErr, let mp4FormatDescription = formatDesc else {
                throw AudioCaptureError.converterCreationFailed
            }

            let wavWriter = try Mono16kWavWriter(url: wavURL)
            let state = RecordingState(
                wavWriter: wavWriter,
                wavConverter: wavConverter,
                wavFormat: wavFormat,
                mp4Converter: mp4Converter,
                mp4Format: mp4Format,
                mp4FormatDescription: mp4FormatDescription,
                shouldCapture: shouldCapture,
                onSampleBuffer: onSampleBuffer,
                onLevel: onLevel
            )

            inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, when in
                self?.handleRecordingTap(buffer: buffer, when: when, state: state)
            }

            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                _ = try? wavWriter.finalize()
                try? FileManager.default.removeItem(at: wavURL)
                throw AudioCaptureError.engineStartFailed(error.localizedDescription)
            }

            engine = newEngine
            recordingState = state
            mode = .recording
        }
    }

    public func setPaused(_ paused: Bool) {
        lock.withLock {
            guard let state = recordingState else { return }
            if state.isPaused != paused {
                state.isPaused = paused
                state.wavWriter.setPaused(paused)
                if !paused {
                    state.needsPTSAnchor = true
                }
            }
        }
    }

    public func stopRecording() -> URL? {
        let stateToFinalize: RecordingState? = lock.withLock {
            guard mode == .recording, let state = recordingState else { return nil }
            teardownEngineLocked()
            recordingState = nil
            mode = .idle
            return state
        }

        guard let state = stateToFinalize else { return nil }
        return try? state.wavWriter.finalize()
    }

    // MARK: - Tap Processing

    private func handleRecordingTap(buffer: AVAudioPCMBuffer, when: AVAudioTime, state: RecordingState) {
        guard buffer.frameLength > 0 else { return }

        let level = Self.computeNormalizedRMS(buffer)
        state.onLevel(level)

        let extraMonitor = lock.withLock { monitorLevelCallback }
        extraMonitor?(level)

        let gateOpen = state.shouldCapture?() ?? true
        let (shouldDrop, shouldAnchor) = lock.withLock { () -> (Bool, Bool) in
            if state.isPaused || !gateOpen {
                state.needsPTSAnchor = true
                return (true, false)
            }
            let a = state.needsPTSAnchor
            if a {
                state.needsPTSAnchor = false
            }
            return (false, a)
        }

        if shouldDrop {
            return
        }

        // 1. Convert & stream to 16 kHz mono Int16 WAV
        if let wavBuffer = Self.convertBuffer(buffer, using: state.wavConverter, targetFormat: state.wavFormat),
           wavBuffer.frameLength > 0,
           let int16Data = wavBuffer.int16ChannelData {
            let samplePtr = UnsafeBufferPointer(start: int16Data[0], count: Int(wavBuffer.frameLength))
            try? state.wavWriter.append(int16Samples: samplePtr)
        }

        // 2. Convert & emit 48 kHz stereo Float32 CMSampleBuffer for MP4 writer
        if let mp4Buffer = Self.convertBuffer(buffer, using: state.mp4Converter, targetFormat: state.mp4Format),
           mp4Buffer.frameLength > 0 {
            let hostPTS: CMTime
            if when.isHostTimeValid {
                hostPTS = CMClockMakeHostTimeFromSystemUnits(when.hostTime)
            } else {
                hostPTS = CMClockGetTime(CMClockGetHostTimeClock())
            }

            let sampleRate = Int32(state.mp4Format.sampleRate)
            let pts: CMTime = lock.withLock {
                if shouldAnchor {
                    state.segmentAnchorHostPTS = hostPTS
                    state.samplesEmittedSinceAnchor = 0
                }
                let expectedPTS = CMTimeAdd(
                    state.segmentAnchorHostPTS,
                    CMTime(value: state.samplesEmittedSinceAnchor, timescale: sampleRate)
                )
                // Gently re-sync if hardware audio clock drifts > 80ms from host clock
                let drift = abs(CMTimeGetSeconds(CMTimeSubtract(hostPTS, expectedPTS)))
                let chosenPTS: CMTime
                if drift.isFinite && drift > 0.08 && hostPTS > expectedPTS {
                    state.segmentAnchorHostPTS = hostPTS
                    state.samplesEmittedSinceAnchor = 0
                    chosenPTS = hostPTS
                } else {
                    chosenPTS = expectedPTS
                }
                state.samplesEmittedSinceAnchor += Int64(mp4Buffer.frameLength)
                return chosenPTS
            }

            if let sampleBuffer = Self.makeSampleBuffer(
                from: mp4Buffer,
                formatDescription: state.mp4FormatDescription,
                pts: pts
            ) {
                state.onSampleBuffer(sampleBuffer)
            }
        }
    }

    private func teardownEngineLocked() {
        if let existing = engine {
            existing.inputNode.removeTap(onBus: 0)
            existing.stop()
            engine = nil
        }
    }

    // MARK: - Audio Helpers

    private static func convertBuffer(
        _ input: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = targetFormat.sampleRate / max(1.0, input.format.sampleRate)
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }

        if error != nil || status == .error {
            return nil
        }
        return output
    }

    private static func makeSampleBuffer(
        from buffer: AVAudioPCMBuffer,
        formatDescription: CMAudioFormatDescription,
        pts: CMTime
    ) -> CMSampleBuffer? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }

        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let byteCount = frameCount * bytesPerFrame
        guard byteCount > 0, let srcData = buffer.audioBufferList.pointee.mBuffers.mData else {
            return nil
        }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            return nil
        }

        let copyStatus = CMBlockBufferReplaceDataBytes(
            with: srcData,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: byteCount
        )
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr else { return nil }
        return sampleBuffer
    }

    private static func computeNormalizedRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        var sumSquares: Double = 0
        if let floatData = buffer.floatChannelData {
            let ptr = floatData[0]
            for i in 0..<frameLength {
                let s = Double(ptr[i])
                sumSquares += s * s
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            let scale = 1.0 / 32768.0
            for i in 0..<frameLength {
                let s = Double(ptr[i]) * scale
                sumSquares += s * s
            }
        } else {
            return 0
        }

        let rms = sqrt(sumSquares / Double(frameLength))
        guard rms > 1e-6 else { return 0 }

        // Map -55 dB ... -6 dB to 0.0 ... 1.0 for natural visual voice metering
        let db = 20.0 * log10(rms)
        let normalized = (db + 55.0) / 49.0
        return Float(min(max(normalized, 0.0), 1.0))
    }

    // MARK: - CoreAudio Device Selection

    private func configureInputDevice(on engine: AVAudioEngine, deviceID: String?) {
        guard let deviceID, !deviceID.isEmpty,
              let coreAudioID = Self.audioDeviceID(forUID: deviceID),
              let audioUnit = engine.inputNode.audioUnit else {
            return
        }
        var mutableID = coreAudioID
        _ = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    private static func defaultInputDeviceUID() -> String? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceUID(for: deviceID)
    }

    private static func audioDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &devices
        ) == noErr else {
            return nil
        }

        for device in devices {
            if deviceUID(for: device) == targetUID && hasInputStreams(device: device) {
                return device
            }
        }
        return nil
    }

    private static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr, let retained = uid else { return nil }
        return retained.takeRetainedValue() as String
    }

    private static func hasInputStreams(device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        return status == noErr && size > 0
    }
}
