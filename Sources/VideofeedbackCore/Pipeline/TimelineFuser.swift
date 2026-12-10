import Foundation

public struct TimelineFuser: Sendable {
    public init() {}

    public func fuse(
        frames: [PersistedFrame],
        transcript: TranscriptResult,
        contextEvents: [ContextEvent]
    ) -> [FusedTimelineEntry] {
        let sortedFrames = frames.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.tileNumber < rhs.tileNumber
        }
        let sortedEvents = contextEvents.sorted { $0.timestamp < $1.timestamp }

        // Case 1: Spoken transcript segments present — ground EVERY sentence visually & contextually
        if !transcript.segments.isEmpty {
            return transcript.segments.enumerated().map { idx, seg in
                let matchedFrames = matchFrames(forStart: seg.start, end: seg.end, in: sortedFrames)
                let matchedEvents = sortedEvents.filter {
                    $0.timestamp >= (seg.start - 0.8) && $0.timestamp <= (seg.end + 0.5)
                }

                let tileStart = matchedFrames.first?.tileNumber
                let tileEnd = matchedFrames.last?.tileNumber
                let framePaths = matchedFrames.map(\.relativePath)
                let montagePaths = orderedUnique(matchedFrames.map(\.montageRelativePath))

                var clicked: [String] = []
                for ev in matchedEvents {
                    if let name = ev.clickedElement?.displayName {
                        clicked.append(name)
                    }
                }
                for frame in matchedFrames {
                    if let name = frame.clickedElement?.displayName {
                        clicked.append(name)
                    }
                }
                let uniqueClicked = orderedUnique(clicked)

                let activeApp = matchedEvents.last(where: { nonEmpty($0.appName) != nil })?.appName
                    ?? matchedFrames.last(where: { nonEmpty($0.appName) != nil })?.appName
                    ?? sortedEvents.last(where: { $0.timestamp <= seg.end && nonEmpty($0.appName) != nil })?.appName
                    ?? sortedFrames.last(where: { $0.timestamp <= seg.end && nonEmpty($0.appName) != nil })?.appName

                let windowTitle = matchedEvents.last(where: { nonEmpty($0.windowTitle) != nil })?.windowTitle
                    ?? matchedFrames.last(where: { nonEmpty($0.windowTitle) != nil })?.windowTitle
                    ?? sortedEvents.last(where: { $0.timestamp <= seg.end && nonEmpty($0.windowTitle) != nil })?.windowTitle
                    ?? sortedFrames.last(where: { $0.timestamp <= seg.end && nonEmpty($0.windowTitle) != nil })?.windowTitle

                let browserURL = matchedEvents.last(where: { nonEmpty($0.browserURL) != nil })?.browserURL
                    ?? matchedFrames.last(where: { nonEmpty($0.browserURL) != nil })?.browserURL
                    ?? sortedEvents.last(where: { $0.timestamp <= seg.end && nonEmpty($0.browserURL) != nil })?.browserURL
                    ?? sortedFrames.last(where: { $0.timestamp <= seg.end && nonEmpty($0.browserURL) != nil })?.browserURL

                let cursorNormalized = matchedEvents.last(where: {
                    ($0.kind == .click || $0.kind == .rightClick) && $0.cursorNormalized != nil
                })?.cursorNormalized
                    ?? matchedEvents.last(where: { $0.cursorNormalized != nil })?.cursorNormalized
                    ?? matchedFrames.last(where: { $0.cursorNormalized != nil })?.cursorNormalized

                return FusedTimelineEntry(
                    index: idx + 1,
                    start: seg.start,
                    end: max(seg.end, seg.start),
                    startFormatted: TimeFormatter.mmss(seg.start),
                    endFormatted: TimeFormatter.mmss(max(seg.end, seg.start)),
                    text: seg.text,
                    tileStart: tileStart,
                    tileEnd: tileEnd,
                    framePaths: framePaths,
                    montagePaths: montagePaths,
                    activeApp: activeApp,
                    windowTitle: windowTitle,
                    browserURL: browserURL,
                    cursorNormalized: cursorNormalized,
                    clickedElements: uniqueClicked,
                    words: seg.words
                )
            }
        }

        // Case 2: Silent recording — synthesize actionable visual/interaction timeline from frames
        if !sortedFrames.isEmpty {
            return sortedFrames.enumerated().map { idx, frame in
                let start = frame.timestamp
                let end = idx + 1 < sortedFrames.count ? max(start, sortedFrames[idx + 1].timestamp) : start
                let matchedEvents = sortedEvents.filter {
                    $0.timestamp >= (start - 0.8) && $0.timestamp <= (start + 0.5)
                }

                var clicked: [String] = []
                for ev in matchedEvents {
                    if let name = ev.clickedElement?.displayName {
                        clicked.append(name)
                    }
                }
                if let name = frame.clickedElement?.displayName {
                    clicked.append(name)
                }
                let uniqueClicked = orderedUnique(clicked)

                let activeApp = nonEmpty(frame.appName)
                    ?? matchedEvents.last(where: { nonEmpty($0.appName) != nil })?.appName
                let windowTitle = nonEmpty(frame.windowTitle)
                    ?? matchedEvents.last(where: { nonEmpty($0.windowTitle) != nil })?.windowTitle
                let browserURL = nonEmpty(frame.browserURL)
                    ?? matchedEvents.last(where: { nonEmpty($0.browserURL) != nil })?.browserURL
                let cursor = frame.cursorNormalized
                    ?? matchedEvents.last(where: { $0.cursorNormalized != nil })?.cursorNormalized

                let summaryText: String
                if !uniqueClicked.isEmpty {
                    summaryText = "[Visual: \(frame.trigger.rawValue)] Interacted with \(uniqueClicked.joined(separator: ", "))"
                } else if let app = activeApp, let win = windowTitle {
                    summaryText = "[Visual: \(frame.trigger.rawValue)] \(app) — \(win)"
                } else if let app = activeApp {
                    summaryText = "[Visual: \(frame.trigger.rawValue)] \(app)"
                } else {
                    summaryText = "[Visual: \(frame.trigger.rawValue)] Screen state captured (Tile #\(frame.tileNumber))"
                }

                return FusedTimelineEntry(
                    index: idx + 1,
                    start: start,
                    end: end,
                    startFormatted: TimeFormatter.mmss(start),
                    endFormatted: TimeFormatter.mmss(end),
                    text: summaryText,
                    tileStart: frame.tileNumber,
                    tileEnd: frame.tileNumber,
                    framePaths: [frame.relativePath],
                    montagePaths: [frame.montageRelativePath],
                    activeApp: activeApp,
                    windowTitle: windowTitle,
                    browserURL: browserURL,
                    cursorNormalized: cursor,
                    clickedElements: uniqueClicked,
                    words: []
                )
            }
        }

        // Case 3: Neither speech nor stills (rare edge case) — preserve context events
        return sortedEvents.enumerated().map { idx, ev in
            let clicked = ev.clickedElement?.displayName.map { [$0] } ?? []
            let detail = clicked.first ?? ev.windowTitle ?? ev.appName ?? ev.kind.rawValue
            return FusedTimelineEntry(
                index: idx + 1,
                start: ev.timestamp,
                end: ev.timestamp,
                startFormatted: TimeFormatter.mmss(ev.timestamp),
                endFormatted: TimeFormatter.mmss(ev.timestamp),
                text: "[Event: \(ev.kind.rawValue)] \(detail)",
                tileStart: nil,
                tileEnd: nil,
                framePaths: [],
                montagePaths: [],
                activeApp: ev.appName,
                windowTitle: ev.windowTitle,
                browserURL: ev.browserURL,
                cursorNormalized: ev.cursorNormalized,
                clickedElements: clicked,
                words: []
            )
        }
    }

    // MARK: - Renderers

    public func renderTranscriptText(_ transcript: TranscriptResult) -> String {
        guard !transcript.segments.isEmpty else {
            if let note = nonEmpty(transcript.note) {
                return "(\(note))\n"
            }
            return "(No spoken transcript captured)\n"
        }

        let lines = transcript.segments.map { seg in
            "[\(TimeFormatter.mmss(seg.start)) - \(TimeFormatter.mmss(max(seg.end, seg.start)))] \(seg.text)"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func renderReportMarkdown(document: ReviewDocument) -> String {
        let meta = document.metadata
        let files = document.files
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var lines: [String] = []
        lines.append("# Videofeedback Session Report")
        lines.append("")
        lines.append("## Session Metadata")
        lines.append("- **Session ID:** `\(meta.sessionID)`")
        lines.append("- **Recorded At:** \(iso.string(from: meta.createdAt))")
        lines.append("- **Duration:** \(TimeFormatter.mmss(meta.durationSeconds)) (\(String(format: "%.1fs", meta.durationSeconds)))")
        let focusNote = (meta.captureMode == .window && meta.focusWindowOnly) ? " (Focus Window Only)" : ""
        lines.append("- **Capture Mode:** \(meta.captureMode.displayName)\(focusNote)")
        if let app = nonEmpty(meta.targetApp) {
            if let title = nonEmpty(meta.targetWindowTitle) {
                lines.append("- **Target App:** \(app) — \(title)")
            } else {
                lines.append("- **Target App:** \(app)")
            }
        }
        lines.append("- **Transcription:** \(meta.sttBackend.displayName) (`\(meta.sttModel)`)")
        lines.append("- **Visual Stills:** \(meta.keptFramesCount) kept frames (from \(meta.rawStillsCaptured) captured) across \(meta.montageCount) contact sheet(s)")
        lines.append("- **Accessibility Context:** \(meta.accessibilityEnabled ? "Enabled" : "Not granted")")
        lines.append("- **Finalize Time:** \(meta.finalizeDurationMs) ms")
        if let note = nonEmpty(document.transcript.note) {
            lines.append("- **Transcript Note:** \(note)")
        }

        lines.append("")
        lines.append("## Contact Sheets (4×3 Overview — Inspect First)")
        if files.montages.isEmpty {
            lines.append("_No contact sheets generated._")
        } else {
            lines.append("_Each tile shows `#Tile` (top-left), `MM:SS` (top-right), and a subtle red ring at the cursor position. Clean full-resolution screenshots without overlays are in `frames/`._")
            lines.append("")
            for (idx, absPath) in files.montages.enumerated() {
                let sheetNum = idx + 1
                let sheetFrames = document.frames.filter { $0.montageIndex == sheetNum }
                let rangeDesc: String
                if let first = sheetFrames.first, let last = sheetFrames.last {
                    rangeDesc = "Tiles #\(first.tileNumber)–#\(last.tileNumber) (\(first.timestampFormatted)–\(last.timestampFormatted))"
                } else {
                    rangeDesc = "Sheet \(sheetNum)"
                }
                lines.append("- **Sheet \(sheetNum)** (\(rangeDesc)): `\(absPath)`")
            }
        }

        lines.append("")
        lines.append("## Fused Timeline")
        if document.timeline.isEmpty {
            lines.append("_No timeline entries captured._")
        } else {
            lines.append("| # | Time | Tiles | App / Context | Spoken Feedback |")
            lines.append("|---|------|-------|---------------|-----------------|")
            for entry in document.timeline {
                let tileLabel = formatTileRange(start: entry.tileStart, end: entry.tileEnd)
                let ctxParts = [nonEmpty(entry.activeApp), entry.clickedElements.first.map { "Clicked: \($0)" }].compactMap { $0 }
                let ctxCell = escapeTableCell(ctxParts.isEmpty ? "—" : ctxParts.joined(separator: " · "))
                let textCell = escapeTableCell(entry.text)
                lines.append("| \(entry.index) | \(entry.startFormatted)–\(entry.endFormatted) | \(tileLabel) | \(ctxCell) | \(textCell) |")
            }

            lines.append("")
            lines.append("### Detailed Steps")
            for entry in document.timeline {
                let tileLabel = formatTileRange(start: entry.tileStart, end: entry.tileEnd)
                lines.append("")
                lines.append("#### \(entry.index). [\(entry.startFormatted) - \(entry.endFormatted)] [\(tileLabel)]")
                lines.append("> \(entry.text)")
                lines.append("")

                if let app = nonEmpty(entry.activeApp) {
                    if let title = nonEmpty(entry.windowTitle) {
                        lines.append("- **App:** \(app) — `\(title)`")
                    } else {
                        lines.append("- **App:** \(app)")
                    }
                }
                if let url = nonEmpty(entry.browserURL) {
                    lines.append("- **URL:** \(url)")
                }
                if !entry.clickedElements.isEmpty {
                    lines.append("- **Clicked UI:** \(entry.clickedElements.joined(separator: ", "))")
                }
                if let cursor = entry.cursorNormalized {
                    let px = Int((cursor.x * 100.0).rounded())
                    let py = Int((cursor.y * 100.0).rounded())
                    lines.append(String(format: "- **Cursor:** (%d%%, %d%%) `(%.3f, %.3f)`", px, py, cursor.x, cursor.y))
                }
                if !entry.montagePaths.isEmpty {
                    let rendered = entry.montagePaths.map { "`\($0)`" }.joined(separator: ", ")
                    lines.append("- **Contact Sheet:** \(rendered)")
                }
                if !entry.framePaths.isEmpty {
                    let rendered = entry.framePaths.map { "`\($0)`" }.joined(separator: ", ")
                    lines.append("- **Full-Res Frames:** \(rendered)")
                }
            }
        }

        lines.append("")
        lines.append("## Session Files")
        lines.append("- **Report:** `\(files.reportMarkdown)`")
        lines.append("- **Structured JSON:** `\(files.reviewJSON)`")
        lines.append("- **Transcript:** `\(files.transcript)`")
        lines.append("- **Contact Sheets Dir:** `\(files.montagesDir)`")
        lines.append("- **Clean Full-Res Frames Dir:** `\(files.framesDir)`")
        lines.append("- **Video Recording:** `\(files.video)`")
        lines.append("")

        return lines.joined(separator: "\n")
    }

    public func renderClipboardText(document: ReviewDocument) -> String {
        let meta = document.metadata
        let files = document.files

        var lines: [String] = []
        lines.append("I recorded a UI/product feedback walkthrough with Videofeedback. Review these local files to inspect what I showed and said:")
        lines.append("")
        lines.append("READ FIRST (in order):")
        lines.append("1. Fused Report (spoken timeline -> tiles, apps, URLs, clicks): \(files.reportMarkdown)")
        if files.montages.isEmpty {
            lines.append("2. Contact Sheets: (none)")
        } else if files.montages.count == 1 {
            lines.append("2. Visual Contact Sheet (4x3 grid w/ tile #, MM:SS, red cursor ring): \(files.montages[0])")
        } else {
            lines.append("2. Visual Contact Sheets (4x3 grids w/ tile #, MM:SS, red cursor ring):")
            for path in files.montages {
                lines.append("   - \(path)")
            }
        }
        lines.append("3. Structured JSON (word timings, exact coordinates, UI events): \(files.reviewJSON)")
        lines.append("4. Clean Full-Res Stills (no overlays — open by tile # for fine detail): \(files.framesDir)")
        lines.append("5. Transcript: \(files.transcript)")
        lines.append("6. Full Video: \(files.video)")
        lines.append("")

        let appSummary = nonEmpty(meta.targetApp) ?? "Desktop"
        lines.append("SESSION SUMMARY:")
        lines.append("- Target: \(appSummary) (\(meta.captureMode.displayName), \(TimeFormatter.mmss(meta.durationSeconds)))")
        lines.append("- Stills: \(meta.keptFramesCount) clean full-res frames across \(meta.montageCount) contact sheet(s)")
        lines.append("- Transcript: \(document.transcript.segments.count) spoken segment(s) via \(meta.sttBackend.displayName)")

        let urls = orderedUnique(document.timeline.compactMap { nonEmpty($0.browserURL) })
        if !urls.isEmpty {
            lines.append("- URLs visited: \(urls.prefix(5).joined(separator: ", "))")
        }

        lines.append("")
        lines.append("TIMELINE PREVIEW:")
        if document.timeline.isEmpty {
            lines.append("(No spoken segments or visual events recorded)")
        } else {
            let maxPreviewLines = 18
            var charBudget = 1600
            var shown = 0

            for entry in document.timeline.prefix(maxPreviewLines) {
                let tileTag = formatTileRange(start: entry.tileStart, end: entry.tileEnd)
                let clickTag = entry.clickedElements.isEmpty ? "" : " [Click: \(entry.clickedElements.joined(separator: ", "))]"
                let line = "[\(entry.startFormatted) - \(entry.endFormatted)] (\(tileTag))\(clickTag) \(entry.text)"
                if shown > 0 && line.count > charBudget {
                    break
                }
                lines.append(line)
                charBudget -= line.count
                shown += 1
            }

            let remaining = document.timeline.count - shown
            if remaining > 0 {
                lines.append("... (+\(remaining) more timeline entries in \(files.reportMarkdown))")
            }
        }
        lines.append("")

        return lines.joined(separator: "\n")
    }

    // MARK: - Matching & Formatting Helpers

    private func matchFrames(
        forStart start: TimeInterval,
        end: TimeInterval,
        in sortedFrames: [PersistedFrame]
    ) -> [PersistedFrame] {
        guard !sortedFrames.isEmpty else { return [] }

        let windowStart = start - 0.5
        let windowEnd = max(end, start) + 0.5
        let inWindow = sortedFrames.filter {
            $0.timestamp >= windowStart && $0.timestamp <= windowEnd
        }
        if !inWindow.isEmpty {
            return inWindow
        }

        // Fallback: latest frame at or before midpoint (what was literally on screen while speaking),
        // or closest frame to midpoint if all frames occur after midpoint.
        let midpoint = (start + max(end, start)) * 0.5
        if let latestBefore = sortedFrames.last(where: { $0.timestamp <= midpoint }) {
            return [latestBefore]
        }
        if let closest = sortedFrames.min(by: { abs($0.timestamp - midpoint) < abs($1.timestamp - midpoint) }) {
            return [closest]
        }
        return []
    }

    private func formatTileRange(start: Int?, end: Int?) -> String {
        switch (start, end) {
        case (let s?, let e?) where s == e:
            return "Tile #\(s)"
        case (let s?, let e?):
            return "Tiles #\(s)–#\(e)"
        case (let s?, nil):
            return "Tile #\(s)"
        default:
            return "No tile"
        }
    }

    private func escapeTableCell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func orderedUnique(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(items.count)
        for item in items {
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }
}
