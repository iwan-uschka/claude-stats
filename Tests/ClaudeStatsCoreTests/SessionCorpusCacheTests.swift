import XCTest
@testable import ClaudeStatsCore

/// Coverage for the two ways the index avoids reading session files: the
/// chart-window cutoff, and the parsed-file cache kept between launches.
/// Hermetic: a temp config directory, a frozen clock and a parse-counting seam.
final class SessionCorpusCacheTests: XCTestCase {

    /// `2026-07-15T12:00:00Z`. Every timestamp below is relative to this.
    static let referenceNow = SessionLogParser.parseTimestamp("2026-07-15T12:00:00.000Z")!

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static let appVersion = "1.0 (1)"

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private final class ParseCounter: @unchecked Sendable {
        private(set) var parsedPaths: [String] = []
        /// File names this counter reports as unreadable, as the parser does
        /// when `Data(contentsOf:)` fails.
        var unreadable: Set<String> = []
        func parse(_ url: URL) -> SessionLogParser.ParseResult {
            parsedPaths.append(url.lastPathComponent)
            if unreadable.contains(url.lastPathComponent) { return SessionLogParser.ParseResult(readFailed: true) }
            return SessionLogParser().parse(fileAt: url)
        }
    }

    /// Collects what the index reports about failed cache writes.
    private final class WriteFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Error] = []
        func record(_ error: Error) { lock.lock(); errors.append(error); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return errors.count }
    }

    // MARK: - Fixtures

    private var root: URL!
    private var configDirectory: URL!
    private var projectDirectory: URL!
    private var cacheURL: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("corpus-cache-tests-\(UUID().uuidString)", isDirectory: true)
        configDirectory = root.appendingPathComponent("config", isDirectory: true)
        projectDirectory = configDirectory.appendingPathComponent("projects/-tmp-proj", isDirectory: true)
        cacheURL = root.appendingPathComponent("caches/session-index.plist")
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { [root] in
            if let root { try? FileManager.default.removeItem(at: root) }
        }
    }

    private func assistantLine(
        hoursAgo: Double,
        messageID: String? = nil,
        inputTokens: Int = 100,
        outputTokens: Int = 50,
        text: String? = nil
    ) -> String {
        let timestamp = Self.referenceNow.addingTimeInterval(-hoursAgo * 3600)
        let iso = timestamp.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let identifier = messageID.map { #""id":"\#($0)","# } ?? ""
        let request = messageID.map { #""requestId":"req_\#($0)","# } ?? ""
        let content = text.map { #""content":[{"type":"text","text":"\#($0)"}],"# } ?? ""
        return #"{"type":"assistant","entrypoint":"cli","timestamp":"\#(iso)","isSidechain":false,"sessionId":"s1",\#(request)"message":{\#(identifier)\#(content)"role":"assistant","model":"claude-sonnet-5","usage":{"input_tokens":\#(inputTokens),"output_tokens":\#(outputTokens),"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
    }

    /// Writes a session file. `modified` pins its modification date (whole
    /// seconds), otherwise it is whatever the filesystem says: now, which is
    /// later than the frozen clock and so always inside the window.
    @discardableResult
    private func writeSession(_ name: String, lines: [String], modified: Date? = nil) throws -> URL {
        let url = projectDirectory.appendingPathComponent("\(name).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    private func makeCache(
        url: URL? = nil,
        appVersion: String = SessionCorpusCacheTests.appVersion,
        timeZone: TimeZone = TimeZone(identifier: "UTC")!
    ) -> SessionCorpusCache {
        SessionCorpusCache(url: url ?? cacheURL, appVersion: appVersion, timeZone: timeZone)
    }

    private func makeIndex(
        clock: Clock,
        counter: ParseCounter = ParseCounter(),
        cache: SessionCorpusCache? = nil,
        cacheWriteInterval: TimeInterval = SessionCorpusIndex.defaultCacheWriteInterval,
        failures: WriteFailures? = nil,
        calendar: Calendar = SessionCorpusCacheTests.utc
    ) -> SessionCorpusIndex {
        SessionCorpusIndex(
            configDirectory: configDirectory,
            calendar: calendar,
            cache: cache,
            cacheWriteInterval: cacheWriteInterval,
            cacheWriteFailed: failures.map { failures -> @Sendable (Error) -> Void in { failures.record($0) } },
            now: { clock.now },
            parseFile: { counter.parse($0) }
        )
    }

    /// One full launch: a new index over the same directory and cache, scanned
    /// once, with its cache write finished.
    private func launch(
        clock: Clock,
        counter: ParseCounter = ParseCounter(),
        cache: SessionCorpusCache? = nil
    ) -> LocalLogUsageStore {
        let index = makeIndex(clock: clock, counter: counter, cache: cache ?? makeCache())
        let store = index.rebuild()
        index.waitForCacheWrites()
        return store
    }

    private func change(_ name: String, _ flags: FileChange.Flags = .modified) -> FileChangeBatch {
        FileChangeBatch(changes: [
            FileChange(path: projectDirectory.appendingPathComponent("\(name).jsonl").path, flags: flags)
        ])
    }

    /// Start of the oldest charted day, less a day: `2026-06-15T00:00:00Z`.
    /// Written out so the test does not share the index's arithmetic.
    private static let fileCutoff = SessionLogParser.parseTimestamp("2026-06-15T00:00:00.000Z")!

    // MARK: - Nothing is read at construction

    // breaks-if: SessionCorpusIndex.init starts reading session files or the cache
    func testConstructingTheIndexReadsNoSessionFileAndNoCache() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        _ = launch(clock: Clock(Self.referenceNow))   // leaves a valid cache behind
        let counter = ParseCounter()

        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter, cache: makeCache())
        XCTAssertEqual(counter.parsedPaths, [], "a session file was read before the first scan")

        // Gone before the first scan: only an index that read it at init could still use it.
        try FileManager.default.removeItem(at: cacheURL)
        _ = index.rebuild()
        index.waitForCacheWrites()
        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"], "the cache was read at construction")
    }

    // MARK: - The chart window

    func testTheWindowCutoffIsTheStartOfTheOldestChartedDayLessOneDay() {
        let index = makeIndex(clock: Clock(Self.referenceNow))
        XCTAssertEqual(index.windowFileCutoff(now: Self.referenceNow), Self.fileCutoff)
    }

    /// Both sides of the boundary in the full scan. The next test covers the scoped one.
    // breaks-if: the file cutoff comparison in scanFullCorpus is removed or moved by a day
    func testAFileJustBeforeTheCutoffIsNotReadAndOneAtTheCutoffIs() throws {
        try writeSession("before", lines: [assistantLine(hoursAgo: 40 * 24)], modified: Self.fileCutoff.addingTimeInterval(-1))
        try writeSession("at", lines: [assistantLine(hoursAgo: 29 * 24)], modified: Self.fileCutoff)
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)

        let store = index.rebuild()

        XCTAssertEqual(counter.parsedPaths, ["at.jsonl"])
        XCTAssertEqual(store.events.count + store.historicalDailyCells.count, 1)
    }

    // breaks-if: the file cutoff comparison in the scoped scan is removed
    func testAScopedRebuildDoesNotReadAFileLastModifiedBeforeTheWindow() throws {
        let clock = Clock(Self.referenceNow)
        let counter = ParseCounter()
        let index = makeIndex(clock: clock, counter: counter)
        _ = index.rebuild()

        // Created after the first scan, but dated before the window.
        try writeSession("old", lines: [assistantLine(hoursAgo: 40 * 24)], modified: Self.fileCutoff.addingTimeInterval(-1))
        let store = index.rebuild(changed: change("old", .created))
        XCTAssertEqual(counter.parsedPaths, [])
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.historicalDailyCells.isEmpty)

        // Dated at the cutoff, it is read.
        try writeSession("edge", lines: [assistantLine(hoursAgo: 29 * 24)], modified: Self.fileCutoff)
        _ = index.rebuild(changed: change("edge", .created))
        XCTAssertEqual(counter.parsedPaths, ["edge.jsonl"])
    }

    /// An indexed file replaced by an older-dated copy (`cp -p`, `rsync -a`).
    /// Its cached date is still inside the window, so only the scoped scan's
    /// own cutoff check can drop it.
    // breaks-if: the scoped scan skips an out-of-window file without dropping its cached entry
    func testAScopedRebuildDropsAnIndexedFileRedatedBeforeTheWindow() throws {
        let url = try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let index = makeIndex(clock: Clock(Self.referenceNow))
        XCTAssertEqual(index.rebuild().events.count, 1)

        try FileManager.default.setAttributes(
            [.modificationDate: Self.fileCutoff.addingTimeInterval(-1)], ofItemAtPath: url.path
        )
        let store = index.rebuild(changed: change("a"))

        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.historicalDailyCells.isEmpty)
    }

    func testAnOldFileThatIsWrittenToLaterIsRead() throws {
        let url = try writeSession(
            "old", lines: [assistantLine(hoursAgo: 40 * 24)],
            modified: Self.fileCutoff.addingTimeInterval(-86_400)
        )
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)
        XCTAssertEqual(index.rebuild().events.count, 0)
        XCTAssertEqual(counter.parsedPaths, [])

        // A session resumed in the old file: new line, new modification date.
        try Data((assistantLine(hoursAgo: 1) + "\n").utf8).write(to: url, options: .atomic)
        let store = index.rebuild(changed: change("old"))

        XCTAssertEqual(counter.parsedPaths, ["old.jsonl"])
        XCTAssertEqual(store.events.count, 1)
    }

    /// The window result matches a parse of everything, so skipping old files
    /// changes only how long the launch takes.
    // breaks-if: the full scan reads files older than the window, or skips one whose events the chart draws
    func testDailyUsageMatchesAFullParseWhenOldFilesAreSkipped() throws {
        try writeSession(
            "ancient", lines: [assistantLine(hoursAgo: 90 * 24, inputTokens: 5_000)],
            modified: Self.referenceNow.addingTimeInterval(-90 * 86_400)
        )
        try writeSession(
            "edge", lines: [assistantLine(hoursAgo: 30 * 24, inputTokens: 7), assistantLine(hoursAgo: 28 * 24, inputTokens: 11)],
            modified: Self.referenceNow.addingTimeInterval(-28 * 86_400)
        )
        try writeSession("recent", lines: [assistantLine(hoursAgo: 2), assistantLine(hoursAgo: 12 * 24)])

        let counter = ParseCounter()
        let indexed = try makeIndex(clock: Clock(Self.referenceNow), counter: counter)
            .rebuild()
            .dailyUsage(days: 30)
        let full = try LocalLogUsageStore(
            configDirectory: configDirectory,
            calendar: Self.utc,
            now: { Self.referenceNow }
        ).dailyUsage(days: 30)

        XCTAssertEqual(indexed, full)
        XCTAssertEqual(counter.parsedPaths.sorted(), ["edge.jsonl", "recent.jsonl"], "the 90 day old file was read")
    }

    /// A file the window moves past while the app runs leaves the index, as
    /// the next launch's scan would leave it out.
    // breaks-if: the aged-file sweep in scan(changes:) is removed
    func testAScopedRebuildDropsAFileTheWindowMovedPast() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow.addingTimeInterval(-3600))
        try writeSession("b", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock)
        XCTAssertEqual(index.rebuild().events.count, 2)

        // 40 days on: `a` and `b` are both older than the window.
        clock.now = Self.referenceNow.addingTimeInterval(40 * 86_400)
        try writeSession("c", lines: [assistantLine(hoursAgo: -40 * 24)], modified: clock.now)
        let store = index.rebuild(changed: change("c", .created))

        XCTAssertEqual(store.events.count, 1, "only c is left")
        XCTAssertTrue(store.historicalDailyCells.isEmpty, "a and b must not linger as folded cells")
    }

    // breaks-if: the full scan keeps cached entries for files older than the window
    func testAFullScanDropsAFileTheWindowMovedPast() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock)
        XCTAssertEqual(index.rebuild().events.count, 1)

        clock.now = Self.referenceNow.addingTimeInterval(40 * 86_400)
        let store = index.rebuild()

        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.historicalDailyCells.isEmpty)
    }

    // MARK: - The cache between launches

    func testASecondLaunchReadsNoFileAndGivesTheSameStore() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1), assistantLine(hoursAgo: 20 * 24, inputTokens: 1000)])
        try writeSession("b", lines: [assistantLine(hoursAgo: 2), "{not json"])
        let clock = Clock(Self.referenceNow)
        let firstCounter = ParseCounter()
        let first = launch(clock: clock, counter: firstCounter)
        XCTAssertEqual(firstCounter.parsedPaths.sorted(), ["a.jsonl", "b.jsonl"])

        let secondCounter = ParseCounter()
        let second = launch(clock: clock, counter: secondCounter)

        XCTAssertEqual(secondCounter.parsedPaths, [], "a file with an unchanged path, size and date was read again")
        XCTAssertEqual(second.events, first.events)
        XCTAssertEqual(second.historicalDailyCells, first.historicalDailyCells)
        XCTAssertEqual(second.skippedLines, first.skippedLines)
        XCTAssertEqual(try second.dailyUsage(days: 30), try first.dailyUsage(days: 30))
        XCTAssertFalse(first.historicalDailyCells.isEmpty, "the fixture must exercise folded cells")
        XCTAssertFalse(first.skippedLines.isEmpty, "the fixture must exercise skipped lines")
    }

    // breaks-if: the cache derives skippedCount from the capped samples
    func testTheSkippedLineCountAboveTheSampleCapSurvivesTheCache() throws {
        try writeSession("a", lines: Array(repeating: "{not json", count: 20))
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)

        let counter = ParseCounter()
        let index = makeIndex(clock: clock, counter: counter, cache: makeCache())
        _ = index.rebuild()

        XCTAssertEqual(counter.parsedPaths, [], "the count must come from the cache, not a new parse")
        XCTAssertGreaterThan(20, SessionCorpusIndex.skippedSampleLimit)
        XCTAssertEqual(index.skippedLineCount, 20)
    }

    // breaks-if: a launch that found every file unchanged writes the cache anyway
    func testALaunchOverAnUpToDateCacheWritesNothing() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)
        let firstBytes = try Data(contentsOf: cacheURL)
        // Dated long ago, so a rewrite shows as a newer modification date.
        let longAgo = Date(timeIntervalSince1970: 946_684_800)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: cacheURL.path)

        let counter = ParseCounter()
        _ = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, [])
        let attributes = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, longAgo, "the cache was written again")
        XCTAssertEqual(try Data(contentsOf: cacheURL), firstBytes)
    }

    // breaks-if: a changed file is trusted from the cache instead of reparsed
    func testAFileThatChangedSinceTheCacheWasWrittenIsReadAgainAndTheRestAreNot() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let b = try writeSession("b", lines: [assistantLine(hoursAgo: 2)])
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)

        try Data((assistantLine(hoursAgo: 2) + "\n" + assistantLine(hoursAgo: 1) + "\n").utf8).write(to: b)
        try writeSession("c", lines: [assistantLine(hoursAgo: 3)])
        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths.sorted(), ["b.jsonl", "c.jsonl"])
        XCTAssertEqual(store.events.count, 4)
    }

    // breaks-if: the cache match ignores the modification date
    func testAFileWithTheSameSizeButAnotherDateIsReadAgain() throws {
        let url = try writeSession("a", lines: [assistantLine(hoursAgo: 1, inputTokens: 100)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)

        try Data((assistantLine(hoursAgo: 1, inputTokens: 200) + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Self.referenceNow.addingTimeInterval(60)], ofItemAtPath: url.path
        )
        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"])
        XCTAssertEqual(store.events.first?.usage.inputTokens, 200)
    }

    // breaks-if: the cache match in scanFullCorpus ignores the file size
    func testAFileWithTheSameDateButAnotherSizeIsReadAgain() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 2)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)

        try writeSession("a", lines: [assistantLine(hoursAgo: 2), assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"])
        XCTAssertEqual(store.events.count, 2)
    }

    // breaks-if: the cache match in scan(changes:) ignores the file size
    func testAScopedRebuildReadsAFileWithTheSameDateButAnotherSizeAgain() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 2)], modified: Self.referenceNow)
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)
        XCTAssertEqual(index.rebuild().events.count, 1)

        try writeSession("a", lines: [assistantLine(hoursAgo: 2), assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let store = index.rebuild(changed: change("a"))

        XCTAssertEqual(counter.parsedPaths, ["a.jsonl", "a.jsonl"])
        XCTAssertEqual(store.events.count, 2)
    }

    // breaks-if: reparse caches a file it could not read under its real size
    func testAFileThatCouldNotBeReadIsReadAgainOnTheNextLaunch() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let failing = ParseCounter()
        failing.unreadable = ["a.jsonl"]
        XCTAssertTrue(launch(clock: clock, counter: failing).events.isEmpty)

        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"], "the empty entry from the failed read was trusted")
        XCTAssertEqual(store.events.count, 1)
    }

    // breaks-if: parse(fileAt:) stops flagging a failed read, or flags an empty file as one
    func testTheParserFlagsAFileItCannotReadButNotAnEmptyOne() throws {
        let missing = SessionLogParser().parse(fileAt: projectDirectory.appendingPathComponent("missing.jsonl"))
        XCTAssertTrue(missing.readFailed)
        XCTAssertTrue(missing.events.isEmpty)

        let empty = projectDirectory.appendingPathComponent("empty.jsonl")
        try Data().write(to: empty)
        XCTAssertFalse(SessionLogParser().parse(fileAt: empty).readFailed)
    }

    // breaks-if: cached entries for files that no longer exist are kept
    func testAFileDeletedBetweenLaunchesLeavesTheCacheAndTheStore() throws {
        let a = try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        try writeSession("b", lines: [assistantLine(hoursAgo: 2)])
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)
        try FileManager.default.removeItem(at: a)

        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, [])
        XCTAssertEqual(store.events.count, 1)
        let kept = try XCTUnwrap(makeCache().load()).keys.map { URL(fileURLWithPath: $0).lastPathComponent }
        XCTAssertEqual(kept, ["b.jsonl"], "the rewritten cache still lists the deleted file")
    }

    // breaks-if: cached entries for files older than the window are kept
    func testAFileThatLeftTheWindowBetweenLaunchesLeavesTheCache() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        try writeSession("b", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow.addingTimeInterval(35 * 86_400))
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)
        XCTAssertEqual(try XCTUnwrap(makeCache().load()).count, 2)

        // 40 days later `a` is older than the window and `b` is not.
        clock.now = Self.referenceNow.addingTimeInterval(40 * 86_400)
        let counter = ParseCounter()
        let store = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, [])
        XCTAssertEqual(try XCTUnwrap(makeCache().load()).keys.map { URL(fileURLWithPath: $0).lastPathComponent }, ["b.jsonl"])
        XCTAssertEqual(store.events.count + store.historicalDailyCells.count, 1)
    }

    /// Dedup state is rebuilt from the cached reply keys, so removing the file
    /// that counted a reply promotes the other copy exactly as in one process.
    func testRepliesSharedBetweenFilesStillCountOnceAfterALaunchFromTheCache() throws {
        let shared = [assistantLine(hoursAgo: 5, messageID: "m1"), assistantLine(hoursAgo: 4, messageID: "m2")]
        let a = try writeSession("a", lines: shared)
        try writeSession("b", lines: shared + [assistantLine(hoursAgo: 1, messageID: "m3")])
        let clock = Clock(Self.referenceNow)
        let first = launch(clock: clock)
        XCTAssertEqual(first.events.count, 3, "three replies, not five lines")

        let counter = ParseCounter()
        let index = makeIndex(clock: clock, counter: counter, cache: makeCache())
        XCTAssertEqual(index.rebuild().events.count, 3)
        XCTAssertEqual(counter.parsedPaths, [])

        // `a` counted m1 and m2. Without it `b`'s copies must be counted.
        try FileManager.default.removeItem(at: a)
        let store = index.rebuild(changed: change("a", .removed))
        index.waitForCacheWrites()
        XCTAssertEqual(counter.parsedPaths, [])
        XCTAssertEqual(store.events.count, 3)
        XCTAssertEqual(Set(store.events), Set(makeIndex(clock: clock).rebuild().events))
    }

    // MARK: - A cache that cannot be used

    private func expectEveryFileIsReadAgain(
        _ spoil: () throws -> Void,
        cache: SessionCorpusCache? = nil,
        calendar: Calendar = SessionCorpusCacheTests.utc,
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1), assistantLine(hoursAgo: 20 * 24)], modified: Self.referenceNow)
        try writeSession("b", lines: [assistantLine(hoursAgo: 2)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        let reference = launch(clock: clock)
        try spoil()

        let counter = ParseCounter()
        let index = makeIndex(clock: clock, counter: counter, cache: cache ?? makeCache(), calendar: calendar)
        let store = index.rebuild()
        index.waitForCacheWrites()

        XCTAssertEqual(
            counter.parsedPaths.sorted(), ["a.jsonl", "b.jsonl"],
            "\(description): the cache was trusted", file: file, line: line
        )
        if calendar.timeZone == Self.utc.timeZone {
            XCTAssertEqual(store.events, reference.events, description, file: file, line: line)
            XCTAssertEqual(store.historicalDailyCells, reference.historicalDailyCells, description, file: file, line: line)
        }
        // The next launch can use what this one wrote.
        let again = ParseCounter()
        _ = makeIndex(clock: clock, counter: again, cache: cache ?? makeCache(), calendar: calendar).rebuild()
        XCTAssertEqual(again.parsedPaths, [], "\(description): the cache was not rewritten", file: file, line: line)
    }

    // breaks-if: load() force-tries the decode instead of treating a failure as no cache
    func testACorruptCacheIsDiscardedAndEveryFileIsParsedAgain() throws {
        try expectEveryFileIsReadAgain({
            try Data("not a property list at all".utf8).write(to: cacheURL)
        }, "corrupt")
    }

    // breaks-if: load() force-tries the decode instead of treating a cut-short file as no cache
    func testATruncatedCacheIsDiscardedAndEveryFileIsParsedAgain() throws {
        try expectEveryFileIsReadAgain({
            let data = try Data(contentsOf: cacheURL)
            try data.prefix(data.count / 2).write(to: cacheURL)
        }, "truncated")
    }

    // breaks-if: load() force-tries the decode instead of treating an empty file as no cache
    func testAnEmptyCacheFileIsDiscarded() throws {
        try expectEveryFileIsReadAgain({ try Data().write(to: cacheURL) }, "empty")
    }

    // breaks-if: load() force-tries the decode instead of treating a type mismatch as no cache
    func testAValidPropertyListOfTheWrongShapeIsDiscarded() throws {
        try expectEveryFileIsReadAgain({
            try PropertyListEncoder().encode(["formatVersion": "x"]).write(to: cacheURL)
        }, "wrong shape")
    }

    // breaks-if: the format version check in load() is removed
    func testACacheOfAnUnknownFormatVersionIsDiscardedEvenWhenItsFilesAreCurrent() throws {
        // The format check has to reject a cache that would otherwise decode
        // and match every file.
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)
        var contents = try PropertyListDecoder().decode(SessionCorpusCache.Contents.self, from: Data(contentsOf: cacheURL))
        contents.formatVersion += 1
        try PropertyListEncoder().encode(contents).write(to: cacheURL)

        let counter = ParseCounter()
        _ = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"])
    }

    // breaks-if: the app version check in load() is removed
    func testACacheWrittenByAnotherAppVersionIsDiscarded() throws {
        try expectEveryFileIsReadAgain(
            {},
            cache: makeCache(appVersion: "2.0 (9)"),
            "other app version"
        )
    }

    // breaks-if: the time zone check in load() is removed
    func testACacheWrittenInAnotherTimeZoneIsDiscarded() throws {
        var berlin = Calendar(identifier: .gregorian)
        berlin.timeZone = TimeZone(identifier: "Europe/Berlin")!
        try expectEveryFileIsReadAgain(
            {},
            cache: makeCache(timeZone: berlin.timeZone),
            calendar: berlin,
            "other time zone"
        )
    }

    // breaks-if: load() builds its dictionary with uniqueKeysWithValues and traps on a repeated path
    func testACacheListingAPathTwiceLoadsOneEntry() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)], modified: Self.referenceNow)
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)
        var contents = try PropertyListDecoder().decode(SessionCorpusCache.Contents.self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(contents.files.count, 1, "the fixture must cache exactly one file")
        contents.files.append(try XCTUnwrap(contents.files.first))
        try PropertyListEncoder().encode(contents).write(to: cacheURL)

        XCTAssertEqual(try XCTUnwrap(makeCache().load()).count, 1)
        let counter = ParseCounter()
        _ = launch(clock: clock, counter: counter)
        XCTAssertEqual(counter.parsedPaths, [], "the cache with a repeated path was not used")
    }

    // breaks-if: load() treats a missing cache file as an error instead of no cache
    func testAMissingCacheIsNotAnError() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        XCTAssertNil(makeCache().load())
        let counter = ParseCounter()
        XCTAssertEqual(launch(clock: Clock(Self.referenceNow), counter: counter).events.count, 1)
        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"])
    }

    // MARK: - Writing the cache

    // breaks-if: a failed cache write is allowed to throw out of rebuild or to lose the store
    func testAnUnwritableCacheFolderLeavesTheIndexWorking() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        // The folder's parent is a regular file, so it can never be created.
        let blocker = root.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let cache = makeCache(url: blocker.appendingPathComponent("caches/session-index.plist"))
        let failures = WriteFailures()
        let index = makeIndex(clock: Clock(Self.referenceNow), cache: cache, failures: failures)

        let store = index.rebuild()
        index.waitForCacheWrites()

        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(failures.count, 1, "the failed write was not reported")
        XCTAssertThrowsError(try cache.write([:]))
    }

    // breaks-if: a failed write is retried on every rebuild instead of once per interval
    func testAFailedWriteIsNotRetriedBeforeTheNextInterval() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let blocker = root.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let cache = makeCache(url: blocker.appendingPathComponent("session-index.plist"))
        let failures = WriteFailures()
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, cache: cache, cacheWriteInterval: 300, failures: failures)
        _ = index.rebuild()
        index.waitForCacheWrites()
        XCTAssertEqual(failures.count, 1)

        try writeSession("b", lines: [assistantLine(hoursAgo: 1)])
        clock.now = Self.referenceNow.addingTimeInterval(60)
        _ = index.rebuild(changed: change("b", .created))
        index.waitForCacheWrites()
        XCTAssertEqual(failures.count, 1, "retried inside the interval")

        try writeSession("c", lines: [assistantLine(hoursAgo: 1)])
        clock.now = Self.referenceNow.addingTimeInterval(301)
        _ = index.rebuild(changed: change("c", .created))
        index.waitForCacheWrites()
        XCTAssertEqual(failures.count, 2, "never tried again after the interval")
    }

    // breaks-if: the cache is written on every rebuild instead of once per interval
    func testTheCacheIsNotWrittenOnEveryWatcherBatch() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, cache: makeCache(), cacheWriteInterval: 300)
        _ = index.rebuild()
        index.waitForCacheWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "the first scan must write")
        try FileManager.default.removeItem(at: cacheURL)

        // A batch that changed a file, inside the interval: no write.
        try writeSession("b", lines: [assistantLine(hoursAgo: 1)])
        clock.now = Self.referenceNow.addingTimeInterval(60)
        _ = index.rebuild(changed: change("b", .created))
        index.waitForCacheWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path), "written inside the interval")

        // Past the interval, the change is written.
        clock.now = Self.referenceNow.addingTimeInterval(301)
        _ = index.rebuild(changed: change("b"))
        index.waitForCacheWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "never written after the interval")
        XCTAssertEqual(try XCTUnwrap(makeCache().load()).count, 2)
    }

    // breaks-if: an unchanged index is written again once the interval is over
    func testNothingIsWrittenWhenNothingChanged() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, cache: makeCache(), cacheWriteInterval: 300)
        _ = index.rebuild()
        index.waitForCacheWrites()
        try FileManager.default.removeItem(at: cacheURL)

        clock.now = Self.referenceNow.addingTimeInterval(1_000)
        _ = index.rebuild(changed: change("a"))
        index.waitForCacheWrites()

        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    // breaks-if: the `elapsed >= 0` condition in writeCacheIfDue is removed
    func testAClockThatMovedBackwardsDoesNotBlockTheCacheWrite() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, cache: makeCache(), cacheWriteInterval: 300)
        _ = index.rebuild()
        index.waitForCacheWrites()
        try FileManager.default.removeItem(at: cacheURL)

        try writeSession("b", lines: [assistantLine(hoursAgo: 1)])
        clock.now = Self.referenceNow.addingTimeInterval(-3600)
        _ = index.rebuild(changed: change("b", .created))
        index.waitForCacheWrites()

        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "the write waited for the clock to catch up")
    }

    // breaks-if: the interval check in writeCacheIfDue uses `<=` instead of `<`
    func testTheCacheIsWrittenWhenExactlyOneIntervalHasPassed() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, cache: makeCache(), cacheWriteInterval: 300)
        _ = index.rebuild()
        index.waitForCacheWrites()
        try FileManager.default.removeItem(at: cacheURL)

        try writeSession("b", lines: [assistantLine(hoursAgo: 1)])
        clock.now = Self.referenceNow.addingTimeInterval(300)
        _ = index.rebuild(changed: change("b", .created))
        index.waitForCacheWrites()

        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "not written at exactly the interval")
    }

    /// The app builds its index through the `environment:` initialiser, which
    /// has to hand the cache on: `cache` defaults to `nil`, so dropping it
    /// still compiles.
    // breaks-if: SessionCorpusIndex.init(environment:) stops forwarding `cache`
    func testTheEnvironmentInitialiserWritesTheCacheItIsGiven() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let index = try SessionCorpusIndex(
            environment: [ClaudeConfigDirectory.environmentVariable: configDirectory.path],
            calendar: Self.utc,
            cache: makeCache(),
            now: { Self.referenceNow }
        )

        XCTAssertEqual(index.rebuild().events.count, 1)
        index.waitForCacheWrites()

        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "the cache was not handed to the index")
    }

    // breaks-if: write() leaves its temporary file or an earlier copy next to the cache
    func testTheWriteLeavesOnlyTheCacheFileInItsFolder() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        _ = launch(clock: Clock(Self.referenceNow))
        try writeSession("b", lines: [assistantLine(hoursAgo: 2)])
        _ = launch(clock: Clock(Self.referenceNow))

        let names = try FileManager.default.contentsOfDirectory(atPath: cacheURL.deletingLastPathComponent().path)
        XCTAssertEqual(names, ["session-index.plist"])
    }

    /// A hard link keeps pointing at the old file when the write moves a new
    /// one into place, and sees the new bytes when the write overwrites it.
    // breaks-if: write() stops using .atomic and overwrites the cache in place
    func testAWriteReplacesTheCacheFileInsteadOfOverwritingIt() throws {
        try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        _ = launch(clock: Clock(Self.referenceNow))
        let old = try Data(contentsOf: cacheURL)
        let link = root.appendingPathComponent("old.plist")
        try FileManager.default.linkItem(at: cacheURL, to: link)

        try makeCache().write([:])

        XCTAssertEqual(try Data(contentsOf: link), old)
        XCTAssertNotEqual(try Data(contentsOf: cacheURL), old)
    }

    // breaks-if: the cache stores more of a log line than usage fields
    func testTheCacheHoldsNoMessageText() throws {
        try writeSession("a", lines: [
            assistantLine(hoursAgo: 1, text: "PRIVATE-PROMPT-TEXT"),
            assistantLine(hoursAgo: 2, messageID: "m1", text: "PRIVATE-PROMPT-TEXT"),
        ])
        _ = launch(clock: Clock(Self.referenceNow))

        let bytes = try Data(contentsOf: cacheURL)
        XCTAssertNil(bytes.range(of: Data("PRIVATE-PROMPT-TEXT".utf8)))
        let cached = try XCTUnwrap(makeCache().load())
        XCTAssertEqual(cached.values.reduce(0) { $0 + $1.recentEvents.count }, 2, "the fixture's replies must be in the cache")
    }

    func testTheDefaultCacheLivesUnderTheUserCachesFolder() throws {
        let url = try XCTUnwrap(SessionCorpusCache.defaultURL(bundleIdentifier: "de.example.app"))
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        XCTAssertEqual(url, caches.appendingPathComponent("de.example.app/session-index.plist"))
    }

    /// A file manager that knows no user caches directory.
    private final class NoCachesFileManager: FileManager, @unchecked Sendable {
        override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
            []
        }
    }

    // breaks-if: defaultURL force-unwraps the caches directory instead of returning nil
    func testThereIsNoDefaultCacheWithoutAUserCachesFolder() {
        XCTAssertNil(SessionCorpusCache.defaultURL(bundleIdentifier: "de.example.app", fileManager: NoCachesFileManager()))
    }

    // MARK: - Stored shapes

    /// Reply keys are stored as the signed integer with the same bits, and half
    /// of all reply hashes do not fit a signed one, so the bit cast must
    /// round-trip at both ends of either range.
    func testReplyKeysSurviveAPropertyListAtEveryEdgeOfTheirRange() throws {
        struct Wrapper: Codable, Equatable { var keys: [ReplyKey] }
        let keys = [0, 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max].map(ReplyKey.init(hash:))

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Wrapper(keys: keys))

        XCTAssertEqual(try PropertyListDecoder().decode(Wrapper.self, from: data).keys, keys)
    }

    // breaks-if: the cache stores modification dates rounded to whole seconds
    func testAModificationDateWithFractionalSecondsSurvivesTheCache() throws {
        let url = try writeSession("a", lines: [assistantLine(hoursAgo: 1)])
        let odd = Self.referenceNow.addingTimeInterval(0.123_456_789)
        try FileManager.default.setAttributes([.modificationDate: odd], ofItemAtPath: url.path)
        let clock = Clock(Self.referenceNow)
        _ = launch(clock: clock)

        let counter = ParseCounter()
        _ = launch(clock: clock, counter: counter)

        XCTAssertEqual(counter.parsedPaths, [], "a sub-second modification date did not round-trip")
    }
}
