import Foundation

public final class SessionStore: SessionStoreProtocol, @unchecked Sendable {
    public let rootDirectory: URL
    private let fileManager: FileManager

    public init(rootDirectory: URL? = nil) {
        self.fileManager = .default
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let movies = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Movies", isDirectory: true)
            self.rootDirectory = movies.appendingPathComponent("Videofeedback", isDirectory: true)
        }
    }

    public func createSessionDirectory(date: Date = Date()) throws -> URL {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        let baseName = Self.formatFolderDate(date)
        var candidate = rootDirectory.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2

        while fileManager.fileExists(atPath: candidate.path) {
            candidate = rootDirectory.appendingPathComponent(
                String(format: "%@_%02d", baseName, suffix),
                isDirectory: true
            )
            suffix += 1
        }

        try fileManager.createDirectory(at: candidate, withIntermediateDirectories: true)
        return candidate
    }

    public func listSessions() throws -> [SessionSummary] {
        guard fileManager.fileExists(atPath: rootDirectory.path) else {
            return []
        }

        let entries = try fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var summaries: [SessionSummary] = []
        summaries.reserveCapacity(entries.count)

        for url in entries {
            let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey])
            guard resourceValues?.isDirectory == true else { continue }

            if let summary = loadSummaryFromReviewJSON(in: url) {
                summaries.append(summary)
            } else if let fallback = loadFallbackSummary(in: url, resourceValues: resourceValues) {
                summaries.append(fallback)
            }
        }

        return summaries.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.sessionID > rhs.sessionID
        }
    }

    public func readClipboardText(for session: SessionSummary) throws -> String {
        let primaryURL = URL(fileURLWithPath: session.clipboardTextPath)
        if fileManager.fileExists(atPath: primaryURL.path) {
            return try String(contentsOf: primaryURL, encoding: .utf8)
        }
        let fallbackURL = URL(fileURLWithPath: session.folderPath).appendingPathComponent("clipboard.txt")
        return try String(contentsOf: fallbackURL, encoding: .utf8)
    }

    public func deleteSession(_ session: SessionSummary) throws {
        let targetURL = URL(fileURLWithPath: session.folderPath)
        if fileManager.fileExists(atPath: targetURL.path) {
            try fileManager.removeItem(at: targetURL)
        }
    }

    @discardableResult
    public func cleanupExpiredSessions(retentionDays: Int, now: Date = Date()) throws -> Int {
        guard retentionDays > 0 else { return 0 }
        guard fileManager.fileExists(atPath: rootDirectory.path) else { return 0 }

        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400.0)
        let entries = try fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var deletedCount = 0
        for url in entries {
            let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey])
            guard resourceValues?.isDirectory == true else { continue }
            guard isSessionFolder(url) else { continue }

            let sessionDate = resolveSessionDate(in: url, resourceValues: resourceValues)
            if sessionDate < cutoff {
                try fileManager.removeItem(at: url)
                deletedCount += 1
            }
        }

        return deletedCount
    }

    // MARK: - Private Helpers

    private func loadSummaryFromReviewJSON(in directory: URL) -> SessionSummary? {
        let reviewURL = directory.appendingPathComponent("review.json")
        guard let data = try? Data(contentsOf: reviewURL) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(ReviewDocument.self, from: data) else {
            return nil
        }

        let rawPreview = doc.transcript.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview: String
        if !rawPreview.isEmpty {
            preview = Self.truncatePreview(rawPreview, limit: 160)
        } else if let note = doc.transcript.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            preview = Self.truncatePreview(note, limit: 160)
        } else {
            preview = "No spoken transcript"
        }

        let targetApp = doc.metadata.targetApp
            ?? doc.timeline.compactMap(\.activeApp).first
            ?? doc.frames.compactMap(\.appName).first

        return SessionSummary(
            sessionID: doc.metadata.sessionID,
            folderPath: directory.path,
            createdAt: doc.metadata.createdAt,
            durationSeconds: doc.metadata.durationSeconds,
            captureMode: doc.metadata.captureMode,
            targetApp: targetApp,
            frameCount: doc.metadata.keptFramesCount,
            montageCount: doc.metadata.montageCount,
            transcriptPreview: preview,
            clipboardTextPath: doc.files.clipboardText,
            firstMontagePath: doc.files.montages.first
        )
    }

    private func loadFallbackSummary(
        in directory: URL,
        resourceValues: URLResourceValues?
    ) -> SessionSummary? {
        guard isSessionFolder(directory) else { return nil }

        let createdAt = resolveSessionDate(in: directory, resourceValues: resourceValues)
        let framesDir = directory.appendingPathComponent("frames", isDirectory: true)
        let montagesDir = directory.appendingPathComponent("montages", isDirectory: true)

        let frameCount = ((try? fileManager.contentsOfDirectory(atPath: framesDir.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".png") }
            .count

        let montageFiles = ((try? fileManager.contentsOfDirectory(atPath: montagesDir.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".png") }
            .sorted()

        let firstMontagePath = montageFiles.first.map {
            montagesDir.appendingPathComponent($0).path
        }

        let transcriptURL = directory.appendingPathComponent("transcript.txt")
        let transcriptText = (try? String(contentsOf: transcriptURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preview = transcriptText.isEmpty
            ? "Session files saved"
            : Self.truncatePreview(transcriptText.replacingOccurrences(of: "\n", with: " "), limit: 160)

        return SessionSummary(
            sessionID: directory.lastPathComponent,
            folderPath: directory.path,
            createdAt: createdAt,
            durationSeconds: 0,
            captureMode: .fullDisplay,
            targetApp: nil,
            frameCount: frameCount,
            montageCount: montageFiles.count,
            transcriptPreview: preview,
            clipboardTextPath: directory.appendingPathComponent("clipboard.txt").path,
            firstMontagePath: firstMontagePath
        )
    }

    private func isSessionFolder(_ directory: URL) -> Bool {
        if Self.parseFolderDate(from: directory.lastPathComponent) != nil {
            return true
        }
        let knownFiles = ["review.json", "recording.mp4", "clipboard.txt", "report.md"]
        return knownFiles.contains { name in
            fileManager.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }

    private func resolveSessionDate(in directory: URL, resourceValues: URLResourceValues?) -> Date {
        let reviewURL = directory.appendingPathComponent("review.json")
        if let data = try? Data(contentsOf: reviewURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let doc = try? decoder.decode(ReviewDocument.self, from: data) {
                return doc.metadata.createdAt
            }
        }

        if let parsed = Self.parseFolderDate(from: directory.lastPathComponent) {
            return parsed
        }

        return resourceValues?.contentModificationDate
            ?? resourceValues?.creationDate
            ?? Date.distantPast
    }

    private static func formatFolderDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    private static func parseFolderDate(from folderName: String) -> Date? {
        guard folderName.count >= 19 else { return nil }
        let prefix = String(folderName.prefix(19))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.date(from: prefix)
    }

    private static func truncatePreview(_ text: String, limit: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        let idx = singleLine.index(singleLine.startIndex, offsetBy: max(0, limit - 1))
        return String(singleLine[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
    }
}
