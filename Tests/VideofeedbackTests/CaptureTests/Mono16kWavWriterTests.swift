import AVFoundation
import Foundation
import XCTest
@testable import VideofeedbackCore

final class Mono16kWavWriterTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Mono16kWavWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testWavHeaderFormatAndExactByteCount() throws {
        let wavURL = tempDir.appendingPathComponent("test_16k.wav")
        let writer = try Mono16kWavWriter(url: wavURL)

        // Write 1.5 seconds of 440 Hz sine wave at 16 kHz (24,000 Int16 samples = 48,000 bytes)
        let sampleCount = 24_000
        var samples = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / 16_000.0
            samples[i] = Int16(sin(phase) * 16_000.0)
        }

        try writer.append(samples: samples)
        XCTAssertEqual(writer.dataBytesWritten, UInt64(sampleCount * 2))
        XCTAssertEqual(writer.durationSeconds, 1.5, accuracy: 0.0001)

        let finalizedURL = try writer.finalize()
        XCTAssertEqual(finalizedURL, wavURL)

        // Calling finalize twice must be idempotent and leave header intact
        _ = try writer.finalize()

        let fileData = try Data(contentsOf: wavURL)
        let expectedDataBytes = UInt32(sampleCount * 2)
        XCTAssertEqual(fileData.count, 44 + Int(expectedDataBytes))

        // Verify RIFF/WAVE header fields
        XCTAssertEqual(String(data: fileData[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(readUInt32LE(fileData, offset: 4), 36 + expectedDataBytes)
        XCTAssertEqual(String(data: fileData[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: fileData[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(readUInt32LE(fileData, offset: 16), 16)       // PCM fmt chunk size
        XCTAssertEqual(readUInt16LE(fileData, offset: 20), 1)        // AudioFormat = PCM
        XCTAssertEqual(readUInt16LE(fileData, offset: 22), 1)        // Mono (1 channel)
        XCTAssertEqual(readUInt32LE(fileData, offset: 24), 16_000)   // 16 kHz
        XCTAssertEqual(readUInt32LE(fileData, offset: 28), 32_000)   // ByteRate = 16000 * 1 * 2
        XCTAssertEqual(readUInt16LE(fileData, offset: 32), 2)        // BlockAlign = 2
        XCTAssertEqual(readUInt16LE(fileData, offset: 34), 16)       // 16-bit PCM
        XCTAssertEqual(String(data: fileData[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(readUInt32LE(fileData, offset: 40), expectedDataBytes)

        // Verify AVAudioFile reads the written WAV cleanly with exact length & format
        let audioFile = try AVAudioFile(forReading: wavURL)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 1)
        XCTAssertEqual(audioFile.length, AVAudioFramePosition(sampleCount))
    }

    func testPauseExcludesAudioDataFromWav() throws {
        let wavURL = tempDir.appendingPathComponent("paused_16k.wav")
        let writer = try Mono16kWavWriter(url: wavURL)

        let chunkA = [Int16](repeating: 1000, count: 1_600)  // 0.1s
        let chunkB = [Int16](repeating: 9999, count: 8_000)  // 0.5s (during pause — must be ignored)
        let chunkC = [Int16](repeating: -2000, count: 3_200) // 0.2s

        try writer.append(samples: chunkA)

        writer.setPaused(true)
        XCTAssertTrue(writer.isPaused)
        try writer.append(samples: chunkB)
        try writer.append(pcmData: Data([0x12, 0x34, 0x56, 0x78]))

        writer.setPaused(false)
        XCTAssertFalse(writer.isPaused)
        try writer.append(samples: chunkC)

        try writer.finalize()

        let expectedSamples = chunkA.count + chunkC.count // 4,800 samples = 0.3s
        let expectedBytes = UInt32(expectedSamples * 2)

        XCTAssertEqual(writer.dataBytesWritten, UInt64(expectedBytes))
        XCTAssertEqual(writer.durationSeconds, 0.3, accuracy: 0.0001)

        let fileData = try Data(contentsOf: wavURL)
        XCTAssertEqual(fileData.count, 44 + Int(expectedBytes))
        XCTAssertEqual(readUInt32LE(fileData, offset: 4), 36 + expectedBytes)
        XCTAssertEqual(readUInt32LE(fileData, offset: 40), expectedBytes)

        // Verify exact sample payload contains A followed immediately by C (zero samples from B)
        let payload = fileData.subdata(in: 44..<fileData.count)
        let decodedSamples: [Int16] = payload.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            return ptr.map { Int16(littleEndian: $0) }
        }
        XCTAssertEqual(decodedSamples.count, expectedSamples)
        XCTAssertEqual(Array(decodedSamples.prefix(chunkA.count)), chunkA)
        XCTAssertEqual(Array(decodedSamples.suffix(chunkC.count)), chunkC)
    }

    // MARK: - Little-Endian Helpers

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let b0 = UInt16(data[offset])
        let b1 = UInt16(data[offset + 1]) << 8
        return b0 | b1
    }
}
