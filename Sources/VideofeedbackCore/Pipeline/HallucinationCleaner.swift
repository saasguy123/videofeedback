import AVFoundation
import Foundation

public struct AudioWAVMetrics: Sendable {
    public let sampleRate: Double
    public let duration: TimeInterval
    public let overallRMS: Float
    public let peakWindowRMS: Float

    public init(sampleRate: Double, duration: TimeInterval, overallRMS: Float, peakWindowRMS: Float) {
        self.sampleRate = sampleRate
        self.duration = duration
        self.overallRMS = overallRMS
        self.peakWindowRMS = peakWindowRMS
    }
}

public struct HallucinationCleaner: Sendable {
    public let silenceRMSThreshold: Float
    public let lowEnergyRMSThreshold: Float
    public let pauseSplitGap: TimeInterval

    public init(
        silenceRMSThreshold: Float = 0.0045,
        lowEnergyRMSThreshold: Float = 0.015,
        pauseSplitGap: TimeInterval = 0.9
    ) {
        self.silenceRMSThreshold = silenceRMSThreshold
        self.lowEnergyRMSThreshold = lowEnergyRMSThreshold
        self.pauseSplitGap = pauseSplitGap
    }

    public func clean(
        segments: [TranscriptSegment],
        words: [TranscriptWord],
        wavURL: URL?
    ) -> (segments: [TranscriptSegment], words: [TranscriptWord]) {
        let audio = wavURL.flatMap { Self.loadMonoSamples(from: $0) }

        let allWords: [TranscriptWord] = {
            if !words.isEmpty {
                return words.sorted { lhs, rhs in
                    lhs.start != rhs.start ? lhs.start < rhs.start : lhs.end < rhs.end
                }
            }
            return segments.flatMap(\.words).sorted { lhs, rhs in
                lhs.start != rhs.start ? lhs.start < rhs.start : lhs.end < rhs.end
            }
        }()

        let inputSegments: [TranscriptSegment] = {
            if !segments.isEmpty {
                return segments.sorted { lhs, rhs in
                    lhs.start != rhs.start ? lhs.start < rhs.start : lhs.end < rhs.end
                }
            }
            if !allWords.isEmpty {
                return Self.buildSentenceSegments(from: allWords, pauseSplitGap: pauseSplitGap)
            }
            return []
        }()

        guard !inputSegments.isEmpty else {
            return ([], [])
        }

        // First pass: strip noise tags, remove unambiguous boilerplate & silence-window segments
        var candidateSegments: [TranscriptSegment] = []
        candidateSegments.reserveCapacity(inputSegments.count)

        for seg in inputSegments {
            let strippedText = Self.stripInlineNoiseTags(from: seg.text)
            let collapsedText = Self.collapseRepeatedPhrases(in: strippedText)
            let trimmed = collapsedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Drop strong Whisper/ASR boilerplate hallucinations unconditionally
            if Self.isStrongBoilerplateHallucination(trimmed) {
                continue
            }

            // If WAV audio is available, drop pure silence windows unconditionally
            // and drop soft hallucinations in low-energy windows
            if let audio {
                let winStart = max(0.0, seg.start - 0.1)
                let winEnd = max(winStart + 0.05, seg.end + 0.1)
                let peakWindowRMS = audio.maxSubwindowRMS(from: winStart, to: winEnd, subwindowSeconds: 0.15)
                if peakWindowRMS < silenceRMSThreshold {
                    continue
                }
                if peakWindowRMS < lowEnergyRMSThreshold && Self.isSoftSilenceHallucination(trimmed) {
                    continue
                }
            }

            var updated = seg
            updated.text = trimmed
            candidateSegments.append(updated)
        }

        // Second pass (when no WAV energy check available, or for isolated soft hallucinations)
        var keptSegments: [TranscriptSegment] = []
        keptSegments.reserveCapacity(candidateSegments.count)

        for (index, seg) in candidateSegments.enumerated() {
            if Self.isSoftSilenceHallucination(seg.text) {
                let prevGap: TimeInterval = index > 0
                    ? (seg.start - candidateSegments[index - 1].end)
                    : .infinity
                let nextGap: TimeInterval = index + 1 < candidateSegments.count
                    ? (candidateSegments[index + 1].start - seg.end)
                    : .infinity
                let isIsolated = candidateSegments.count == 1 || (prevGap > 1.2 && nextGap > 1.2)
                if audio == nil {
                    // Without WAV verification, strip isolated soft hallucinations (e.g. trailing "Thank you.", lone "you")
                    let normalized = Self.normalizeForMatching(seg.text)
                    if isIsolated || normalized == "you" || normalized == "thank you" {
                        continue
                    }
                }
            }
            keptSegments.append(seg)
        }

        guard !keptSegments.isEmpty else {
            return ([], [])
        }

        // Filter words to match kept segments and rebuild clean sentence-level segments
        if !allWords.isEmpty {
            var filteredWords: [TranscriptWord] = []
            filteredWords.reserveCapacity(allWords.count)

            for word in allWords {
                let cleanedWord = Self.stripInlineNoiseTags(from: word.word)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanedWord.isEmpty else { continue }

                let midpoint = (word.start + word.end) * 0.5
                let matchesKept = keptSegments.contains { seg in
                    midpoint >= (seg.start - 0.15) && midpoint <= (seg.end + 0.15)
                }
                if matchesKept {
                    var copy = word
                    copy.word = cleanedWord
                    filteredWords.append(copy)
                }
            }

            let dedupedWords = Self.collapseRepeatedWordLoops(in: filteredWords)
            if !dedupedWords.isEmpty {
                let rebuilt = Self.buildSentenceSegments(from: dedupedWords, pauseSplitGap: pauseSplitGap)
                    .filter { seg in
                        let t = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return false }
                        if Self.isStrongBoilerplateHallucination(t) { return false }
                        if let audio {
                            let rms = audio.maxSubwindowRMS(
                                from: max(0.0, seg.start - 0.1),
                                to: max(seg.start + 0.05, seg.end + 0.1),
                                subwindowSeconds: 0.15
                            )
                            if rms < silenceRMSThreshold { return false }
                            if rms < lowEnergyRMSThreshold && Self.isSoftSilenceHallucination(t) { return false }
                        }
                        return true
                    }
                let finalWords = rebuilt.flatMap(\.words)
                return (rebuilt, finalWords)
            }
        }

        // Fallback when word timestamps are unavailable: split multi-sentence segments cleanly
        let splitSegments = keptSegments.flatMap { Self.splitSegmentIntoSentences($0) }
        return (splitSegments, [])
    }

    // MARK: - Sentence Reconstruction

    public static func buildSentenceSegments(
        from words: [TranscriptWord],
        pauseSplitGap: TimeInterval = 0.9
    ) -> [TranscriptSegment] {
        guard !words.isEmpty else { return [] }

        let sorted = words.sorted { lhs, rhs in
            lhs.start != rhs.start ? lhs.start < rhs.start : lhs.end < rhs.end
        }

        var segments: [TranscriptSegment] = []
        var buffer: [TranscriptWord] = []

        func flush() {
            guard let first = buffer.first, let last = buffer.last else { return }
            let text = joinWords(buffer)
            if !text.isEmpty {
                segments.append(
                    TranscriptSegment(
                        text: text,
                        start: first.start,
                        end: max(last.end, first.start),
                        words: buffer
                    )
                )
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for word in sorted {
            if let previous = buffer.last {
                let gap = word.start - previous.end
                if gap > pauseSplitGap || (buffer.count >= 45 && gap > 0.35) {
                    flush()
                }
            }

            buffer.append(word)

            if isSentenceEndingToken(word.word) {
                flush()
            }
        }

        flush()
        return segments
    }

    public static func joinWords(_ words: [TranscriptWord]) -> String {
        var result = ""
        let attachLeft: Set<Character> = [".", ",", "?", "!", ";", ":", "%", ")", "]"]
        for item in words {
            let token = item.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            if result.isEmpty {
                result = token
            } else if let firstChar = token.first, attachLeft.contains(firstChar), token.count == 1 {
                result += token
            } else {
                result += " " + token
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
        "vs.", "etc.", "e.g.", "i.e.", "fig.", "no.", "inc.", "ltd."
    ]

    private static func isSentenceEndingToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lower = trimmed.lowercased()
        if abbreviations.contains(lower) {
            return false
        }

        let strippedQuotes = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]"))
        guard let last = strippedQuotes.last else { return false }
        return last == "." || last == "?" || last == "!"
    }

    private static func splitSegmentIntoSentences(_ segment: TranscriptSegment) -> [TranscriptSegment] {
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        let rawTokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard rawTokens.count > 1 else {
            return [segment]
        }

        var sentences: [String] = []
        var current: [String] = []

        for token in rawTokens {
            current.append(token)
            if isSentenceEndingToken(token) {
                sentences.append(current.joined(separator: " "))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            sentences.append(current.joined(separator: " "))
        }

        guard sentences.count > 1 else {
            return [segment]
        }

        let totalChars = max(1, sentences.reduce(0) { $0 + $1.count })
        let totalSpan = max(0.0, segment.end - segment.start)
        var cursor = segment.start
        var output: [TranscriptSegment] = []

        for (idx, sentence) in sentences.enumerated() {
            let isLast = idx == sentences.count - 1
            let share = totalSpan * (Double(sentence.count) / Double(totalChars))
            let endTime = isLast ? segment.end : (cursor + share)
            output.append(
                TranscriptSegment(
                    text: sentence,
                    start: cursor,
                    end: max(endTime, cursor),
                    words: []
                )
            )
            cursor = endTime
        }
        return output
    }

    // MARK: - Repetition Loop Collapse

    public static func collapseRepeatedPhrases(in text: String) -> String {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 4 else { return text }

        let collapsed = collapseRepeatedTokens(tokens, minRepeats: 4, maxNGram: 8)
        return collapsed.joined(separator: " ")
    }

    public static func collapseRepeatedWordLoops(
        in words: [TranscriptWord],
        minRepeats: Int = 4,
        maxNGram: Int = 8
    ) -> [TranscriptWord] {
        guard words.count >= minRepeats else { return words }

        var current = words
        var changed = true

        while changed {
            changed = false
            var out: [TranscriptWord] = []
            out.reserveCapacity(current.count)
            var i = 0

            while i < current.count {
                var matchedRun = false
                let maxN = min(maxNGram, (current.count - i) / minRepeats)

                if maxN >= 1 {
                    for n in 1...maxN {
                        let baseSlice = (0..<n).map { normalizeWordToken(current[i + $0].word) }
                        guard !baseSlice.allSatisfy(\.isEmpty) else { continue }

                        var repeats = 1
                        while i + (repeats + 1) * n <= current.count {
                            var same = true
                            for offset in 0..<n {
                                if normalizeWordToken(current[i + repeats * n + offset].word) != baseSlice[offset] {
                                    same = false
                                    break
                                }
                            }
                            if same {
                                repeats += 1
                            } else {
                                break
                            }
                        }

                        if repeats >= minRepeats {
                            var kept = Array(current[i..<(i + n)])
                            // Preserve sentence-ending punctuation if present on the last repeated copy
                            let lastToken = current[i + repeats * n - 1].word
                            if let lastIdx = kept.indices.last,
                               !isSentenceEndingToken(kept[lastIdx].word),
                               let punct = lastToken.last,
                               (punct == "." || punct == "?" || punct == "!")
                            {
                                kept[lastIdx].word += String(punct)
                            }
                            out.append(contentsOf: kept)
                            i += repeats * n
                            changed = true
                            matchedRun = true
                            break
                        }
                    }
                }

                if !matchedRun {
                    out.append(current[i])
                    i += 1
                }
            }

            current = out
        }

        return current
    }

    private static func collapseRepeatedTokens(
        _ tokens: [String],
        minRepeats: Int,
        maxNGram: Int
    ) -> [String] {
        var current = tokens
        var changed = true

        while changed {
            changed = false
            var out: [String] = []
            out.reserveCapacity(current.count)
            var i = 0

            while i < current.count {
                var matchedRun = false
                let maxN = min(maxNGram, (current.count - i) / minRepeats)

                if maxN >= 1 {
                    for n in 1...maxN {
                        let baseSlice = (0..<n).map { normalizeWordToken(current[i + $0]) }
                        guard !baseSlice.allSatisfy(\.isEmpty) else { continue }

                        var repeats = 1
                        while i + (repeats + 1) * n <= current.count {
                            var same = true
                            for offset in 0..<n {
                                if normalizeWordToken(current[i + repeats * n + offset]) != baseSlice[offset] {
                                    same = false
                                    break
                                }
                            }
                            if same {
                                repeats += 1
                            } else {
                                break
                            }
                        }

                        if repeats >= minRepeats {
                            var kept = Array(current[i..<(i + n)])
                            let lastToken = current[i + repeats * n - 1]
                            if let lastIdx = kept.indices.last,
                               !isSentenceEndingToken(kept[lastIdx]),
                               let punct = lastToken.last,
                               (punct == "." || punct == "?" || punct == "!")
                            {
                                kept[lastIdx] += String(punct)
                            }
                            out.append(contentsOf: kept)
                            i += repeats * n
                            changed = true
                            matchedRun = true
                            break
                        }
                    }
                }

                if !matchedRun {
                    out.append(current[i])
                    i += 1
                }
            }

            current = out
        }

        return current
    }

    // MARK: - Hallucination Pattern Matching

    private static let noiseTagPatterns: [String] = [
        #"\[(?i:blank[_\s]?audio|music|silence|applause|laughter|inaudible|no[_\s]?speech|sound|noise)\]"#,
        #"\((?i:blank[_\s]?audio|music|silence|applause|laughter|inaudible|no[_\s]?speech)\)"#,
        #"[♪♫]+"#
    ]

    private static func stripInlineNoiseTags(from text: String) -> String {
        var cleaned = text
        for pattern in noiseTagPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: " ")
            }
        }
        return cleaned
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let strongExactHallucinations: Set<String> = [
        "thank you for watching",
        "thanks for watching",
        "thank you so much for watching",
        "thanks so much for watching",
        "thank you for listening",
        "thanks for listening",
        "please subscribe",
        "like and subscribe",
        "dont forget to subscribe",
        "do not forget to subscribe",
        "see you in the next video",
        "see you next time",
        "mbc 뉴스",
        "mbc뉴스",
        "ご視聴ありがとうございました",
        "ご視聴ありがとうございます",
        "チャンネル登録よろしくお願いします",
        "soustitres",
        "sous titres",
    ]

    private static let strongPrefixOrSubstringMarkers: [String] = [
        "subtitles by",
        "captions by",
        "captioned by",
        "transcribed by",
        "amara org",
        "amara.org",
        "untertitel der amara",
        "untertitel von",
        "mbc 뉴스",
        "mbc뉴스",
        "ご視聴ありがとうございました",
        "sous-titres réalisés",
        "soustitres realises",
    ]

    private static let softSilenceHallucinations: Set<String> = [
        "thank you",
        "thank you very much",
        "thank you so much",
        "thanks",
        "you",
        "bye",
        "bye bye",
        "uh",
        "um",
        "hmm",
        "hm",
    ]

    private static func isStrongBoilerplateHallucination(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.isEmpty { return true }

        let normalized = normalizeForMatching(text)
        if normalized.isEmpty { return true }

        if strongExactHallucinations.contains(normalized) {
            return true
        }
        for marker in strongPrefixOrSubstringMarkers {
            if lower.contains(marker) || normalized.contains(marker) {
                return true
            }
        }
        return false
    }

    private static func isSoftSilenceHallucination(_ text: String) -> Bool {
        let normalized = normalizeForMatching(text)
        return softSilenceHallucinations.contains(normalized)
    }

    private static func normalizeForMatching(_ text: String) -> String {
        let lower = text.lowercased()
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(lower.unicodeScalars.count)
        var lastWasSpace = true

        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
                lastWasSpace = false
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "-" {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            }
        }
        return String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeWordToken(_ token: String) -> String {
        let trimmed = token.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        return trimmed
    }

    // MARK: - Fast WAV PCM Reader & RMS Energy Analysis

    public static func audioMetrics(for wavURL: URL) -> AudioWAVMetrics? {
        guard let samples = loadMonoSamples(from: wavURL) else { return nil }
        return AudioWAVMetrics(
            sampleRate: samples.sampleRate,
            duration: samples.duration,
            overallRMS: samples.overallRMS,
            peakWindowRMS: samples.maxSubwindowRMS(from: 0, to: samples.duration, subwindowSeconds: 0.2)
        )
    }

    private struct MonoAudioBuffer {
        let sampleRate: Double
        let samples: [Float]

        var duration: TimeInterval {
            guard sampleRate > 0 else { return 0 }
            return Double(samples.count) / sampleRate
        }

        var overallRMS: Float {
            rms(fromSample: 0, toSample: samples.count)
        }

        func rms(from start: TimeInterval, to end: TimeInterval) -> Float {
            guard sampleRate > 0, !samples.isEmpty else { return 0 }
            let s = max(0, min(samples.count, Int((start * sampleRate).rounded(.down))))
            let e = max(s, min(samples.count, Int((end * sampleRate).rounded(.up))))
            return rms(fromSample: s, toSample: e)
        }

        func maxSubwindowRMS(from start: TimeInterval, to end: TimeInterval, subwindowSeconds: Double) -> Float {
            guard sampleRate > 0, !samples.isEmpty else { return 0 }
            let s = max(0, min(samples.count, Int((start * sampleRate).rounded(.down))))
            let e = max(s, min(samples.count, Int((end * sampleRate).rounded(.up))))
            guard e > s else { return 0 }

            let winLen = max(1, Int((subwindowSeconds * sampleRate).rounded()))
            if e - s <= winLen {
                return rms(fromSample: s, toSample: e)
            }

            let step = max(1, winLen / 2)
            var peak: Float = 0
            var pos = s
            while pos < e {
                let endPos = min(e, pos + winLen)
                let val = rms(fromSample: pos, toSample: endPos)
                if val > peak {
                    peak = val
                }
                if endPos == e { break }
                pos += step
            }
            return peak
        }

        private func rms(fromSample start: Int, toSample end: Int) -> Float {
            guard end > start else { return 0 }
            var sumSq: Double = 0
            for idx in start..<end {
                let v = Double(samples[idx])
                sumSq += v * v
            }
            return Float(sqrt(sumSq / Double(end - start)))
        }
    }

    private static func loadMonoSamples(from url: URL) -> MonoAudioBuffer? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let parsed = parseRIFFWAV(at: url) {
            return parsed
        }
        return loadViaAVAudioFile(at: url)
    }

    private static func parseRIFFWAV(at url: URL) -> MonoAudioBuffer? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count >= 44 else {
            return nil
        }

        let riff = String(data: data[0..<4], encoding: .ascii)
        let wave = String(data: data[8..<12], encoding: .ascii)
        guard riff == "RIFF", wave == "WAVE" else { return nil }

        var offset = 12
        var audioFormat: UInt16 = 0
        var numChannels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var dataRange: Range<Int>?

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = min(data.count, payloadStart + chunkSize)

            if chunkID == "fmt " && chunkSize >= 16 && payloadStart + 16 <= data.count {
                audioFormat = readUInt16LE(data, at: payloadStart)
                numChannels = readUInt16LE(data, at: payloadStart + 2)
                sampleRate = readUInt32LE(data, at: payloadStart + 4)
                bitsPerSample = readUInt16LE(data, at: payloadStart + 14)
            } else if chunkID == "data" {
                dataRange = payloadStart..<payloadEnd
                break
            }

            offset = payloadStart + chunkSize + (chunkSize % 2)
        }

        guard let range = dataRange,
              sampleRate > 0,
              numChannels > 0,
              (audioFormat == 1 && bitsPerSample == 16) || (audioFormat == 3 && bitsPerSample == 32)
        else {
            return nil
        }

        let channels = Int(numChannels)
        let bytesPerSample = Int(bitsPerSample / 8)
        let frameStride = channels * bytesPerSample
        let totalFrames = (range.upperBound - range.lowerBound) / frameStride
        guard totalFrames > 0 else {
            return MonoAudioBuffer(sampleRate: Double(sampleRate), samples: [])
        }

        var mono = [Float](repeating: 0, count: totalFrames)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let startPtr = base.advanced(by: range.lowerBound)

            if audioFormat == 1 && bitsPerSample == 16 {
                let scale: Float = 1.0 / 32768.0
                if channels == 1 {
                    for frame in 0..<totalFrames {
                        let sample = startPtr.loadUnaligned(fromByteOffset: frame * 2, as: Int16.self).littleEndian
                        mono[frame] = Float(sample) * scale
                    }
                } else {
                    let invCh = 1.0 / Float(channels)
                    for frame in 0..<totalFrames {
                        var sum: Float = 0
                        for ch in 0..<channels {
                            let byteOff = (frame * channels + ch) * 2
                            let sample = startPtr.loadUnaligned(fromByteOffset: byteOff, as: Int16.self).littleEndian
                            sum += Float(sample) * scale
                        }
                        mono[frame] = sum * invCh
                    }
                }
            } else if audioFormat == 3 && bitsPerSample == 32 {
                let invCh = 1.0 / Float(channels)
                for frame in 0..<totalFrames {
                    var sum: Float = 0
                    for ch in 0..<channels {
                        let byteOff = (frame * channels + ch) * 4
                        let bits = startPtr.loadUnaligned(fromByteOffset: byteOff, as: UInt32.self).littleEndian
                        sum += Float(bitPattern: bits)
                    }
                    mono[frame] = sum * invCh
                }
            }
        }

        return MonoAudioBuffer(sampleRate: Double(sampleRate), samples: mono)
    }

    private static func loadViaAVAudioFile(at url: URL) -> MonoAudioBuffer? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else {
            return MonoAudioBuffer(sampleRate: format.sampleRate, samples: [])
        }
        do {
            try file.read(into: buffer)
        } catch {
            return nil
        }

        guard let floatData = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        guard frames > 0, channels > 0 else {
            return MonoAudioBuffer(sampleRate: format.sampleRate, samples: [])
        }

        var mono = [Float](repeating: 0, count: frames)
        let invCh = 1.0 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            for ch in 0..<channels {
                sum += floatData[ch][i]
            }
            mono[i] = sum * invCh
        }
        return MonoAudioBuffer(sampleRate: format.sampleRate, samples: mono)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
