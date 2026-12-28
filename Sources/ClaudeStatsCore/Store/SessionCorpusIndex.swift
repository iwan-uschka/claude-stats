import Foundation
import os

/// Incremental builder of ``LocalLogUsageStore`` snapshots.
///
/// The naive refresh path — reparse every session JSONL under
/// `projects/` — costs ~4.5s and hundreds of MB on a real multi-GB corpus,
/// and the FSEvents watcher triggers it every couple of seconds while a
/// session is active. This index makes ``rebuild(changed:)`` cheap enough to
/// run on every watcher batch:
///
/// - **Stat only what the batch named.** Handed the watcher's
///   ``FileChangeBatch``, a rebuild stats just the `.jsonl` paths in it and
///   reparses those whose modification date or size differs from the cached
///   entry; a path that no longer stats is dropped, which is how deletions and
///   the old half of a rename are caught. Without a batch — the launch
///   rebuild — it enumerates and stats the whole corpus instead, and that same
///   full scan is the fallback whenever the batch can't be trusted to be
///   complete: the first rebuild, dropped FSEvents, a removed or renamed
///   directory. So edits made while the app wasn't looking are still picked
///   up; they just wait for a full scan rather than being found by one every
///   time.
/// - **Read only files that can hold charted usage.** The app charts the last
///   ``windowDays`` local days. A file whose modification date lies before the
///   start of that window, less one day of margin, cannot hold an event inside
///   it, because a line is written before the file's modification date. Such a
///   file is not read, and its entry is dropped when it was cached or aged out.
///   A file that is written to later has a new modification date and is read.
/// - **Retain per-event data only inside the retention window.** Events older
///   than ``retention`` are folded into per-day ``DailyUsageCell`` totals, the
///   only thing any query needs from deep history (see
///   ``LocalLogUsageStore/historicalDailyCells``). This keeps the in-memory
///   event array proportional to recent activity instead of lifetime usage.
/// - **Keep the parsed files on disk.** With a ``SessionCorpusCache``, the first
///   full scan starts from the cached entries, so only files that are new or
///   whose path, size or modification date moved are read. The index writes
///   the cache only when a file was reparsed or dropped, or no usable cache
///   was loaded: at once after the first scan, then at most once per
///   ``cacheWriteInterval``, on a queue of its own.
///
/// - **Count each reply once, across files.** Claude Code can write one reply
///   as several lines and a resumed session copies lines into a new file, so
///   the same ``ReplyKey`` can occur many times. The parser collapses repeats
///   inside a file. This index collapses them across files, before anything is
///   folded, with three structures: `best` holds the earliest copy of every
///   reply (ties go to the path that sorts first), `others` holds the remaining
///   copies of replies that more than one file carries, and each file keeps the
///   copies it lost in `shadowed`, unfolded and complete. Only the file that
///   holds the best copy counts it. When that copy is removed or displaced, the
///   next one is moved from its file's `shadowed` into its totals, or the
///   displaced file counts it no more. A displaced copy that is already folded
///   cannot be subtracted, so its file is parsed again and rebuilt around the
///   new owner. After any sequence of rebuilds the totals are those of one
///   fresh parse.
///
/// Not thread-safe: confine each instance to one serial queue (the app uses
/// its rebuild queue), the first scan included. The initialiser only resolves
/// the config directory and reads no session file; the first
/// ``rebuild(changed:)`` loads the cache and does the initial scan.
public final class SessionCorpusIndex {
    /// A registered copy of a reply, by file ID.
    private struct Slot {
        var timestamp: Date
        var file: UInt32
    }

    /// Files whose copy of a reply changed hands during one registry update.
    private struct OwnershipChanges {
        var affected: [UInt32: Set<ReplyKey>] = [:]
        mutating func note(_ key: ReplyKey, file: UInt32) { affected[file, default: []].insert(key) }
    }

    /// How long individual events are kept before being folded into
    /// ``DailyUsageCell`` totals. Must cover the longest per-event
    /// query, so it is derived from both: every ``TimeWindow`` and
    /// ``LocalLogUsageStore/localHistoryDays`` (8 days). A new, longer window
    /// case widens retention automatically instead of silently
    /// under-reporting.
    public static let defaultRetention: TimeInterval = max(
        TimeInterval(LocalLogUsageStore.localHistoryDays) * 86_400,
        TimeWindow.allCases.map(\.duration).max() ?? 0
    )

    /// Per-file cap on retained skipped-line errors. A half-written last line
    /// is the normal state of an active session file, so these accumulate one
    /// per active file; the cap only guards against a pathological file
    /// producing thousands.
    public static let skippedSampleLimit = 5

    /// Signpost emitter for ``rebuild(changed:)``'s phases, so the real cost of
    /// an FSEvent-triggered rebuild can be read off an Instruments trace
    /// instead of guessed at. Record with:
    ///
    /// ```
    /// xcrun xctrace record --template 'os_signpost' --launch ClaudeStats.app
    /// ```
    ///
    /// Signposts compile to a cheap "is anyone listening?" check when nothing
    /// is recording, so these stay always-on rather than hiding behind a
    /// build flag. Five interval names are emitted, the first two mutually
    /// exclusive — each rebuild takes one branch or the other. A healthy
    /// steady-state trace is one `StatPass` at launch and one `ScopedScan` per
    /// coalesced write; a `StatPass` per write means something keeps forcing
    /// the full path.
    ///
    /// - `StatPass` — one per *full* rebuild, spanning enumeration + sort of
    ///   the session files and the per-file `resourceValues` stat. It
    ///   *encloses* the `Reparse` and `Fold` intervals below (the scan and the
    ///   reparse-or-skip decision share one loop, and instrumentation must not
    ///   restructure that), so the stat-only cost is
    ///   `StatPass − Σ Reparse − Σ Fold`. That residual still includes the
    ///   per-file `contains(where:)` scan (over every retained event of every
    ///   unchanged file) that decides whether a fold is even needed.
    /// - `ScopedScan` — one per *batch-scoped* rebuild, over the stat of just
    ///   the named paths plus the retention sweep across the rest of the index.
    ///   Encloses the same `Reparse`/`Fold` intervals. `named:` is how many
    ///   `.jsonl` changes the batch carried, against which `reparsed:` and
    ///   `removed:` say how many were real news — a large `named:` with
    ///   `reparsed: 0` means the debounce window is collecting touches that
    ///   change nothing.
    /// - `Reparse` — one per file that actually got reparsed, around the parse
    ///   call alone; files skipped by the mtime/size check emit nothing, so
    ///   the count of intervals is the churn rate and their sum is the real
    ///   reparse cost.
    /// - `Fold` — one per file whose retained events are swept for the
    ///   fold-past-cutoff pass, covering both unchanged files (aged-out
    ///   events) and freshly reparsed files (fresh events already past the
    ///   cutoff on arrival).
    /// - `SnapshotAssembly` — one per rebuild, over the event concatenation
    ///   and historical-fold merge that builds the returned store.
    private static let signposter = OSSignposter(
        subsystem: "com.creativytool.claude-stats",
        category: "RebuildPerf"
    )

    /// Minimum time between two cache writes while the index keeps changing.
    /// A first scan that has something to write does so at once, without
    /// waiting for this.
    public static let defaultCacheWriteInterval: TimeInterval = 300

    private static let logger = Logger(subsystem: "com.creativytool.claude-stats", category: "SessionCorpusCache")

    private let configDirectory: URL
    /// Further `projects` directories to read next to `<configDirectory>/projects`,
    /// asked again on every rebuild so a directory that appears or disappears
    /// while the app runs is seen. See ``init(configDirectory:parser:retention:windowDays:calendar:cache:cacheWriteInterval:cacheWriteFailed:now:extraProjectsDirectories:parseFile:)``.
    private let extraProjectsDirectories: () -> [URL]
    private let retention: TimeInterval
    /// Local days the charts cover. See ``windowFileCutoff(now:)``.
    private let windowDays: Int
    private let calendar: Calendar
    private let nowProvider: @Sendable () -> Date
    /// Parse seam, injectable so tests can count which files get reparsed.
    private let parseFile: (URL) -> SessionLogParser.ParseResult

    private let cache: SessionCorpusCache?
    private let cacheWriteInterval: TimeInterval
    /// Told about a failed cache write. The app keeps working without a cache,
    /// so the default only logs.
    private let cacheWriteFailed: @Sendable (Error) -> Void
    /// Runs the cache writes, off whichever queue the index is confined to.
    private let cacheWriteQueue = DispatchQueue(
        label: "com.creativytool.claude-stats.session-cache-write",
        qos: .utility
    )
    /// Whether the files differ from what the last cache write (or the cache
    /// loaded at launch) holds.
    private var cacheIsStale = false
    private var lastCacheWrite: Date?

    private var files: [String: CachedFile] = [:]

    /// Small stable numbers for paths, so a registry slot is 16 bytes instead of
    /// carrying a path string. Never reused.
    private var fileIDs: [String: UInt32] = [:]
    private var filePaths: [String] = []

    /// The earliest copy of every keyed reply in the corpus. The file in it is
    /// the only one that counts the reply.
    private var best: [ReplyKey: Slot] = [:]
    /// The other copies of replies that more than one file carries.
    private var others: [ReplyKey: [Slot]] = [:]

    /// Every session path the last full scan saw, ascending — the deterministic
    /// order the snapshot assembly walks. `SessionLogParser.sessionFileURLs`
    /// already yields paths sorted, so a full scan just keeps what it enumerated
    /// rather than re-sorting 13.5k strings; a scoped rebuild maintains the
    /// order incrementally through ``insert(path:)`` / ``remove(path:)``.
    ///
    /// A superset of `files.keys`: a path that vanished between the stat and the
    /// assembly stays listed and is skipped when its entry doesn't resolve.
    private var orderedPaths: [String] = []

    /// `false` until one full scan has populated ``orderedPaths``. Until then a
    /// scoped rebuild has no baseline to narrow against, so the first rebuild is
    /// always a full one even when handed a batch.
    private var hasScannedFullCorpus = false

    /// The `projects` directories the last full scan read, as paths. A scoped
    /// rebuild only trusts its batch while this is still the current set: a
    /// directory that joined or left cannot be told apart from noise by the
    /// paths of one batch.
    private var scannedRoots: [String] = []

    /// - Parameters:
    ///   - environment: consulted for `$CLAUDE_CONFIG_DIR`, like the stores.
    ///   - retention: see ``defaultRetention``.
    ///   - extraProjectsDirectories: see the designated initialiser.
    /// - Throws: ``ClaudeStatsError/configDirectoryNotFound``.
    public convenience init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        parser: SessionLogParser = SessionLogParser(),
        retention: TimeInterval = SessionCorpusIndex.defaultRetention,
        windowDays: Int = LocalLogUsageStore.chartWindowDays,
        calendar: Calendar = .current,
        cache: SessionCorpusCache? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        extraProjectsDirectories: @escaping () -> [URL] = { [] }
    ) throws {
        let directory = try ClaudeConfigDirectory.resolve(environment: environment)
        self.init(
            configDirectory: directory,
            parser: parser,
            retention: retention,
            windowDays: windowDays,
            calendar: calendar,
            cache: cache,
            now: now,
            extraProjectsDirectories: extraProjectsDirectories
        )
    }

    /// - Parameter extraProjectsDirectories: `projects` directories to read in
    ///   addition to `<configDirectory>/projects`, for logs that live outside
    ///   the config directory (see ``CswapSessionLogs``). Called on every
    ///   rebuild, on the index's queue, and may return a different list each
    ///   time. Directories that do not exist or cannot be read count for
    ///   nothing. A change in the list makes the next rebuild a full scan, so a
    ///   directory added reads in whole and a directory removed takes its files
    ///   out of the totals. A reply a file in one directory shares with a file
    ///   in another counts once, like any other repeated reply.
    public init(
        configDirectory: URL,
        parser: SessionLogParser = SessionLogParser(),
        retention: TimeInterval = SessionCorpusIndex.defaultRetention,
        windowDays: Int = LocalLogUsageStore.chartWindowDays,
        calendar: Calendar = .current,
        cache: SessionCorpusCache? = nil,
        cacheWriteInterval: TimeInterval = SessionCorpusIndex.defaultCacheWriteInterval,
        cacheWriteFailed: (@Sendable (Error) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        extraProjectsDirectories: @escaping () -> [URL] = { [] },
        parseFile: ((URL) -> SessionLogParser.ParseResult)? = nil
    ) {
        self.configDirectory = configDirectory
        self.extraProjectsDirectories = extraProjectsDirectories
        self.retention = retention
        self.windowDays = windowDays
        self.calendar = calendar
        self.cache = cache
        self.cacheWriteInterval = cacheWriteInterval
        self.cacheWriteFailed = cacheWriteFailed ?? { error in
            Self.logger.error("Could not write the session cache: \(String(describing: error), privacy: .public)")
        }
        self.nowProvider = now
        self.parseFile = parseFile ?? { parser.parse(fileAt: $0) }
    }

    /// Bring the index up to date with the on-disk corpus and return a store
    /// snapshot. Reparses only files whose (modification date, size) changed;
    /// drops entries for deleted files and files that left the chart window;
    /// folds events that aged past the retention cutoff since the last rebuild.
    ///
    /// - Parameter batch: the watcher batch that triggered this rebuild, when
    ///   there is one. Given a batch, only the `.jsonl` paths it names are
    ///   stat-ed and reparsed, which is what keeps a rebuild off the
    ///   O(corpus) enumeration. Passing `nil` — the launch rebuild, or any
    ///   caller with no batch to hand — scans the whole corpus. A batch is
    ///   ignored (and the full scan runs anyway) before the first full scan
    ///   has built a baseline, when the OS says it dropped events
    ///   (``FileChangeBatch/requiresFullRescan``), and when a directory was
    ///   removed or renamed
    ///   (``FileChangeBatch/containsRemovedOrRenamedDirectory``) — FSEvents
    ///   names no children for those, so the batch is not a complete account
    ///   of what changed. The same goes when the set of `projects` directories
    ///   differs from the one the last full scan read.
    public func rebuild(changed batch: FileChangeBatch? = nil) -> LocalLogUsageStore {
        let now = nowProvider()
        let cutoff = now.addingTimeInterval(-retention)
        let fileCutoff = windowFileCutoff(now: now)
        let roots = currentRoots()

        if let batch,
           hasScannedFullCorpus,
           !batch.requiresFullRescan,
           !batch.containsRemovedOrRenamedDirectory,
           roots.map(\.path) == scannedRoots {
            scan(
                changes: batch.contentChanges(withExtension: "jsonl"),
                roots: roots,
                before: cutoff,
                fileCutoff: fileCutoff
            )
        } else {
            scanFullCorpus(roots: roots, before: cutoff, fileCutoff: fileCutoff)
        }

        let snapshot = assembleSnapshot()
        writeCacheIfDue(now: now)
        return snapshot
    }

    /// Files last modified before this are not read. The start of the oldest
    /// charted day (see ``LocalLogUsageStore/dailyUsage(days:)``) less one day
    /// of margin, for a clock that is a little off between the writer of a
    /// line and the writer of the file date. Reads everything when the
    /// calendar cannot step back that far.
    func windowFileCutoff(now: Date) -> Date {
        guard let windowStart = LocalLogUsageStore.windowStart(days: windowDays, endingAt: now, calendar: calendar),
              let cutoff = calendar.date(byAdding: .day, value: -1, to: windowStart)
        else { return .distantPast }
        return cutoff
    }

    // MARK: - Cache

    /// Starts the first scan from the cached entries. Anything unusable in the
    /// cache leaves the index empty, so every file is parsed.
    private func loadCache() {
        guard let cache else { return }
        guard let cached = cache.load() else {
            cacheIsStale = true
            return
        }
        for path in cached.keys.sorted() {
            guard let entry = cached[path] else { continue }
            files[path] = entry
            // Entries were written consistent with one registry, so building
            // it from their copies needs no ownership changes applied.
            var changes = OwnershipChanges()
            updateRegistry(file: fileID(for: path), from: [], to: entry.copies, changes: &changes)
        }
    }

    /// Hands the current files to the cache writer when they changed and the
    /// last write is at least ``cacheWriteInterval`` old. A failed write is not
    /// retried on its own. The next write happens after a later change, once
    /// the interval has passed.
    private func writeCacheIfDue(now: Date) {
        guard let cache, cacheIsStale else { return }
        if let lastCacheWrite {
            let elapsed = now.timeIntervalSince(lastCacheWrite)
            if elapsed >= 0, elapsed < cacheWriteInterval { return }
        }
        cacheIsStale = false
        lastCacheWrite = now
        let snapshot = files
        let failed = cacheWriteFailed
        cacheWriteQueue.async {
            do { try cache.write(snapshot) } catch { failed(error) }
        }
    }

    /// Blocks until every queued cache write has finished. For tests.
    func waitForCacheWrites() {
        cacheWriteQueue.sync {}
    }

    // MARK: - Scanning

    /// Enumerate and stat every session file under the `projects/` directories
    /// (see ``currentRoots()``), reparsing the
    /// ones whose (modification date, size) moved and dropping entries for the
    /// ones that are gone or older than `fileCutoff`. Rebuilds
    /// ``orderedPaths`` from the enumeration.
    private func scanFullCorpus(roots: [URL], before cutoff: Date, fileCutoff: Date) {
        if !hasScannedFullCorpus { loadCache() }
        var seen = Set<String>()
        // Scan order, retained: `sessionFileURLs` already yields paths sorted, so
        // this *is* the deterministic assembly order the snapshot loop needs.
        // Re-deriving it there with `files.keys.sorted()` sorted the same 13.5k
        // strings a second time on every rebuild.
        var scannedPaths: [String] = []
        var reparsedCount = 0
        let statPass = Self.signposter.beginInterval("StatPass", id: Self.signposter.makeSignpostID())
        for url in SessionLogParser.sessionFileURLs(inProjectsDirectories: roots) {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modificationDate = values.contentModificationDate,
                  let fileSize = values.fileSize
            else { continue }  // vanished mid-scan; next rebuild sees the truth
            // Left out of `seen`, so a cached entry for it is dropped below.
            guard modificationDate >= fileCutoff else { continue }
            let path = url.path
            seen.insert(path)
            scannedPaths.append(path)

            if var cached = files[path],
               cached.modificationDate == modificationDate,
               cached.fileSize == fileSize {
                // Unchanged on disk — just fold whatever aged past the cutoff.
                // The `contains` pre-check keeps untouched files off the fold
                // path entirely; it is deliberately *not* inside
                // `foldAgedEvents`, where the reparse path below wants the fold
                // (and its signpost) unconditionally.
                if cached.recentEvents.contains(where: { $0.timestamp < cutoff }) {
                    foldAgedEvents(of: &cached, before: cutoff)
                    files[path] = cached
                }
                continue
            }

            reparse(url, path: path, modificationDate: modificationDate, fileSize: fileSize, before: cutoff)
            reparsedCount += 1
        }
        for path in files.keys where !seen.contains(path) { drop(path: path, before: cutoff) }
        orderedPaths = scannedPaths
        scannedRoots = roots.map(\.path)
        hasScannedFullCorpus = true
        Self.signposter.endInterval(
            "StatPass", statPass,
            "scanned: \(seen.count), reparsed: \(reparsedCount)"
        )
    }

    /// Stat and reparse only the paths `changes` names, then sweep the retention
    /// cutoff across the whole index.
    ///
    /// Deletions are detected the same way the full scan gets them for free —
    /// by the file not being there. A `stat` that fails is taken as "gone", which
    /// covers `.removed` and the *old* half of a `.renamed` pair (that path
    /// 404s), while the new half stats fine and is inserted. `.metadata`-only
    /// touches never reach here: ``FileChangeBatch/contentChanges`` already
    /// dropped them.
    ///
    /// The retention sweep is deliberately over every known file, not just the
    /// named ones: aging out is a property of the clock, so it happens to files
    /// nothing has written to. It is cheap — an in-memory `contains` per file,
    /// no `stat`, no enumeration — and files just reparsed above were folded on
    /// the way in, so the sweep finds nothing left to fold for them and can't
    /// double-count.
    private func scan(changes: [FileChange], roots: [URL], before cutoff: Date, fileCutoff: Date) {
        let scopedScan = Self.signposter.beginInterval("ScopedScan", id: Self.signposter.makeSignpostID())
        var reparsedCount = 0
        var removedCount = 0
        let prefixes = roots.map { projectsPrefixes(for: $0) }

        for change in changes {
            // Batch paths come from FSEvents in fully resolved form, which need
            // not be the spelling the cache is keyed by. Skip anything that
            // isn't this corpus in either spelling.
            guard let path = cacheKey(for: change.path, prefixes: prefixes) else { continue }
            let url = URL(fileURLWithPath: path)

            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modificationDate = values.contentModificationDate,
                  let fileSize = values.fileSize
            else {
                if drop(path: path, before: cutoff) { removedCount += 1 }
                remove(path: path)
                continue
            }

            // Touched, but last written before the chart window: same as gone.
            guard modificationDate >= fileCutoff else {
                if drop(path: path, before: cutoff) { removedCount += 1 }
                remove(path: path)
                continue
            }

            if let cached = files[path],
               cached.modificationDate == modificationDate,
               cached.fileSize == fileSize {
                // Named but unchanged: a write that reverted inside the
                // debounce window, or a touch that survived the metadata
                // filter. The sweep below still ages its events.
                continue
            }

            // New to the index — a `.created`, or the new half of a rename.
            if files[path] == nil { insert(path: path) }
            reparse(url, path: path, modificationDate: modificationDate, fileSize: fileSize, before: cutoff)
            reparsedCount += 1
        }

        // Files the window moved past while the app ran leave the index, as
        // the next launch's full scan would leave them out.
        var aged: [String] = []
        for path in orderedPaths {
            guard var cached = files[path] else { continue }
            if cached.modificationDate < fileCutoff {
                aged.append(path)
                continue
            }
            guard cached.recentEvents.contains(where: { $0.timestamp < cutoff }) else { continue }
            foldAgedEvents(of: &cached, before: cutoff)
            files[path] = cached
        }
        for path in aged {
            if drop(path: path, before: cutoff) { removedCount += 1 }
            remove(path: path)
        }

        Self.signposter.endInterval(
            "ScopedScan", scopedScan,
            "named: \(changes.count), reparsed: \(reparsedCount), removed: \(removedCount)"
        )
    }

    /// Reparse `url` from scratch and cache the result under `path`, discarding
    /// whatever was there — so a fold that already happened for this file is
    /// rebuilt rather than added to. A file that could not be read is cached
    /// empty, under a size that never matches, so it is read again later.
    private func reparse(
        _ url: URL,
        path: String,
        modificationDate: Date,
        fileSize: Int,
        before cutoff: Date
    ) {
        cacheIsStale = true
        let reparse = Self.signposter.beginInterval("Reparse", id: Self.signposter.makeSignpostID())
        let result = parseFile(url)
        Self.signposter.endInterval(
            "Reparse", reparse,
            "bytes: \(fileSize), events: \(result.events.count)"
        )

        let id = fileID(for: path)
        let previous = files[path]?.copies ?? []
        let current = result.events
            .compactMap { event in event.replyKey.map { KeyedCopy(key: $0, timestamp: event.timestamp) } }
            .sorted { $0.key < $1.key }

        // Registry first, so the file's own entry below is built against the
        // final owner of every reply it carries.
        var changes = OwnershipChanges()
        updateRegistry(file: id, from: previous, to: current, changes: &changes)

        var counted: [UsageEvent] = []
        var shadowed: [UsageEvent] = []
        counted.reserveCapacity(result.events.count)
        for event in result.events {
            if let key = event.replyKey, best[key]?.file != id {
                shadowed.append(event)
            } else {
                counted.append(event)
            }
        }
        var entry = CachedFile(
            modificationDate: modificationDate,
            // A file that could not be read gets a size no stat returns, so
            // the next full scan, this launch or a later one, reads it again.
            fileSize: result.readFailed ? -1 : fileSize,
            recentEvents: counted,
            dailyCells: [:],
            skippedCount: result.skippedLines.count,
            skippedSamples: Array(result.skippedLines.prefix(Self.skippedSampleLimit)),
            copies: current,
            shadowed: shadowed
        )
        // Fresh events can already be past the cutoff on arrival, so a
        // just-parsed file folds too.
        foldAgedEvents(of: &entry, before: cutoff)
        files[path] = entry
        applyOwnershipChanges(changes, before: cutoff)
    }

    // MARK: - Reply registry

    private func fileID(for path: String) -> UInt32 {
        if let id = fileIDs[path] { return id }
        let id = UInt32(filePaths.count)
        fileIDs[path] = id
        filePaths.append(path)
        return id
    }

    /// Whether `lhs` is the copy that should count rather than `rhs`: earlier
    /// timestamp, then the path that sorts first.
    private func isPreferred(_ lhs: Slot, over rhs: Slot) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        return filePaths[Int(lhs.file)] < filePaths[Int(rhs.file)]
    }

    /// Replace the copies `file` registered (`old`) with `new`, both ascending
    /// by key, touching only keys that differ. A key whose copy kept its
    /// timestamp is left alone, so appending to a file doesn't reshuffle the
    /// files that share its history.
    private func updateRegistry(
        file: UInt32,
        from old: [KeyedCopy],
        to new: [KeyedCopy],
        changes: inout OwnershipChanges
    ) {
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < old.count || newIndex < new.count {
            if newIndex == new.count || (oldIndex < old.count && old[oldIndex].key < new[newIndex].key) {
                unregister(old[oldIndex], file: file, changes: &changes)
                oldIndex += 1
            } else if oldIndex == old.count || new[newIndex].key < old[oldIndex].key {
                register(new[newIndex], file: file, changes: &changes)
                newIndex += 1
            } else {
                if old[oldIndex].timestamp != new[newIndex].timestamp {
                    unregister(old[oldIndex], file: file, changes: &changes)
                    register(new[newIndex], file: file, changes: &changes)
                }
                oldIndex += 1
                newIndex += 1
            }
        }
    }

    private func register(_ copy: KeyedCopy, file: UInt32, changes: inout OwnershipChanges) {
        let slot = Slot(timestamp: copy.timestamp, file: file)
        guard let current = best[copy.key] else {
            best[copy.key] = slot
            return
        }
        if isPreferred(slot, over: current) {
            best[copy.key] = slot
            others[copy.key, default: []].append(current)
            changes.note(copy.key, file: current.file)
        } else {
            others[copy.key, default: []].append(slot)
        }
    }

    private func unregister(_ copy: KeyedCopy, file: UInt32, changes: inout OwnershipChanges) {
        if best[copy.key]?.file == file {
            guard var rest = others[copy.key], !rest.isEmpty else {
                best[copy.key] = nil
                return
            }
            var winner = 0
            for index in rest.indices.dropFirst() where isPreferred(rest[index], over: rest[winner]) {
                winner = index
            }
            let next = rest.remove(at: winner)
            best[copy.key] = next
            others[copy.key] = rest.isEmpty ? nil : rest
            changes.note(copy.key, file: next.file)
        } else if var rest = others[copy.key] {
            rest.removeAll { $0.file == file }
            others[copy.key] = rest.isEmpty ? nil : rest
        }
    }

    /// Make every other file's totals agree with the registry after an update.
    ///
    /// A file that now holds the best copy counts it, moving it out of
    /// `shadowed`. A file that no longer does stops counting it. If the copy is
    /// still among its recent events that is a move into `shadowed`. If it has
    /// been folded, the file is parsed again, which registers nothing new and
    /// rebuilds its entry with the copy shadowed.
    private func applyOwnershipChanges(_ initial: OwnershipChanges, before cutoff: Date) {
        var pending = initial
        var reparses: [String] = []
        for (file, keys) in pending.affected {
            let path = filePaths[Int(file)]
            guard var entry = files[path] else { continue }
            var shadowedByKey: [ReplyKey: Int] = [:]
            for (index, event) in entry.shadowed.enumerated() {
                if let key = event.replyKey { shadowedByKey[key] = index }
            }
            var promoted: [ReplyKey] = []
            var demoted: Set<ReplyKey> = []
            for key in keys {
                let owns = best[key]?.file == file
                if owns, shadowedByKey[key] != nil {
                    promoted.append(key)
                } else if !owns, shadowedByKey[key] == nil {
                    demoted.insert(key)
                }
            }
            guard !promoted.isEmpty || !demoted.isEmpty else { continue }

            if !promoted.isEmpty {
                let promotedSet = Set(promoted)
                var kept: [UsageEvent] = []
                for event in entry.shadowed {
                    if let key = event.replyKey, promotedSet.contains(key) {
                        entry.recentEvents.append(event)
                    } else {
                        kept.append(event)
                    }
                }
                entry.shadowed = kept
                foldAgedEvents(of: &entry, before: cutoff)
            }
            if !demoted.isEmpty {
                var stillRecent: [UsageEvent] = []
                stillRecent.reserveCapacity(entry.recentEvents.count)
                var found = Set<ReplyKey>()
                for event in entry.recentEvents {
                    if let key = event.replyKey, demoted.contains(key) {
                        entry.shadowed.append(event)
                        found.insert(key)
                    } else {
                        stillRecent.append(event)
                    }
                }
                entry.recentEvents = stillRecent
                if found.count < demoted.count { reparses.append(path) }
            }
            files[path] = entry
        }
        pending.affected = [:]

        for path in reparses {
            guard let entry = files[path] else { continue }
            reparse(
                URL(fileURLWithPath: path),
                path: path,
                modificationDate: entry.modificationDate,
                fileSize: entry.fileSize,
                before: cutoff
            )
        }
    }

    /// Forget a file that is gone: release its copies so another file's copy of
    /// the same reply takes over. Returns whether the file was known.
    @discardableResult
    private func drop(path: String, before cutoff: Date) -> Bool {
        guard let entry = files.removeValue(forKey: path) else { return false }
        cacheIsStale = true
        let id = fileID(for: path)
        var changes = OwnershipChanges()
        for copy in entry.copies { unregister(copy, file: id, changes: &changes) }
        applyOwnershipChanges(changes, before: cutoff)
        return true
    }

    /// Move `entry`'s events older than `cutoff` into its daily cells.
    private func foldAgedEvents(of entry: inout CachedFile, before cutoff: Date) {
        // Both `inout` arguments must come from independent locals: passing
        // `&entry.recentEvents` and `&entry.dailyCells` directly lets the
        // release optimizer collapse them onto one base pointer and trip a runtime
        // exclusivity trap. Do not inline these back into the call.
        var recentEvents = entry.recentEvents
        var dailyCells = entry.dailyCells
        let fold = Self.signposter.beginInterval("Fold", id: Self.signposter.makeSignpostID())
        Self.fold(
            events: &recentEvents,
            into: &dailyCells,
            before: cutoff,
            calendar: calendar
        )
        Self.signposter.endInterval("Fold", fold, "events: \(recentEvents.count)")
        entry.recentEvents = recentEvents
        entry.dailyCells = dailyCells
    }

    // MARK: - Path space

    /// The `projects` directories to read now: `<configDirectory>/projects`
    /// first, then whatever ``extraProjectsDirectories`` lists, without a
    /// directory twice.
    private func currentRoots() -> [URL] {
        var roots = [configDirectory.appendingPathComponent("projects", isDirectory: true)]
        var seen = Set(roots.map(\.path))
        for extra in extraProjectsDirectories() where seen.insert(extra.path).inserted {
            roots.append(extra)
        }
        return roots
    }

    /// The two spellings of one `projects/` root a path can arrive in, each with
    /// a trailing separator so a prefix test can't match a sibling directory
    /// whose name merely starts the same:
    ///
    /// - *declared* — the root as ``currentRoots()`` names it, which
    ///   ``ClaudeConfigDirectory/resolve(environment:homeDirectory:fileManager:)``
    ///   only *standardizes*, symlinks and all.
    /// - *resolved* — the same directory with symlinks followed through. FSEvents
    ///   reports paths in this form and nothing else, so it is the only form a
    ///   watcher batch ever carries.
    ///
    /// The two differ whenever the root sits behind a symlink —
    /// `$CLAUDE_CONFIG_DIR` under `/tmp` or `/var/folders/…`, where macOS's
    /// `/var → /private/var` link makes every watcher path `/private/…`. Without
    /// translating between them a scoped rebuild matches nothing, falls through
    /// every path as "not ours", and quietly stops updating.
    ///
    /// `scanned` is whichever of the two the cache is actually keyed by, and
    /// that is `FileManager.enumerator(at:)`'s choice rather than ours: measured
    /// on macOS 15, it hands back *resolved* URLs even when given a declared
    /// path, so `SessionLogParser.sessionFileURLs` yields resolved paths from a
    /// `/var/folders/…` config directory. Rather than bake that in, this checks
    /// the spelling of a key the index already holds and only falls back to the
    /// measured behaviour for an empty root.
    ///
    /// Resolution goes through ``ConfigDirectoryWatcher/resolvedPath(_:)`` rather
    /// than `URL.resolvingSymlinksInPath()` on purpose — see that method for why
    /// the Foundation one gives the wrong answer here. Recomputed per scoped
    /// rebuild (one `realpath` per root, against the corpus-wide enumeration this
    /// lane removes) so that a `projects/` created after launch is picked up.
    private func projectsPrefixes(for root: URL) -> (scanned: String, watched: String) {
        let declared = root.path + "/"
        let resolved = ConfigDirectoryWatcher.resolvedPath(root.path) + "/"
        if declared != resolved {
            if holdsKey(withPrefix: declared) { return (scanned: declared, watched: resolved) }
            if holdsKey(withPrefix: resolved) { return (scanned: resolved, watched: declared) }
        }
        return (scanned: resolved, watched: declared)
    }

    /// Whether some path in ``orderedPaths`` starts with `prefix`. A binary
    /// search, since the list is sorted and can hold the whole corpus.
    private func holdsKey(withPrefix prefix: String) -> Bool {
        let index = Self.insertionIndex(of: prefix, in: orderedPaths)
        return index < orderedPaths.count && orderedPaths[index].hasPrefix(prefix)
    }

    /// `path` as this index keys it, or `nil` when it names something outside
    /// every root (anything under a different directory — a test's own scratch
    /// files, another config directory, a file beside a `projects/` in a session
    /// directory) and so has nothing to update.
    private func cacheKey(for path: String, prefixes: [(scanned: String, watched: String)]) -> String? {
        for prefix in prefixes {
            if path.hasPrefix(prefix.scanned) { return path }
            if path.hasPrefix(prefix.watched) {
                return prefix.scanned + path.dropFirst(prefix.watched.count)
            }
        }
        return nil
    }

    // MARK: - Ordered path maintenance

    /// Splice `path` into ``orderedPaths`` at its sorted position. A no-op when
    /// it is already listed. Binary search rather than append-and-re-sort: a
    /// scoped rebuild touches a handful of paths, and re-sorting the whole
    /// corpus for each of them is the cost this lane exists to remove.
    private func insert(path: String) {
        let index = Self.insertionIndex(of: path, in: orderedPaths)
        guard index == orderedPaths.count || orderedPaths[index] != path else { return }
        orderedPaths.insert(path, at: index)
    }

    /// Drop `path` from ``orderedPaths``. A no-op when it isn't listed.
    private func remove(path: String) {
        let index = Self.insertionIndex(of: path, in: orderedPaths)
        guard index < orderedPaths.count, orderedPaths[index] == path else { return }
        orderedPaths.remove(at: index)
    }

    /// Index of the first element of the ascending `paths` not ordered before
    /// `path` — i.e. where `path` belongs, and where an existing equal entry
    /// would sit.
    private static func insertionIndex(of path: String, in paths: [String]) -> Int {
        var low = 0
        var high = paths.count
        while low < high {
            let middle = low + (high - low) / 2
            if paths[middle] < path {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    // MARK: - Snapshot

    private func assembleSnapshot() -> LocalLogUsageStore {
        let assembly = Self.signposter.beginInterval("SnapshotAssembly", id: Self.signposter.makeSignpostID())
        var events: [UsageEvent] = []
        var skipped: [ClaudeStatsError] = []
        var dailyCells: [DailyUsageCell: DailyUsageTotals] = [:]
        // Walked in `orderedPaths` order — sorted by path, whether a full scan
        // laid it down from `SessionLogParser.sessionFileURLs` or a scoped scan
        // spliced into it — so the assembly is deterministic across launches;
        // Dictionary iteration order would let timestamp ties resolve
        // differently per process. `orderedPaths` is a superset of `files.keys`;
        // a path with no entry is one that vanished before it could be stat-ed.
        for path in orderedPaths {
            guard let entry = files[path] else { continue }
            events.append(contentsOf: entry.recentEvents)
            skipped.append(contentsOf: entry.skippedSamples)
            for (cell, totals) in entry.dailyCells {
                dailyCells[cell, default: DailyUsageTotals()].merge(totals)
            }
        }
        let store = LocalLogUsageStore(
            events: events,
            skippedLines: skipped,
            historicalDailyCells: dailyCells,
            calendar: calendar,
            now: nowProvider
        )
        Self.signposter.endInterval(
            "SnapshotAssembly", assembly,
            "events: \(events.count), days: \(dailyCells.count)"
        )
        return store
    }

    /// Total malformed lines across the corpus (uncapped, unlike the samples
    /// handed to the store) — for diagnostics.
    public var skippedLineCount: Int {
        files.values.reduce(0) { $0 + $1.skippedCount }
    }

    /// Move every event older than `cutoff` from `events` into `daily`.
    /// Parse order within one file is chronological in practice, but a strict
    /// prefix split would silently retain any out-of-order stragglers, so this
    /// partitions by timestamp instead.
    private static func fold(
        events: inout [UsageEvent],
        into daily: inout [DailyUsageCell: DailyUsageTotals],
        before cutoff: Date,
        calendar: Calendar
    ) {
        var kept: [UsageEvent] = []
        kept.reserveCapacity(events.count)
        var days = LocalDayResolver(calendar: calendar)
        for event in events {
            if event.timestamp < cutoff {
                if DailyUsageTotals.countsTowardsDailyHistory(event) {
                    let cell = DailyUsageCell(
                        day: days.day(for: event.timestamp),
                        modelID: event.modelID,
                        entrypoint: event.entrypoint
                    )
                    daily[cell, default: DailyUsageTotals()].add(event)
                }
            } else {
                kept.append(event)
            }
        }
        events = kept
    }
}
