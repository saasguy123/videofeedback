import Foundation

public struct FramePruner: Sendable {
    public let dedupHammingThreshold: Int
    private static let dedupVisualDiffThreshold: Double = 0.015

    public init(dedupHammingThreshold: Int = 4) {
        self.dedupHammingThreshold = max(0, dedupHammingThreshold)
    }

    public func prune(
        stills: [CapturedStill],
        maxFrames: Int,
        totalDuration: TimeInterval
    ) -> [CapturedStill] {
        guard !stills.isEmpty, maxFrames > 0 else { return [] }

        // Sort stably by timestamp
        let sorted = stills.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.timestamp != rhs.element.timestamp {
                    return lhs.element.timestamp < rhs.element.timestamp
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        // Step 1: Deduplicate consecutive near-identical frames
        var deduped: [CapturedStill] = []
        deduped.reserveCapacity(sorted.count)

        for candidate in sorted {
            guard let previous = deduped.last else {
                deduped.append(candidate)
                continue
            }

            let hamming = (previous.perceptualHash ^ candidate.perceptualHash).nonzeroBitCount
            let isNearIdentical = hamming <= dedupHammingThreshold
                && candidate.visualDiffScore < Self.dedupVisualDiffThreshold

            if isNearIdentical {
                if shouldReplace(existing: previous, with: candidate) {
                    deduped[deduped.count - 1] = candidate
                }
            } else {
                deduped.append(candidate)
            }
        }

        // Step 2: If still above maxFrames, evenly cover [0, totalDuration] across time buckets
        guard deduped.count > maxFrames else {
            return deduped
        }

        if maxFrames == 1 {
            return [deduped[0]]
        }

        if maxFrames == 2 {
            return [deduped[0], deduped[deduped.count - 1]]
        }

        let firstIndex = 0
        let lastIndex = deduped.count - 1
        var selectedIndices: Set<Int> = [firstIndex, lastIndex]

        let middleBudget = maxFrames - 2
        let middleIndices = Array(1..<lastIndex)
        let effectiveDuration = max(totalDuration, deduped[lastIndex].timestamp)

        // Partition [0, effectiveDuration] into even time buckets so every minute stays represented
        var buckets = Array(repeating: [Int](), count: middleBudget)
        if effectiveDuration > 0 {
            for idx in middleIndices {
                let t = max(0.0, deduped[idx].timestamp)
                let ratio = min(t / effectiveDuration, 1.0)
                let bucket = min(middleBudget - 1, Int(ratio * Double(middleBudget)))
                buckets[bucket].append(idx)
            }
        } else {
            for (pos, idx) in middleIndices.enumerated() {
                let bucket = min(middleBudget - 1, (pos * middleBudget) / max(1, middleIndices.count))
                buckets[bucket].append(idx)
            }
        }

        // Pick highest-signal representative from each non-empty time bucket
        for (bucketIndex, candidates) in buckets.enumerated() {
            guard !candidates.isEmpty else { continue }
            let bucketCenter: TimeInterval = effectiveDuration > 0
                ? ((Double(bucketIndex) + 0.5) / Double(middleBudget)) * effectiveDuration
                : 0.0

            if let best = candidates.max(by: { lhs, rhs in
                let lhsScore = signalScore(for: deduped[lhs])
                let rhsScore = signalScore(for: deduped[rhs])
                if lhsScore != rhsScore {
                    return lhsScore < rhsScore
                }
                // Tie-break closer to bucket center, then later settled frame
                let lhsDist = abs(deduped[lhs].timestamp - bucketCenter)
                let rhsDist = abs(deduped[rhs].timestamp - bucketCenter)
                if lhsDist != rhsDist {
                    return lhsDist > rhsDist
                }
                return lhs < rhs
            }) {
                selectedIndices.insert(best)
            }
        }

        // If some buckets were empty, fill remaining slots by maximizing temporal coverage & signal
        if selectedIndices.count < maxFrames {
            var remaining = middleIndices.filter { !selectedIndices.contains($0) }
            while selectedIndices.count < maxFrames, !remaining.isEmpty {
                let sortedSelected = selectedIndices.sorted()
                var bestPos = 0
                var bestComposite = -Double.infinity

                for (pos, idx) in remaining.enumerated() {
                    let t = deduped[idx].timestamp
                    let minGap = nearestTimeDistance(timestamp: t, selectedIndices: sortedSelected, stills: deduped)
                    let normalizedGap = effectiveDuration > 0 ? (minGap / effectiveDuration) * Double(maxFrames) : 0.0
                    let composite = normalizedGap * 4.0 + signalScore(for: deduped[idx])
                    if composite > bestComposite {
                        bestComposite = composite
                        bestPos = pos
                    }
                }

                let chosen = remaining.remove(at: bestPos)
                selectedIndices.insert(chosen)
            }
        }

        return selectedIndices.sorted().map { deduped[$0] }
    }

    // MARK: - Helpers

    private func triggerPriority(_ trigger: StillTrigger) -> Int {
        switch trigger {
        case .clickSettled: return 4
        case .scrollSettled: return 3
        case .initial, .final, .visualChange: return 2
        case .periodic: return 1
        }
    }

    private func shouldReplace(existing: CapturedStill, with candidate: CapturedStill) -> Bool {
        let existingPriority = triggerPriority(existing.trigger)
        let candidatePriority = triggerPriority(candidate.trigger)

        if candidatePriority != existingPriority {
            return candidatePriority > existingPriority
        }

        // Same trigger tier: prefer frame with richer interaction metadata, else later settled frame
        let existingHasElement = existing.clickedElement?.displayName != nil
        let candidateHasElement = candidate.clickedElement?.displayName != nil
        if existingHasElement != candidateHasElement {
            return candidateHasElement
        }

        return true
    }

    private func signalScore(for still: CapturedStill) -> Double {
        let triggerWeight: Double
        switch still.trigger {
        case .clickSettled: triggerWeight = 10.0
        case .scrollSettled: triggerWeight = 5.0
        case .visualChange: triggerWeight = 3.0
        case .initial, .final: triggerWeight = 2.0
        case .periodic: triggerWeight = 0.5
        }

        let elementBonus: Double = (still.clickedElement?.displayName != nil) ? 3.0 : 0.0
        let cursorBonus: Double = (still.cursorNormalized != nil) ? 0.5 : 0.0
        let diffBonus: Double = min(max(still.visualDiffScore, 0.0), 1.0) * 10.0

        return triggerWeight + elementBonus + cursorBonus + diffBonus
    }

    private func nearestTimeDistance(
        timestamp: TimeInterval,
        selectedIndices: [Int],
        stills: [CapturedStill]
    ) -> TimeInterval {
        var best = TimeInterval.greatestFiniteMagnitude
        for idx in selectedIndices {
            let d = abs(stills[idx].timestamp - timestamp)
            if d < best {
                best = d
            }
        }
        return best
    }
}
