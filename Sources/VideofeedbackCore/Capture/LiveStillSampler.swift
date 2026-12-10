import CoreGraphics
@preconcurrency import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Live in-RAM UI still sampler driven directly by ScreenCaptureKit frames (or CGImages in tests).
/// Uses a fast 64x36 grayscale luma thumbnail + regional tile diffs + 64-bit dHash, waits for UI
/// animations to settle (`settleDelayMs`) before encoding sharp JPEGs, and applies uniform-timeline
/// thinning when `maxInRamStills` is reached so hour-long sessions keep capturing through the end.
public final class LiveStillSampler: @unchecked Sendable {
    private static let thumbWidth = 64
    private static let thumbHeight = 36
    private static let tileCols = 8
    private static let tileRows = 6
    private static let tileWidth = 8   // 64 / 8
    private static let tileHeight = 6  // 36 / 6
    private static let maxLongEdge: CGFloat = 1920
    private static let jpegQuality: CGFloat = 0.85

    private struct FrameDiff {
        let meanDiff: Double
        let maxTileDiff: Double

        var effectiveScore: Double {
            min(1.0, max(meanDiff, maxTileDiff * 0.45))
        }
    }

    private let lock = NSLock()

    public let settleDelaySeconds: TimeInterval
    public let changeThreshold: Double
    public let minIntervalSeconds: TimeInterval
    public let periodicIntervalSeconds: TimeInterval
    public let maxInRamStills: Int
    private let maxSettleWaitSeconds: TimeInterval = 1.2

    private var stills: [CapturedStill] = []
    private var lastCapturedLuma: [UInt8]?
    private var lastCapturedTimestamp: TimeInterval = -.infinity

    private var lastFrameLuma: [UInt8]?
    private var lastFrameTimestamp: TimeInterval = -.infinity

    private var pendingTrigger: StillTrigger?
    private var pendingStartedAt: TimeInterval = 0
    private var lastChangeOrInteractionAt: TimeInterval = 0
    private var pendingContext: ContextEvent?

    public init(
        settleDelayMs: Int = 340,
        changeThreshold: Double = 0.012,
        minIntervalSeconds: TimeInterval = 0.25,
        periodicIntervalSeconds: TimeInterval = 8.0,
        maxInRamStills: Int = 600
    ) {
        self.settleDelaySeconds = max(0.05, TimeInterval(settleDelayMs) / 1000.0)
        self.changeThreshold = max(0.001, changeThreshold)
        self.minIntervalSeconds = max(0.0, minIntervalSeconds)
        self.periodicIntervalSeconds = max(0.5, periodicIntervalSeconds)
        self.maxInRamStills = max(4, maxInRamStills)
    }

    public var capturedCount: Int {
        lock.withLock { stills.count }
    }

    public var hasPendingCapture: Bool {
        lock.withLock { pendingTrigger != nil }
    }

    public func noteInteraction(kind: ContextEventKind, timestamp: TimeInterval, event: ContextEvent) {
        let mappedTrigger: StillTrigger?
        switch kind {
        case .click, .rightClick:
            mappedTrigger = .clickSettled
        case .scroll:
            mappedTrigger = .scrollSettled
        case .appSwitch:
            mappedTrigger = .visualChange
        case .keyPress, .stillCaptured:
            mappedTrigger = nil
        }

        guard let trigger = mappedTrigger else { return }

        lock.withLock {
            if let existing = pendingTrigger {
                pendingTrigger = Self.higherPriority(existing, trigger)
                lastChangeOrInteractionAt = max(lastChangeOrInteractionAt, timestamp)
                if event.clickedElement != nil || pendingContext?.clickedElement == nil {
                    pendingContext = event
                }
            } else {
                pendingTrigger = trigger
                pendingStartedAt = timestamp
                lastChangeOrInteractionAt = timestamp
                pendingContext = event
            }
        }
    }

    @discardableResult
    public func processFrame(_ pixelBuffer: CVPixelBuffer, timestamp: TimeInterval, context: ContextEvent) -> Bool {
        guard let luma = Self.extractLumaThumbnail(from: pixelBuffer) else {
            return false
        }
        return processThumbnail(
            luma: luma,
            timestamp: timestamp,
            context: context,
            encodeJPEG: { Self.encodePixelBufferToJPEG(pixelBuffer) }
        )
    }

    @discardableResult
    public func processCGImage(_ image: CGImage, timestamp: TimeInterval, context: ContextEvent) -> Bool {
        guard let luma = Self.extractLumaThumbnail(from: image) else {
            return false
        }
        return processThumbnail(
            luma: luma,
            timestamp: timestamp,
            context: context,
            encodeJPEG: { Self.encodeCGImageToJPEG(image) }
        )
    }

    public func finalizeAndCollect(
        finalPixelBuffer: CVPixelBuffer?,
        timestamp: TimeInterval,
        context: ContextEvent
    ) -> [CapturedStill] {
        if let pixelBuffer = finalPixelBuffer,
           let luma = Self.extractLumaThumbnail(from: pixelBuffer) {
            finalizeWithThumbnail(
                luma: luma,
                timestamp: timestamp,
                context: context,
                encodeJPEG: { Self.encodePixelBufferToJPEG(pixelBuffer) }
            )
        }
        return lock.withLock { stills }
    }

    public func finalizeAndCollect(
        finalCGImage: CGImage?,
        timestamp: TimeInterval,
        context: ContextEvent
    ) -> [CapturedStill] {
        if let image = finalCGImage,
           let luma = Self.extractLumaThumbnail(from: image) {
            finalizeWithThumbnail(
                luma: luma,
                timestamp: timestamp,
                context: context,
                encodeJPEG: { Self.encodeCGImageToJPEG(image) }
            )
        }
        return lock.withLock { stills }
    }

    // MARK: - Core Decision State Machine

    private func processThumbnail(
        luma: [UInt8],
        timestamp: TimeInterval,
        context: ContextEvent,
        encodeJPEG: () -> (data: Data, width: Int, height: Int)?
    ) -> Bool {
        let decision: (trigger: StillTrigger, diffScore: Double, mergedContext: ContextEvent)? = lock.withLock {
            // 1. First frame is always captured immediately
            if stills.isEmpty {
                lastFrameLuma = luma
                lastFrameTimestamp = timestamp
                return (.initial, 1.0, context)
            }

            let prevFrame = lastFrameLuma ?? luma
            let capturedRef = lastCapturedLuma ?? luma

            let diffFromPrev = Self.computeDiff(luma, prevFrame)
            let diffFromCaptured = Self.computeDiff(luma, capturedRef)

            lastFrameLuma = luma
            lastFrameTimestamp = timestamp

            let isMoving = isFrameMoving(diffFromPrev)
            let hasVisualChange = isSignificantlyChanged(diffFromCaptured)

            if isMoving {
                if pendingTrigger == nil {
                    if hasVisualChange {
                        pendingTrigger = .visualChange
                        pendingStartedAt = timestamp
                        lastChangeOrInteractionAt = timestamp
                        pendingContext = context
                    }
                } else {
                    // Animation or scroll is still progressing; push out the settle deadline
                    lastChangeOrInteractionAt = max(lastChangeOrInteractionAt, timestamp)
                }
            } else if pendingTrigger == nil && hasVisualChange {
                // Slow gradual drift accumulated past threshold without a single sharp jump
                pendingTrigger = .visualChange
                pendingStartedAt = timestamp
                lastChangeOrInteractionAt = timestamp
                pendingContext = context
            }

            let sinceLastCapture = timestamp - lastCapturedTimestamp

            // 2. Check pending trigger settle-wait or max-wait ceiling
            if let trigger = pendingTrigger {
                let quietDuration = timestamp - lastChangeOrInteractionAt
                let totalPendingWait = timestamp - pendingStartedAt

                let settled = !isMoving && quietDuration >= settleDelaySeconds
                let hitMaxWaitCeiling = totalPendingWait >= maxSettleWaitSeconds

                if (settled || hitMaxWaitCeiling) && sinceLastCapture >= minIntervalSeconds {
                    let shouldCommit: Bool
                    switch trigger {
                    case .visualChange, .scrollSettled:
                        shouldCommit = hasVisualChange
                    case .clickSettled:
                        // Capture click if pixels changed OR if enough time passed to record a pointing click
                        shouldCommit = hasVisualChange || sinceLastCapture >= max(minIntervalSeconds, 1.0)
                    case .initial, .periodic, .final:
                        shouldCommit = true
                    }

                    if shouldCommit {
                        let merged = Self.mergeContext(live: context, pending: pendingContext)
                        if settled {
                            pendingTrigger = nil
                            pendingContext = nil
                        } else {
                            // Mid-animation ceiling capture: keep watching until motion actually stops
                            pendingStartedAt = timestamp
                        }
                        return (trigger, diffFromCaptured.effectiveScore, merged)
                    } else if settled {
                        // Transient change reverted back to previously captured UI before settling
                        pendingTrigger = nil
                        pendingContext = nil
                    }
                }
            }

            // 3. Periodic heartbeat coverage during long static narration
            if pendingTrigger == nil && sinceLastCapture >= periodicIntervalSeconds {
                return (.periodic, diffFromCaptured.effectiveScore, context)
            }

            return nil
        }

        guard let decision else { return false }
        guard let encoded = encodeJPEG() else { return false }

        let hash = Self.computeDHash(from: luma)
        let still = CapturedStill(
            timestamp: timestamp,
            trigger: decision.trigger,
            width: encoded.width,
            height: encoded.height,
            imageData: encoded.data,
            perceptualHash: hash,
            visualDiffScore: decision.diffScore,
            appName: decision.mergedContext.appName,
            windowTitle: decision.mergedContext.windowTitle,
            browserURL: decision.mergedContext.browserURL,
            cursorNormalized: decision.mergedContext.cursorNormalized,
            clickedElement: decision.mergedContext.clickedElement
        )

        lock.withLock {
            if stills.count >= maxInRamStills {
                thinStillsLocked()
            }
            stills.append(still)
            lastCapturedLuma = luma
            lastCapturedTimestamp = timestamp
        }
        return true
    }

    private func finalizeWithThumbnail(
        luma: [UInt8],
        timestamp: TimeInterval,
        context: ContextEvent,
        encodeJPEG: () -> (data: Data, width: Int, height: Int)?
    ) {
        let shouldCapture: (diffScore: Double, mergedContext: ContextEvent)? = lock.withLock {
            if stills.isEmpty {
                return (1.0, context)
            }
            let capturedRef = lastCapturedLuma ?? luma
            let diff = Self.computeDiff(luma, capturedRef)
            let sinceLast = timestamp - lastCapturedTimestamp
            if pendingTrigger != nil || isSignificantlyChanged(diff) || sinceLast >= 1.0 {
                let merged = Self.mergeContext(live: context, pending: pendingContext)
                pendingTrigger = nil
                pendingContext = nil
                return (diff.effectiveScore, merged)
            }
            return nil
        }

        guard let shouldCapture, let encoded = encodeJPEG() else { return }

        let hash = Self.computeDHash(from: luma)
        let finalStill = CapturedStill(
            timestamp: timestamp,
            trigger: .final,
            width: encoded.width,
            height: encoded.height,
            imageData: encoded.data,
            perceptualHash: hash,
            visualDiffScore: shouldCapture.diffScore,
            appName: shouldCapture.mergedContext.appName,
            windowTitle: shouldCapture.mergedContext.windowTitle,
            browserURL: shouldCapture.mergedContext.browserURL,
            cursorNormalized: shouldCapture.mergedContext.cursorNormalized,
            clickedElement: shouldCapture.mergedContext.clickedElement
        )

        lock.withLock {
            if stills.count >= maxInRamStills {
                thinStillsLocked()
            }
            stills.append(finalStill)
            lastCapturedLuma = luma
            lastCapturedTimestamp = timestamp
        }
    }

    // MARK: - In-Place Even-Timeline Thinning

    /// Reduces `stills` to ~half capacity while preserving first, last, and uniform coverage
    /// across the entire recording duration (selecting the highest-signal frame per time slice).
    private func thinStillsLocked() {
        let count = stills.count
        let targetCount = max(2, maxInRamStills / 2)
        guard count > targetCount else { return }

        let firstIndex = 0
        let lastIndex = count - 1
        var keptIndices = Set<Int>([firstIndex, lastIndex])

        let intermediateBuckets = targetCount - 2
        guard intermediateBuckets > 0 else {
            stills = [stills[firstIndex], stills[lastIndex]]
            return
        }

        let startTime = stills[firstIndex].timestamp
        let endTime = stills[lastIndex].timestamp
        let span = endTime - startTime

        if span > 1e-6 {
            let bucketWidth = span / Double(intermediateBuckets)
            var buckets = [[Int]](repeating: [], count: intermediateBuckets)

            for idx in 1..<lastIndex {
                let rel = (stills[idx].timestamp - startTime) / bucketWidth
                let bucket = min(intermediateBuckets - 1, max(0, Int(rel)))
                buckets[bucket].append(idx)
            }

            for bucketIdx in 0..<intermediateBuckets {
                let candidates = buckets[bucketIdx]
                guard !candidates.isEmpty else { continue }
                let bucketMid = startTime + (Double(bucketIdx) + 0.5) * bucketWidth
                let best = candidates.max { lhs, rhs in
                    let lScore = importanceScore(stills[lhs], bucketMid: bucketMid, bucketWidth: bucketWidth)
                    let rScore = importanceScore(stills[rhs], bucketMid: bucketMid, bucketWidth: bucketWidth)
                    return lScore < rScore
                }!
                keptIndices.insert(best)
            }
        } else {
            // Equal timestamps fallback: evenly spaced index sampling
            let step = Double(count - 1) / Double(targetCount - 1)
            for k in 1..<(targetCount - 1) {
                let idx = min(lastIndex - 1, max(1, Int((Double(k) * step).rounded())))
                keptIndices.insert(idx)
            }
        }

        // If some buckets were empty, top up to targetCount preferring highest visual diff & largest time gap
        if keptIndices.count < targetCount {
            let remaining = (1..<lastIndex).filter { !keptIndices.contains($0) }
            let sortedKeptTimes = keptIndices.map { stills[$0].timestamp }.sorted()

            let ranked = remaining.sorted { lhs, rhs in
                let lGap = nearestTimeGap(stills[lhs].timestamp, sortedTimes: sortedKeptTimes)
                let rGap = nearestTimeGap(stills[rhs].timestamp, sortedTimes: sortedKeptTimes)
                let lVal = (stills[lhs].visualDiffScore + triggerBonus(stills[lhs].trigger) + 0.05) * (lGap + 0.1)
                let rVal = (stills[rhs].visualDiffScore + triggerBonus(stills[rhs].trigger) + 0.05) * (rGap + 0.1)
                return lVal > rVal
            }

            for idx in ranked {
                if keptIndices.count >= targetCount { break }
                keptIndices.insert(idx)
            }
        }

        stills = keptIndices.sorted().map { stills[$0] }
    }

    private func importanceScore(_ still: CapturedStill, bucketMid: TimeInterval, bucketWidth: TimeInterval) -> Double {
        let closeness = max(0.0, 1.0 - abs(still.timestamp - bucketMid) / max(bucketWidth, 1e-6))
        return still.visualDiffScore + triggerBonus(still.trigger) + closeness * 0.12
    }

    private func triggerBonus(_ trigger: StillTrigger) -> Double {
        switch trigger {
        case .clickSettled: return 0.35
        case .scrollSettled: return 0.25
        case .visualChange: return 0.15
        case .initial, .final: return 0.50
        case .periodic: return 0.0
        }
    }

    private func nearestTimeGap(_ t: TimeInterval, sortedTimes: [TimeInterval]) -> TimeInterval {
        var best = TimeInterval.greatestFiniteMagnitude
        for existing in sortedTimes {
            let d = abs(existing - t)
            if d < best { best = d }
        }
        return best == .greatestFiniteMagnitude ? 0 : best
    }

    // MARK: - Visual Diff, Thresholds & dHash

    private func isSignificantlyChanged(_ diff: FrameDiff) -> Bool {
        diff.meanDiff >= changeThreshold || diff.maxTileDiff >= (changeThreshold * 2.5)
    }

    private func isFrameMoving(_ diff: FrameDiff) -> Bool {
        diff.meanDiff >= (changeThreshold * 0.5) || diff.maxTileDiff >= (changeThreshold * 1.5)
    }

    private static func higherPriority(_ a: StillTrigger, _ b: StillTrigger) -> StillTrigger {
        func rank(_ t: StillTrigger) -> Int {
            switch t {
            case .clickSettled: return 3
            case .scrollSettled: return 2
            case .visualChange: return 1
            default: return 0
            }
        }
        return rank(b) >= rank(a) ? b : a
    }

    private static func mergeContext(live: ContextEvent, pending: ContextEvent?) -> ContextEvent {
        guard let pending else { return live }
        return ContextEvent(
            timestamp: live.timestamp,
            kind: live.kind,
            appName: live.appName ?? pending.appName,
            bundleIdentifier: live.bundleIdentifier ?? pending.bundleIdentifier,
            windowTitle: live.windowTitle ?? pending.windowTitle,
            browserURL: live.browserURL ?? pending.browserURL,
            cursorScreen: pending.cursorScreen ?? live.cursorScreen,
            cursorNormalized: pending.cursorNormalized ?? live.cursorNormalized,
            clickedElement: pending.clickedElement ?? live.clickedElement
        )
    }

    private static func computeDiff(_ a: [UInt8], _ b: [UInt8]) -> FrameDiff {
        let pixelCount = thumbWidth * thumbHeight
        guard a.count == pixelCount, b.count == pixelCount else {
            return FrameDiff(meanDiff: 1.0, maxTileDiff: 1.0)
        }

        var totalSum: Int = 0
        var maxTileMean: Double = 0.0
        let tilePixels = Double(tileWidth * tileHeight) * 255.0

        for tr in 0..<tileRows {
            let yStart = tr * tileHeight
            for tc in 0..<tileCols {
                let xStart = tc * tileWidth
                var tileSum = 0
                for dy in 0..<tileHeight {
                    let rowOffset = (yStart + dy) * thumbWidth + xStart
                    for dx in 0..<tileWidth {
                        let idx = rowOffset + dx
                        tileSum += abs(Int(a[idx]) - Int(b[idx]))
                    }
                }
                totalSum += tileSum
                let tileDiff = Double(tileSum) / tilePixels
                if tileDiff > maxTileMean {
                    maxTileMean = tileDiff
                }
            }
        }

        let meanDiff = Double(totalSum) / (Double(pixelCount) * 255.0)
        return FrameDiff(meanDiff: meanDiff, maxTileDiff: maxTileMean)
    }

    /// Computes a 64-bit difference hash (dHash) over a 9x8 downsampled average grid from the 64x36 luma buffer.
    public static func computeDHash(from luma: [UInt8]) -> UInt64 {
        guard luma.count == thumbWidth * thumbHeight else { return 0 }
        var grid = [Int](repeating: 0, count: 9 * 8)

        for r in 0..<8 {
            let y0 = (r * thumbHeight) / 8
            let y1 = max(y0 + 1, ((r + 1) * thumbHeight) / 8)
            for c in 0..<9 {
                let x0 = (c * thumbWidth) / 9
                let x1 = max(x0 + 1, ((c + 1) * thumbWidth) / 9)
                var sum = 0
                var count = 0
                for y in y0..<y1 {
                    let rowBase = y * thumbWidth
                    for x in x0..<x1 {
                        sum += Int(luma[rowBase + x])
                        count += 1
                    }
                }
                grid[r * 9 + c] = count > 0 ? (sum / count) : 0
            }
        }

        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for r in 0..<8 {
            let base = r * 9
            for c in 0..<8 {
                if grid[base + c] > grid[base + c + 1] {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }

    // MARK: - Fast Luma Extraction & Compact JPEG Encoding

    /// Direct stride-sampled 64x36 luma thumbnail from a 32-bit BGRA CVPixelBuffer with zero heavy allocations.
    private static func extractLumaThumbnail(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        var luma = [UInt8](repeating: 0, count: thumbWidth * thumbHeight)

        for ty in 0..<thumbHeight {
            let sy = min(height - 1, (ty * height + height / 2) / thumbHeight)
            let rowPtr = ptr.advanced(by: sy * bytesPerRow)
            let outRow = ty * thumbWidth
            for tx in 0..<thumbWidth {
                let sx = min(width - 1, (tx * width + width / 2) / thumbWidth)
                let px = sx * 4
                let b = Int(rowPtr[px])
                let g = Int(rowPtr[px + 1])
                let r = Int(rowPtr[px + 2])
                luma[outRow + tx] = UInt8((29 * b + 150 * g + 77 * r) >> 8)
            }
        }
        return luma
    }

    private static func extractLumaThumbnail(from image: CGImage) -> [UInt8]? {
        var luma = [UInt8](repeating: 0, count: thumbWidth * thumbHeight)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = luma.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: thumbWidth,
                height: thumbHeight,
                bitsPerComponent: 8,
                bytesPerRow: thumbWidth,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
            return true
        }
        return ok ? luma : nil
    }

    private static func encodePixelBufferToJPEG(_ pixelBuffer: CVPixelBuffer) -> (data: Data, width: Int, height: Int)? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let srcContext = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ),
        let srcImage = srcContext.makeImage() else {
            return nil
        }

        // Encode before releasing CVPixelBuffer lock so IOSurface memory is never read after unlock.
        return encodeCGImageToJPEG(srcImage)
    }

    private static func encodeCGImageToJPEG(_ image: CGImage) -> (data: Data, width: Int, height: Int)? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let targetImage: CGImage
        let outW: Int
        let outH: Int

        let longEdge = CGFloat(max(srcW, srcH))
        if longEdge > maxLongEdge {
            let scale = maxLongEdge / longEdge
            outW = max(1, Int((CGFloat(srcW) * scale).rounded()))
            outH = max(1, Int((CGFloat(srcH) * scale).rounded()))
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let resized = ctx.makeImage() else { return nil }
            targetImage = resized
        } else {
            targetImage = image
            outW = srcW
            outH = srcH
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: jpegQuality,
        ]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        return (data: mutableData as Data, width: outW, height: outH)
    }
}
