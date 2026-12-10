import Foundation
import XCTest
@testable import VideofeedbackCore

final class HallucinationCleanerTests: XCTestCase {
    /// Writes a valid 16 kHz mono 16-bit PCM WAV with sine-wave speech energy only inside `voicedRanges`.
    private func writeSyntheticWav(
        to url: URL,
        duration: TimeInterval,
        voicedRanges: [(start: TimeInterval, end: TimeInterval, amplitude: Double)]
    ) throws {
        let sampleRate = 16_000
        let totalSamples = Int(duration * Double(sampleRate))
        var pcm = Data(capacity: totalSamples * 2)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            var value = 0.0
            for range in voicedRanges where t >= range.start && t <= range.end {
                value += range.amplitude * sin(2.0 * .pi * 440.0 * t)
            }
            let clamped = max(-1.0, min(1.0, value))
            let sample = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: sample) { pcm.append(contentsOf: $0) }
        }

        let dataSize = UInt32(pcm.count)
        let riffSize = UInt32(36 + pcm.count)
        var header = Data()
        header.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize, to: &header)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &header) // PCM chunk size
        appendLE(UInt16(1), to: &header)  // PCM format
        appendLE(UInt16(1), to: &header)  // mono
        appendLE(UInt32(sampleRate), to: &header)
        appendLE(UInt32(sampleRate * 2), to: &header) // byte rate
        appendLE(UInt16(2), to: &header)  // block align
        appendLE(UInt16(16), to: &header) // bits per sample
        header.append(contentsOf: "data".utf8)
        appendLE(dataSize, to: &header)
        header.append(pcm)

        try header.write(to: url, options: [.atomic])
    }

    private func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    func testDropsSilentAudioWindowsAndStripsWhisperBoilerplate() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-cleaner-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Speech energy ONLY in [0.5, 2.5]; pure silence in [3.0, 9.0]
        try writeSyntheticWav(
            to: tempURL,
            duration: 9.0,
            voicedRanges: [(start: 0.5, end: 2.5, amplitude: 0.25)]
        )

        let words: [TranscriptWord] = [
            TranscriptWord(word: "Fix", start: 0.6, end: 0.9),
            TranscriptWord(word: "the", start: 0.95, end: 1.1),
            TranscriptWord(word: "sidebar", start: 1.15, end: 1.6),
            TranscriptWord(word: "padding.", start: 1.65, end: 2.2),
            // Phantom speech on silence
            TranscriptWord(word: "Thank", start: 4.0, end: 4.3),
            TranscriptWord(word: "you.", start: 4.35, end: 4.7),
            TranscriptWord(word: "you", start: 6.0, end: 6.3),
        ]

        let segments: [TranscriptSegment] = [
            TranscriptSegment(text: "Fix the sidebar padding.", start: 0.6, end: 2.2, words: Array(words[0...3])),
            TranscriptSegment(text: "Thank you.", start: 4.0, end: 4.7, words: Array(words[4...5])),
            TranscriptSegment(text: "you", start: 6.0, end: 6.3, words: [words[6]]),
            TranscriptSegment(text: "Phantom text on dead silence", start: 7.0, end: 8.0, words: []),
        ]

        let cleaner = HallucinationCleaner()
        let (cleanSegs, cleanWords) = cleaner.clean(segments: segments, words: words, wavURL: tempURL)

        XCTAssertEqual(cleanSegs.count, 1)
        XCTAssertEqual(cleanSegs[0].text, "Fix the sidebar padding.")
        XCTAssertEqual(cleanWords.map(\.word), ["Fix", "the", "sidebar", "padding."])
    }

    func testStripsClassicBoilerplatePatternsWithoutWav() {
        let cleaner = HallucinationCleaner()
        let segments: [TranscriptSegment] = [
            TranscriptSegment(text: "[BLANK_AUDIO]", start: 0.0, end: 0.5),
            TranscriptSegment(text: "The modal overlaps the header.", start: 1.0, end: 3.0),
            TranscriptSegment(text: "Thank you for watching.", start: 4.0, end: 5.0),
            TranscriptSegment(text: "Thanks for watching!", start: 5.5, end: 6.2),
            TranscriptSegment(text: "Subtitles by the Amara.org community", start: 6.5, end: 7.5),
            TranscriptSegment(text: "[MUSIC]", start: 7.6, end: 8.0),
            TranscriptSegment(text: "(silence)", start: 8.1, end: 8.5),
            TranscriptSegment(text: "MBC 뉴스", start: 8.6, end: 9.0),
            TranscriptSegment(text: "ご視聴ありがとうございました", start: 9.1, end: 9.8),
        ]

        let (cleanSegs, _) = cleaner.clean(segments: segments, words: [], wavURL: nil)
        XCTAssertEqual(cleanSegs.count, 1)
        XCTAssertEqual(cleanSegs[0].text, "The modal overlaps the header.")
    }

    func testCollapsesPathologicalRepeatedPhraseLoops() {
        let cleaner = HallucinationCleaner()
        // 5x repeated 2-word phrase
        let loopWords: [TranscriptWord] = [
            TranscriptWord(word: "Click", start: 0.0, end: 0.2),
            TranscriptWord(word: "here", start: 0.2, end: 0.4),
            TranscriptWord(word: "click", start: 0.4, end: 0.6),
            TranscriptWord(word: "here", start: 0.6, end: 0.8),
            TranscriptWord(word: "click", start: 0.8, end: 1.0),
            TranscriptWord(word: "here", start: 1.0, end: 1.2),
            TranscriptWord(word: "click", start: 1.2, end: 1.4),
            TranscriptWord(word: "here", start: 1.4, end: 1.6),
            TranscriptWord(word: "click", start: 1.6, end: 1.8),
            TranscriptWord(word: "here.", start: 1.8, end: 2.0),
            TranscriptWord(word: "Now", start: 2.2, end: 2.4),
            TranscriptWord(word: "save.", start: 2.4, end: 2.7),
        ]

        let segment = TranscriptSegment(
            text: loopWords.map(\.word).joined(separator: " "),
            start: 0.0,
            end: 2.7,
            words: loopWords
        )

        let (cleanSegs, cleanWords) = cleaner.clean(segments: [segment], words: loopWords, wavURL: nil)
        XCTAssertEqual(cleanSegs.count, 2)
        XCTAssertEqual(cleanSegs[0].text, "Click here.")
        XCTAssertEqual(cleanSegs[1].text, "Now save.")
        XCTAssertEqual(cleanWords.count, 4)
    }

    func testRebuildsSentenceSegmentsUsingPunctuationAndPauseGaps() {
        let cleaner = HallucinationCleaner()
        let words: [TranscriptWord] = [
            TranscriptWord(word: "Open", start: 0.0, end: 0.3),
            TranscriptWord(word: "settings.", start: 0.35, end: 0.7),
            TranscriptWord(word: "Why", start: 0.8, end: 1.0),
            TranscriptWord(word: "is", start: 1.05, end: 1.2),
            TranscriptWord(word: "it", start: 1.25, end: 1.35),
            TranscriptWord(word: "slow?", start: 1.4, end: 1.8),
            // > 0.9s natural pause gap without terminal punctuation before it -> splits!
            TranscriptWord(word: "Check", start: 2.0, end: 2.3),
            TranscriptWord(word: "this", start: 2.35, end: 2.55),
            TranscriptWord(word: "tab", start: 2.6, end: 2.8),
            TranscriptWord(word: "Also", start: 4.1, end: 4.4),
            TranscriptWord(word: "fix", start: 4.45, end: 4.7),
            TranscriptWord(word: "alignment!", start: 4.75, end: 5.1),
        ]

        let singleBlob = TranscriptSegment(
            text: words.map(\.word).joined(separator: " "),
            start: 0.0,
            end: 5.1,
            words: words
        )

        let (cleanSegs, cleanWords) = cleaner.clean(segments: [singleBlob], words: words, wavURL: nil)
        XCTAssertEqual(cleanSegs.count, 4)
        XCTAssertEqual(cleanSegs[0].text, "Open settings.")
        XCTAssertEqual(cleanSegs[1].text, "Why is it slow?")
        XCTAssertEqual(cleanSegs[2].text, "Check this tab")
        XCTAssertEqual(cleanSegs[3].text, "Also fix alignment!")
        XCTAssertEqual(cleanWords.count, words.count)
    }
}
