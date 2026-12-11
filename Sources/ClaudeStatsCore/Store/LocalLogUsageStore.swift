import Foundation

/// Real ``UsageStoring`` backed by Claude Code's session JSONL on this Mac
/// (tier 1 of the data layer). Replaces ``MockUsageStore`` in production; the
/// mock stays for previews and for tests of other layers.
///
/// I/O happens once, in the initialiser: the store keeps the parsed events in
/// memory so every protocol method is pure arithmetic and safe to call from the
/// popover's render path. The FSEvents watcher refreshes by building a new
/// store via ``SessionCorpusIndex/rebuild(changed:)``; ``adding(events:)`` is a
/// standalone merge helper that does *not* maintain the index's retention
/// window, so it must not be used on an index-built store.
public struct LocalLogUsageStore: UsageStoring {
    /// Every token-bearing event known to this store, sorted oldest-first.
    ///
    /// When the store is built by ``SessionCorpusIndex`` this only spans the
    /// retention window; older events are folded into ``historicalDailyCells``.
    /// The index does not read files last modified before its chart window
    /// (its `windowDays`, ``chartWindowDays`` by default), so the cells are
    /// complete only for that many days.
    public let events: [UsageEvent]

    /// Daily token/cost cells for events older than the retention window, the
    /// history half of ``dailyUsage(days:)``. Empty when the store was built
    /// from a full parse, where every event is still in ``events``.
    public let historicalDailyCells: [DailyUsageCell: DailyUsageTotals]

    /// Non-fatal problems from the last scan. When the store is built by
    /// ``SessionCorpusIndex`` this is a *sample* (at most
    /// ``SessionCorpusIndex/skippedSampleLimit`` per file), not a complete
    /// list — the exact total lives on
    /// ``SessionCorpusIndex/skippedLineCount``. A full parse carries one entry
    /// per malformed or truncated JSONL line. Never thrown, because a
    /// half-written final line is the normal state of an active session.
    public let skippedLines: [ClaudeStatsError]

    /// Clock, injected so windows and "today" are testable. Defaults to `Date()`.
    public let nowProvider: @Sendable () -> Date

    /// Calendar for every local-day boundary: ``estimatedCostToday()``'s
    /// midnight and ``dailyUsage(days:)``'s day buckets.
    /// Injected so tests don't depend on the machine's time zone.
    public let calendar: Calendar

    // MARK: - Init

    /// Build from already-parsed events (used by tests and by incremental refresh).
    public init(
        events: [UsageEvent],
        skippedLines: [ClaudeStatsError] = [],
        historicalDailyCells: [DailyUsageCell: DailyUsageTotals] = [:],
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.historicalDailyCells = historicalDailyCells
        // `adding(events:)` merges two individually-sorted sequences; skip the
        // O(n log n) resort of the whole accumulated history when the
        // concatenation is already in order, which is the common case for an
        // incremental refresh.
        let alreadySorted = zip(events, events.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp }
        self.events = alreadySorted ? events : events.sorted { $0.timestamp < $1.timestamp }
        self.skippedLines = skippedLines
        self.calendar = calendar
        self.nowProvider = now
    }

    /// Scan `<configDirectory>/projects/**/*.jsonl` and index the result.
    ///
    /// - Throws: ``ClaudeStatsError/configDirectoryNotFound`` when
    ///   `configDirectory` isn't an existing directory.
    public init(
        configDirectory: URL,
        parser: SessionLogParser = SessionLogParser(),
        fileManager: FileManager = .default,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: configDirectory.path, isDirectory: &isDir),
              isDir.boolValue
        else { throw ClaudeStatsError.configDirectoryNotFound }

        let result = parser.parseAllSessions(inConfigDirectory: configDirectory)
        self.init(
            events: result.events,
            skippedLines: result.skippedLines,
            calendar: calendar,
            now: now
        )
    }

    /// Scan the config directory resolved by ``ClaudeConfigDirectory``
    /// (`$CLAUDE_CONFIG_DIR`, else `~/.claude`).
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        parser: SessionLogParser = SessionLogParser(),
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        let directory = try ClaudeConfigDirectory.resolve(environment: environment)
        try self.init(
            configDirectory: directory,
            parser: parser,
            calendar: calendar,
            now: now
        )
    }

    /// Copy of this store with extra events folded in — the incremental-refresh
    /// path for when the watcher reports a single changed session file.
    ///
    /// Does not deduplicate by ``ReplyKey``: an event whose key the store
    /// already holds counts again. Callers must pass only replies the store
    /// does not already hold.
    public func adding(events newEvents: [UsageEvent], skippedLines newSkipped: [ClaudeStatsError] = []) -> LocalLogUsageStore {
        LocalLogUsageStore(
            events: events + newEvents,
            skippedLines: skippedLines + newSkipped,
            historicalDailyCells: historicalDailyCells,
            calendar: calendar,
            now: nowProvider
        )
    }

    // MARK: - UsageStoring

    /// Tokens per known ``Entrypoint`` inside `window`, ending at "now".
    ///
    /// Events whose `entrypoint` this version doesn't recognise are omitted —
    /// the breakdown's rows are a fixed, known set — but they still count in
    /// ``estimatedCostToday()`` and ``dailyUsage(days:)``, so no spend goes
    /// missing from the totals.
    public func entrypointBreakdown(for window: TimeWindow) throws -> EntrypointBreakdown {
        let now = nowProvider()
        var totals: [Entrypoint: TokenUsage] = [:]
        for event in events(in: window.startDate(endingAt: now), to: now) {
            guard let entrypoint = event.entrypoint else { continue }
            totals[entrypoint] = totals[entrypoint, default: .zero] + event.usage
        }
        return EntrypointBreakdown(window: window, usageByEntrypoint: totals)
    }

    /// Sums every window in one walk of the widest one instead of one walk per
    /// window: `events(in:to:)` binary-searches to the widest window's start,
    /// then each event is folded into every narrower window it also falls in.
    /// ``TimeWindow``'s three cases are nested suffixes of "now", so this
    /// covers all of them without re-scanning from the start for each.
    public func entrypointBreakdowns(for windows: [TimeWindow]) throws -> [TimeWindow: EntrypointBreakdown] {
        guard let widest = windows.max(by: { $0.duration < $1.duration }) else { return [:] }
        let now = nowProvider()
        var totals: [TimeWindow: [Entrypoint: TokenUsage]] = [:]
        for event in events(in: widest.startDate(endingAt: now), to: now) {
            guard let entrypoint = event.entrypoint else { continue }
            for window in windows where event.timestamp >= window.startDate(endingAt: now) {
                let running = totals[window, default: [:]][entrypoint] ?? .zero
                totals[window, default: [:]][entrypoint] = running + event.usage
            }
        }
        return Dictionary(uniqueKeysWithValues: windows.map {
            ($0, EntrypointBreakdown(window: $0, usageByEntrypoint: totals[$0] ?? [:]))
        })
    }

    /// Estimated spend since local midnight, per ``calendar``. Events on models
    /// with no pricing entry contribute `0`.
    public func estimatedCostToday() throws -> Double {
        let now = nowProvider()
        let midnight = calendar.startOfDay(for: now)
        return events(in: midnight, to: now).reduce(0) { $0 + $1.estimatedCostUSD }
    }

    /// Daily token and cost history for the last `days` local days, ending with
    /// today.
    ///
    /// Answered from two halves that never overlap: events still inside the
    /// retention window come from ``events``, everything older from the
    /// ``historicalDailyCells`` the fold left behind. A full-parse store has an
    /// empty second half and reads entirely from the first.
    ///
    /// On a store built by ``SessionCorpusIndex``, `days` beyond the index's
    /// chart window (its `windowDays`) gives incomplete history: the index
    /// skips files last modified before that window, so their older usage is
    /// in neither half.
    ///
    /// Days are walked with ``calendar`` rather than by adding 86 400 seconds,
    /// so the day after a DST transition is still one day long.
    public func dailyUsage(days: Int) throws -> DailyUsageHistory {
        guard days > 0 else { return .empty }
        let now = nowProvider()
        let today = calendar.startOfDay(for: now)
        guard let windowStart = Self.windowStart(days: days, endingAt: now, calendar: calendar) else {
            return .empty
        }

        var cells: [DailyUsageCell: DailyUsageTotals] = [:]
        for (cell, totals) in historicalDailyCells where cell.day >= windowStart {
            cells[cell, default: DailyUsageTotals()].merge(totals)
        }
        var dayResolver = LocalDayResolver(calendar: calendar)
        for event in events(in: windowStart, to: now) where DailyUsageTotals.countsTowardsDailyHistory(event) {
            let cell = DailyUsageCell(
                day: dayResolver.day(for: event.timestamp),
                modelID: event.modelID,
                entrypoint: event.entrypoint
            )
            cells[cell, default: DailyUsageTotals()].add(event)
        }

        // The axis starts at the oldest day that actually has usage, not at the
        // requested window start — see ``DailyUsageHistory/days``.
        guard let firstDay = cells.keys.map(\.day).min() else { return .empty }
        var axis: [Date] = []
        var cursor = firstDay
        while cursor <= today {
            axis.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        var totalByDay: [Date: DailyUsageTotals] = [:]
        var sourceByDay: [Entrypoint?: [Date: DailyUsageTotals]] = [:]
        var familyByDay: [ModelFamily?: [Date: DailyUsageTotals]] = [:]
        for (cell, totals) in cells {
            totalByDay[cell.day, default: DailyUsageTotals()].merge(totals)
            // An `entrypoint` this version doesn't recognise keeps its tokens,
            // under the `nil` key — the model split has always worked that way,
            // and dropping them here made the source series quietly sum to less
            // than `total`, which a stacked chart draws as usage that isn't
            // there.
            sourceByDay[cell.entrypoint, default: [:]][cell.day, default: DailyUsageTotals()].merge(totals)
            let family = cell.modelID.flatMap(ModelFamily.inferred(fromModelID:))
            familyByDay[family, default: [:]][cell.day, default: DailyUsageTotals()].merge(totals)
        }

        func series(_ byDay: [Date: DailyUsageTotals]) -> [DailyUsagePoint] {
            axis.map { day in
                let totals = byDay[day] ?? DailyUsageTotals()
                return DailyUsagePoint(day: day, usage: totals.usage, estimatedCostUSD: totals.estimatedCostUSD)
            }
        }

        // Dense over every known source, including ones that did nothing — but
        // the unrecognised bucket only when it has something in it, so the
        // popover's "Other" band appears exactly when there is other usage.
        var bySource: [Entrypoint?: [DailyUsagePoint]] = Dictionary(
            uniqueKeysWithValues: Entrypoint.allCases.map { ($0, series(sourceByDay[$0] ?? [:])) }
        )
        if let unrecognised = sourceByDay[Entrypoint?.none] {
            bySource[Entrypoint?.none] = series(unrecognised)
        }

        return DailyUsageHistory(
            days: axis,
            total: series(totalByDay),
            bySource: bySource,
            byModelFamily: familyByDay.mapValues(series)
        )
    }

    // MARK: - Derived values

    /// How many days of local history the store is expected to be able to
    /// answer per-event questions about. Sets the floor for
    /// ``SessionCorpusIndex/defaultRetention``, so a query reaching further
    /// back than this has to raise it first.
    public static let localHistoryDays = 8

    /// How many local days the popover's charts cover, today included. The
    /// app's chart window and ``SessionCorpusIndex``'s file cutoff both read
    /// this one value, so a longer chart cannot outrun the files the index
    /// still reads.
    public static let chartWindowDays = 30

    /// Local midnight of the oldest day ``dailyUsage(days:)`` covers for `days`
    /// days ending with the day `now` falls in. `nil` when `calendar` cannot
    /// step back that far.
    static func windowStart(days: Int, endingAt now: Date, calendar: Calendar) -> Date? {
        calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now))
    }

    /// Events with `start <= timestamp <= end`. `events` is sorted, so this is a
    /// contiguous slice.
    public func events(in start: Date, to end: Date) -> ArraySlice<UsageEvent> {
        guard start <= end else { return [] }
        let lower = events.partitioningIndex { $0.timestamp >= start }
        let upper = events.partitioningIndex { $0.timestamp > end }
        return events[lower..<upper]
    }
}

private extension Array {
    /// First index where `belongsInSecondPartition` becomes true, assuming the
    /// array is already partitioned by it (binary search).
    func partitioningIndex(where belongsInSecondPartition: (Element) -> Bool) -> Int {
        var low = startIndex
        var high = endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if belongsInSecondPartition(self[mid]) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }
}
