import Foundation

/// What ``SessionCorpusIndex`` keeps for one session file on disk.
struct CachedFile: Sendable {
    var modificationDate: Date
    var fileSize: Int
    /// Events newer than the fold cutoff. In parse order, except that a copy
    /// promoted from `shadowed` is appended at the end.
    var recentEvents: [UsageEvent]
    /// This file's events that aged past the cutoff, folded per (day, model,
    /// source) — the history half of ``LocalLogUsageStore/dailyUsage(days:)``.
    /// Bounded by the days this one file spans, which is why no separate
    /// retention is needed for it.
    var dailyCells: [DailyUsageCell: DailyUsageTotals]
    /// Total malformed lines seen in this file's last parse.
    var skippedCount: Int
    /// First few skipped-line errors, capped at
    /// ``SessionCorpusIndex/skippedSampleLimit``.
    var skippedSamples: [ClaudeStatsError]
    /// Every keyed reply this file carries, counted here or not, ascending
    /// by key. What the index's `best` and `others` hold for this file.
    var copies: [KeyedCopy]
    /// Copies another file counts. Kept whole and never folded, so one can
    /// be counted here if the other file changes or disappears.
    var shadowed: [UsageEvent]
}

/// One file's copy of one reply, as registered in the index's `best` / `others`.
struct KeyedCopy: Sendable, Codable {
    var key: ReplyKey
    var timestamp: Date
}

/// The parsed session files on disk, so a later launch reads only the files
/// that are new or changed.
///
/// The cache is disposable. Every way it can be unusable (missing, truncated,
/// corrupt, written by another app version, another format or another time
/// zone) makes ``load()`` return `nil`, and the caller parses the files again,
/// which is always a correct answer. Nothing here throws on the read side and
/// nothing here shows an error.
///
/// It holds what the index already keeps per file: timestamps, model ID,
/// entrypoint, session ID, token counts, cost, reply keys and a few
/// skipped-line locations. It never holds message text.
///
/// Bump ``formatVersion`` whenever the stored shape changes or the parser
/// starts reading a log line differently, so an older cache is thrown away.
public struct SessionCorpusCache: Sendable {
    /// Layout version of the file. A cache with another number is ignored.
    public static let formatVersion = 1

    public let url: URL
    /// The app build that wrote the file. A cache written by another version
    /// is ignored, since a new version may parse the same line differently.
    public let appVersion: String
    /// Folded days are local days, so a cache written in another time zone
    /// holds cells on the wrong boundaries and is ignored.
    public let timeZoneIdentifier: String

    public init(url: URL, appVersion: String, timeZone: TimeZone) {
        self.url = url
        self.appVersion = appVersion
        self.timeZoneIdentifier = timeZone.identifier
    }

    /// `~/Library/Caches/<bundle identifier>/session-index.plist`, or `nil`
    /// when the system has no user caches directory.
    public static func defaultURL(
        bundleIdentifier: String,
        fileManager: FileManager = .default
    ) -> URL? {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("session-index.plist")
    }

    // MARK: - Stored shape

    /// One file's entry as written. Dictionaries keyed by a struct are stored
    /// as lists, and skipped-line errors as their path and line.
    struct StoredFile: Codable {
        struct Cell: Codable {
            var cell: DailyUsageCell
            var totals: DailyUsageTotals
        }

        struct Skipped: Codable {
            var path: String
            var line: Int
        }

        var path: String
        var modificationDate: Date
        var fileSize: Int
        var recentEvents: [UsageEvent]
        var dailyCells: [Cell]
        var skippedCount: Int
        var skippedSamples: [Skipped]
        var copies: [KeyedCopy]
        var shadowed: [UsageEvent]

        init(path: String, _ file: CachedFile) {
            self.path = path
            modificationDate = file.modificationDate
            fileSize = file.fileSize
            recentEvents = file.recentEvents
            dailyCells = file.dailyCells.map { Cell(cell: $0.key, totals: $0.value) }
            skippedCount = file.skippedCount
            skippedSamples = file.skippedSamples.compactMap {
                guard case let .malformedLogLine(path, line) = $0 else { return nil }
                return Skipped(path: path, line: line)
            }
            copies = file.copies
            shadowed = file.shadowed
        }

        var file: CachedFile {
            CachedFile(
                modificationDate: modificationDate,
                fileSize: fileSize,
                recentEvents: recentEvents,
                dailyCells: Dictionary(dailyCells.map { ($0.cell, $0.totals) }, uniquingKeysWith: { $1 }),
                skippedCount: skippedCount,
                skippedSamples: skippedSamples.map { .malformedLogLine(path: $0.path, line: $0.line) },
                copies: copies,
                shadowed: shadowed
            )
        }
    }

    struct Contents: Codable {
        var formatVersion: Int
        var appVersion: String
        var timeZone: String
        var files: [StoredFile]
    }

    // MARK: - Reading and writing

    /// The cached files by path, or `nil` when there is no usable cache.
    func load() -> [String: CachedFile]? {
        guard let data = try? Data(contentsOf: url),
              let contents = try? PropertyListDecoder().decode(Contents.self, from: data),
              contents.formatVersion == Self.formatVersion,
              contents.appVersion == appVersion,
              contents.timeZone == timeZoneIdentifier
        else { return nil }
        return Dictionary(contents.files.map { ($0.path, $0.file) }, uniquingKeysWith: { $1 })
    }

    /// Replaces the cache with `files`. The data goes to a temporary file that
    /// is moved over the old one, so a reader sees the old cache or the new
    /// one and a crash mid-write leaves the old one.
    ///
    /// - Throws: whatever creating the folder, encoding or writing throws.
    func write(_ files: [String: CachedFile]) throws {
        let contents = Contents(
            formatVersion: Self.formatVersion,
            appVersion: appVersion,
            timeZone: timeZoneIdentifier,
            files: files.sorted { $0.key < $1.key }.map { StoredFile(path: $0.key, $0.value) }
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(contents)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
