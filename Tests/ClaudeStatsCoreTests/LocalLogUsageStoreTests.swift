import XCTest
@testable import ClaudeStatsCore

/// Coverage for the real log-parsing ``UsageStoring``.
///
/// Everything is hermetic: the JSONL comes from `Fixtures/`, "now" is a fixed
/// reference date injected into the store, and the calendar is pinned to UTC so
/// `estimatedCostToday()` doesn't depend on the machine's time zone.
final class LocalLogUsageStoreTests: XCTestCase {

    // MARK: - Fixture setup

    /// Every fixture timestamp is relative to this instant.
    static let referenceNow = SessionLogParser.parseTimestamp("2026-07-15T12:00:00.000Z")!

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func fixtureURL(_ name: String) throws -> URL {
        let url = Bundle.module.url(
            forResource: name,
            withExtension: "jsonl",
            subdirectory: "Fixtures"
        )
        return try XCTUnwrap(url, "missing fixture \(name).jsonl")
    }

    /// Parse all three fixtures into one store, with a frozen clock.
    private func makeStore(
        fixtures: [String] = ["cli", "vscode", "sdk"]
    ) throws -> LocalLogUsageStore {
        let parser = SessionLogParser()
        var result = SessionLogParser.ParseResult()
        for name in fixtures {
            result.merge(parser.parse(fileAt: try Self.fixtureURL(name)))
        }
        result.collapseRepeatedReplies()
        let now = Self.referenceNow
        return LocalLogUsageStore(
            events: result.events,
            skippedLines: result.skippedLines,
            calendar: Self.utcCalendar,
            now: { now }
        )
    }

    /// A config-directory tree (`projects/<escaped-cwd>/<uuid>.jsonl`) built from
    /// the fixtures inside a temp directory, so directory scanning and
    /// `$CLAUDE_CONFIG_DIR` resolution can be exercised without `~/.claude`.
    private func makeFakeConfigDirectory() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("claude-stats-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectA = root.appendingPathComponent("projects/-tmp-proj-a", isDirectory: true)
        let projectB = root.appendingPathComponent("projects/-tmp-proj-b", isDirectory: true)
        for dir in [projectA, projectB] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try FileManager.default.copyItem(
            at: try Self.fixtureURL("cli"),
            to: projectA.appendingPathComponent("11111111-1111-1111-1111-111111111111.jsonl")
        )
        try FileManager.default.copyItem(
            at: try Self.fixtureURL("vscode"),
            to: projectA.appendingPathComponent("22222222-2222-2222-2222-222222222222.jsonl")
        )
        try FileManager.default.copyItem(
            at: try Self.fixtureURL("sdk"),
            to: projectB.appendingPathComponent("44444444-4444-4444-4444-444444444444.jsonl")
        )
        // A non-JSONL sibling must be ignored by the scan.
        try Data("not a session log".utf8)
            .write(to: projectB.appendingPathComponent("notes.txt"))
        return root
    }

    // MARK: - Line parsing

    func testParsesAssistantLineWithFullUsage() throws {
        let parser = SessionLogParser()
        let line = """
        {"type":"assistant","entrypoint":"cli","timestamp":"2026-07-15T11:30:00.000Z",\
        "isSidechain":false,"sessionId":"abc","message":{"role":"assistant",\
        "model":"claude-sonnet-5","usage":{"input_tokens":1000,"output_tokens":500,\
        "cache_creation_input_tokens":2000,"cache_read_input_tokens":10000,\
        "cache_creation":{"ephemeral_5m_input_tokens":1200,"ephemeral_1h_input_tokens":800}}}}
        """
        let event = try XCTUnwrap(parser.usageEvent(fromJSONLLine: line, path: "p", lineNumber: 1))

        XCTAssertEqual(event.entrypoint, .cli)
        XCTAssertEqual(event.modelID, "claude-sonnet-5")
        XCTAssertEqual(event.modelFamily, .sonnet)
        XCTAssertEqual(event.sessionID, "abc")
        XCTAssertFalse(event.isSidechain)
        XCTAssertEqual(event.usage.inputTokens, 1000)
        XCTAssertEqual(event.usage.outputTokens, 500)
        XCTAssertEqual(event.usage.cacheCreationInputTokens, 2000)
        XCTAssertEqual(event.usage.cacheReadInputTokens, 10000)
        XCTAssertEqual(event.usage.ephemeral5mInputTokens, 1200)
        XCTAssertEqual(event.usage.ephemeral1hInputTokens, 800)
        XCTAssertEqual(event.usage.totalTokens, 13500)
        XCTAssertEqual(
            event.timestamp,
            SessionLogParser.parseTimestamp("2026-07-15T11:30:00.000Z")
        )
    }

    func testSkipsNonUsageLinesWithoutError() throws {
        let parser = SessionLogParser()
        let lines = [
            #"{"type":"user","entrypoint":"cli","timestamp":"2026-07-15T11:00:00.000Z","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"summary","summary":"x","leafUuid":"y"}"#,
            #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-07-15T11:00:00.000Z"}"#,
            #"{"type":"attachment","entrypoint":"cli","timestamp":"2026-07-15T11:00:00.000Z"}"#,
            "",
            "   ",
        ]
        for line in lines {
            XCTAssertNil(
                try parser.usageEvent(fromJSONLLine: line, path: "p", lineNumber: 1),
                "expected no event for: \(line)"
            )
        }
    }

    func testMalformedAndTruncatedLinesThrowMalformedLogLine() throws {
        let parser = SessionLogParser()
        let truncated = #"{"type":"assistant","entrypoint":"cli","timestamp":"2026-07-15T11:5"#

        XCTAssertThrowsError(
            try parser.usageEvent(fromJSONLLine: truncated, path: "/x.jsonl", lineNumber: 7)
        ) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .malformedLogLine(path: "/x.jsonl", line: 7))
        }

        // Valid JSON, assistant usage, but no timestamp to place it in a window.
        let noTimestamp = #"{"type":"assistant","entrypoint":"cli","message":{"role":"assistant","model":"claude-sonnet-5","usage":{"input_tokens":5}}}"#
        XCTAssertThrowsError(
            try parser.usageEvent(fromJSONLLine: noTimestamp, path: "/x.jsonl", lineNumber: 9)
        ) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .malformedLogLine(path: "/x.jsonl", line: 9))
        }
    }

    func testCorruptNonAssistantLineIsSkippedSilently() throws {
        let parser = SessionLogParser()
        // Documented trade-off of the pre-parse gate: a corrupt line that the
        // leading `type` already rules out carries no token counts, so it's
        // skipped rather than reported.
        let corrupt = #"{"type":"user","content": <<not json>>}"#
        XCTAssertNil(try parser.usageEvent(fromJSONLLine: corrupt, path: "p", lineNumber: 1))

        // A corrupt line that *does* claim usage is still reported, because a
        // token count may have been lost.
        let corruptWithUsage = #"{"type":"assistant","usage": <<not json>>}"#
        XCTAssertThrowsError(
            try parser.usageEvent(fromJSONLLine: corruptWithUsage, path: "p", lineNumber: 2)
        ) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .malformedLogLine(path: "p", line: 2))
        }
    }

    func testLeadingTypeGateRejectsOnlyWhatItIsSureAbout() {
        // Rejectable without parsing.
        for line in [#"{"type":"user","x":1}"#, #"{"type":"attachment"}"#, #"{"type":"summary"}"#] {
            XCTAssertTrue(SessionLogParser.beginsWithNonAssistantType(Data(line.utf8)), line)
        }
        // Must be parsed: assistant, unknown key order, prefix mismatch, truncation.
        for line in [
            #"{"type":"assistant","message":{}}"#,
            #"{"sessionId":"a","type":"user"}"#,   // `type` not first → parse it
            #"{"type":"assistan"#,                  // unterminated value
            "{}",
            "",
        ] {
            XCTAssertFalse(SessionLogParser.beginsWithNonAssistantType(Data(line.utf8)), line)
        }
        // A value that merely starts like "assistant" is still rejected.
        XCTAssertTrue(SessionLogParser.beginsWithNonAssistantType(Data(#"{"type":"assistant-x"}"#.utf8)))
    }

    func testUnknownEntrypointDecodesToNilRatherThanFailing() throws {
        let parser = SessionLogParser()
        let line = #"{"type":"assistant","entrypoint":"future-ide","timestamp":"2026-07-15T10:30:00.000Z","message":{"role":"assistant","model":"claude-sonnet-5","usage":{"input_tokens":700,"output_tokens":300}}}"#
        let event = try XCTUnwrap(parser.usageEvent(fromJSONLLine: line))

        XCTAssertNil(event.entrypoint)
        XCTAssertEqual(event.usage.totalTokens, 1000)
    }

    func testFileParseCollectsTruncatedLineInsteadOfFailing() throws {
        let result = SessionLogParser().parse(fileAt: try Self.fixtureURL("sdk"))

        // haiku + unknown-entrypoint + mystery model + synthetic = 4 usable events.
        XCTAssertEqual(result.events.count, 4)
        XCTAssertEqual(result.skippedLines.count, 1)
        if case .malformedLogLine(_, let line)? = result.skippedLines.first {
            XCTAssertEqual(line, 5, "the truncated final line should be the one reported")
        } else {
            XCTFail("expected a malformedLogLine, got \(String(describing: result.skippedLines.first))")
        }
    }

    func testTimestampParsingAcceptsBothISO8601Shapes() {
        XCTAssertNotNil(SessionLogParser.parseTimestamp("2026-07-15T11:30:00.939Z"))
        XCTAssertNotNil(SessionLogParser.parseTimestamp("2026-07-15T11:30:00Z"))
        XCTAssertNil(SessionLogParser.parseTimestamp("15 July 2026"))
    }

    // MARK: - Entrypoint breakdown

    func testEntrypointBreakdownPerWindow() throws {
        let store = try makeStore()

        let fiveHour = try store.entrypointBreakdown(for: .fiveHour)
        XCTAssertEqual(fiveHour.window, .fiveHour)
        XCTAssertEqual(fiveHour.tokens(for: .cli), 13_800)      // 13500 + 300
        XCTAssertEqual(fiveHour.tokens(for: .vscode), 150)
        XCTAssertEqual(fiveHour.tokens(for: .sdkAgent), 2_600)  // 600 + 2000
        XCTAssertEqual(fiveHour.totalTokens, 16_550)

        let day = try store.entrypointBreakdown(for: .twentyFourHour)
        XCTAssertEqual(day.tokens(for: .cli), 19_800)           // + the 18h-old 6000
        XCTAssertEqual(day.tokens(for: .vscode), 150)
        XCTAssertEqual(day.tokens(for: .sdkAgent), 2_600)

        let week = try store.entrypointBreakdown(for: .sevenDay)
        XCTAssertEqual(week.tokens(for: .cli), 22_300)          // + the 4d-old 2500
        XCTAssertEqual(week.totalTokens, 25_050)
    }

    /// `entrypointBreakdowns(for:)` sums all three windows in one walk of the
    /// widest one — the regression test for that single-pass path matching
    /// what three separate `entrypointBreakdown(for:)` calls produce.
    func testEntrypointBreakdownsMatchesPerWindowCallsForEveryWindow() throws {
        let store = try makeStore()

        let batch = try store.entrypointBreakdowns(for: TimeWindow.allCases)

        for window in TimeWindow.allCases {
            XCTAssertEqual(batch[window], try store.entrypointBreakdown(for: window))
        }
    }

    /// `entrypointBreakdown` sums the full ``TokenUsage`` per entrypoint, not
    /// just the collapsed `Int` — a field mix-up (e.g. cache reads folded into
    /// cache writes) would still pass a totals-only check.
    func testEntrypointBreakdownPreservesTheTokenUsageSplit() throws {
        let now = Self.referenceNow
        let store = LocalLogUsageStore(
            events: [
                UsageEvent(
                    timestamp: now,
                    entrypoint: .cli,
                    modelID: "claude-sonnet-5",
                    usage: TokenUsage(inputTokens: 100, outputTokens: 10, cacheReadInputTokens: 5)
                ),
                UsageEvent(
                    timestamp: now,
                    entrypoint: .cli,
                    modelID: "claude-sonnet-5",
                    usage: TokenUsage(inputTokens: 1, cacheCreationInputTokens: 20, cacheReadInputTokens: 200)
                ),
                UsageEvent(
                    timestamp: now,
                    entrypoint: .sdkAgent,
                    modelID: "claude-sonnet-5",
                    usage: TokenUsage(inputTokens: 7, outputTokens: 3)
                ),
            ],
            calendar: Self.utcCalendar,
            now: { now }
        )

        let breakdown = try store.entrypointBreakdown(for: .fiveHour)

        XCTAssertEqual(
            breakdown.usage(for: .cli),
            TokenUsage(inputTokens: 101, outputTokens: 10, cacheCreationInputTokens: 20, cacheReadInputTokens: 205)
        )
        XCTAssertEqual(breakdown.usage(for: .sdkAgent), TokenUsage(inputTokens: 7, outputTokens: 3))
        XCTAssertEqual(breakdown.usage(for: .vscode), .zero)
        XCTAssertEqual(breakdown.totalUsage, breakdown.usage(for: .cli) + breakdown.usage(for: .sdkAgent))
    }

    func testUnknownEntrypointExcludedFromBreakdownButCountedInTotals() throws {
        let store = try makeStore()
        let fiveHour = try store.entrypointBreakdown(for: .fiveHour)

        // The `future-ide` event's 1000 tokens are in no breakdown row…
        XCTAssertEqual(
            fiveHour.totalTokens,
            Entrypoint.displayOrder.reduce(0) { $0 + fiveHour.tokens(for: $1) }
        )
        XCTAssertEqual(fiveHour.totalTokens, 16_550)

        // …but they are in the daily history's own `nil` source, so spend isn't lost.
        let history = try store.dailyUsage(days: 30)
        let unrecognised = try XCTUnwrap(history.bySource[Entrypoint?.none])
        XCTAssertEqual(unrecognised.reduce(0) { $0 + $1.totalTokens }, 1_000)
    }

    func testEmptyStoreYieldsZeroedBreakdown() throws {
        let now = Self.referenceNow
        let store = LocalLogUsageStore(events: [], calendar: Self.utcCalendar, now: { now })

        for window in TimeWindow.allCases {
            let breakdown = try store.entrypointBreakdown(for: window)
            XCTAssertEqual(breakdown.totalTokens, 0)
            XCTAssertEqual(breakdown.orderedRows.count, Entrypoint.displayOrder.count)
        }
        XCTAssertEqual(try store.estimatedCostToday(), 0)
        XCTAssertTrue(try store.dailyUsage(days: 30).isEmpty)
    }

    // MARK: - Pricing

    func testPricingTableCoversEveryModelFamily() {
        for family in ModelFamily.allCases {
            XCTAssertNotNil(ModelPricing.forFamily(family), "no price for \(family.rawValue)")
        }
        XCTAssertNil(ModelPricing.forModelID("claude-mystery-9"))
        XCTAssertNil(ModelPricing.forModelID("<synthetic>"))
    }

    func testCacheWriteTTLChangesCost() throws {
        let pricing = try XCTUnwrap(ModelPricing.forFamily(.sonnet))
        let write5m = TokenUsage(cacheCreationInputTokens: 1_000_000, ephemeral5mInputTokens: 1_000_000)
        let write1h = TokenUsage(cacheCreationInputTokens: 1_000_000, ephemeral1hInputTokens: 1_000_000)
        let unattributed = TokenUsage(cacheCreationInputTokens: 1_000_000)

        XCTAssertEqual(pricing.costUSD(for: write5m), 3.75, accuracy: 1e-9)
        XCTAssertEqual(pricing.costUSD(for: write1h), 6.0, accuracy: 1e-9)
        // No `cache_creation` breakdown on the line → charged at the 5m default.
        XCTAssertEqual(pricing.costUSD(for: unattributed), 3.75, accuracy: 1e-9)
    }

    // MARK: - Cost today

    func testEstimatedCostTodayUsesLocalMidnight() throws {
        // UTC calendar → midnight is 2026-07-15T00:00Z, so the 07-14 and older
        // events are excluded while every 07-15 event counts.
        XCTAssertEqual(try makeStore().estimatedCostToday(), 0.03285, accuracy: 1e-9)
    }

    func testEstimatedCostTodayHonoursTheInjectedCalendar() throws {
        let parsed = SessionLogParser().parse(fileAt: try Self.fixtureURL("cli"))
        let now = Self.referenceNow

        func costToday(secondsFromGMT: Int) throws -> Double {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: secondsFromGMT)!
            return try LocalLogUsageStore(
                events: parsed.events,
                calendar: calendar,
                now: { now }
            ).estimatedCostToday()
        }

        // UTC: midnight is 07-15T00:00Z, so both of today's cli events count
        // (09:00 → $0.0021 and 11:30 → $0.0210).
        XCTAssertEqual(try costToday(secondsFromGMT: 0), 0.0231, accuracy: 1e-9)

        // UTC+14: "now" is already 07-16T02:00 local, so midnight is 07-15T10:00Z
        // and only the 11:30 event is inside today.
        XCTAssertEqual(try costToday(secondsFromGMT: 14 * 3600), 0.021, accuracy: 1e-9)

        // UTC-11: midnight is 07-15T11:00Z — later still, same single event.
        XCTAssertEqual(try costToday(secondsFromGMT: -11 * 3600), 0.021, accuracy: 1e-9)
    }

    // MARK: - Config directory resolution

    func testResolveHonoursCLAUDE_CONFIG_DIR() throws {
        let root = try makeFakeConfigDirectory()
        let resolved = try ClaudeConfigDirectory.resolve(
            environment: [ClaudeConfigDirectory.environmentVariable: root.path]
        )
        XCTAssertEqual(resolved.standardizedFileURL.path, root.standardizedFileURL.path)
    }

    func testResolveFallsBackToDotClaudeInHome() throws {
        let home = try makeFakeConfigDirectory()  // any existing dir works as a fake $HOME
        let dotClaude = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)

        let resolved = try ClaudeConfigDirectory.resolve(environment: [:], homeDirectory: home)
        XCTAssertEqual(resolved.lastPathComponent, ".claude")
        XCTAssertEqual(resolved.standardizedFileURL.path, dotClaude.standardizedFileURL.path)
    }

    func testResolveIgnoresBlankOverride() throws {
        let home = try makeFakeConfigDirectory()
        let dotClaude = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)

        let resolved = try ClaudeConfigDirectory.resolve(
            environment: [ClaudeConfigDirectory.environmentVariable: "   "],
            homeDirectory: home
        )
        XCTAssertEqual(resolved.standardizedFileURL.path, dotClaude.standardizedFileURL.path)
    }

    func testResolveThrowsConfigDirectoryNotFoundForMissingPath() {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("definitely-not-here-\(UUID().uuidString)")

        XCTAssertThrowsError(
            try ClaudeConfigDirectory.resolve(
                environment: [ClaudeConfigDirectory.environmentVariable: missing.path]
            )
        ) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .configDirectoryNotFound)
        }
    }

    func testResolveThrowsWhenOverridePointsAtAFile() throws {
        let root = try makeFakeConfigDirectory()
        let file = root.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: file)

        XCTAssertThrowsError(
            try ClaudeConfigDirectory.resolve(
                environment: [ClaudeConfigDirectory.environmentVariable: file.path]
            )
        ) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .configDirectoryNotFound)
        }
    }

    // MARK: - State file candidates

    /// `.claude.json` is a *sibling* of `~/.claude`, so with no override there
    /// is exactly one place to look.
    func testStateFileCandidatesDefaultsToHomeOnly() {
        let home = URL(fileURLWithPath: "/fake/home", isDirectory: true)

        let candidates = ClaudeConfigDirectory.stateFileCandidates(environment: [:], homeDirectory: home)

        XCTAssertEqual(candidates.map(\.path), ["/fake/home/.claude.json"])
    }

    /// Whether `$CLAUDE_CONFIG_DIR` relocates the state file too is
    /// undetermined upstream, so both places are probed — override first.
    func testStateFileCandidatesProbesTheOverrideFirst() {
        let home = URL(fileURLWithPath: "/fake/home", isDirectory: true)

        let candidates = ClaudeConfigDirectory.stateFileCandidates(
            environment: [ClaudeConfigDirectory.environmentVariable: "/fake/override"],
            homeDirectory: home
        )

        XCTAssertEqual(
            candidates.map(\.path),
            ["/fake/override/.claude.json", "/fake/home/.claude.json"]
        )
    }

    /// Same blank-override rule as `testResolveIgnoresBlankOverride`.
    func testStateFileCandidatesIgnoresBlankOverride() {
        let home = URL(fileURLWithPath: "/fake/home", isDirectory: true)

        let candidates = ClaudeConfigDirectory.stateFileCandidates(
            environment: [ClaudeConfigDirectory.environmentVariable: "   "],
            homeDirectory: home
        )

        XCTAssertEqual(candidates.map(\.path), ["/fake/home/.claude.json"])
    }

    /// `expandingTildeInPath` resolves `~` against the real process
    /// `$HOME` (`NSHomeDirectory()`), not the injected `homeDirectory`
    /// parameter — the override and the default-home path are genuinely
    /// different pieces of state. Asserting against `NSHomeDirectory()`
    /// keeps this hermetic rather than merely checking "some absolute path
    /// came out."
    func testStateFileCandidatesExpandsTildeInOverride() {
        let home = URL(fileURLWithPath: "/fake/home", isDirectory: true)
        let realHome = NSHomeDirectory()

        let candidates = ClaudeConfigDirectory.stateFileCandidates(
            environment: [ClaudeConfigDirectory.environmentVariable: "~/override"],
            homeDirectory: home
        )

        XCTAssertEqual(candidates.first?.path, "\(realHome)/override/.claude.json")
    }

    // MARK: - Directory scanning

    func testInitFromConfigDirectoryScansEveryProjectSubdirectory() throws {
        let root = try makeFakeConfigDirectory()
        let now = Self.referenceNow
        let store = try LocalLogUsageStore(
            configDirectory: root,
            calendar: Self.utcCalendar,
            now: { now }
        )

        // Same numbers as the direct-fixture store: the scan found all three files.
        XCTAssertEqual(try store.entrypointBreakdown(for: .fiveHour).totalTokens, 16_550)
        XCTAssertFalse(try store.dailyUsage(days: 30).isEmpty)
        XCTAssertEqual(store.skippedLines.count, 1, "only the truncated fixture line")
    }

    func testInitFromEnvironmentUsesTheOverride() throws {
        let root = try makeFakeConfigDirectory()
        let now = Self.referenceNow
        let store = try LocalLogUsageStore(
            environment: [ClaudeConfigDirectory.environmentVariable: root.path],
            calendar: Self.utcCalendar,
            now: { now }
        )
        XCTAssertEqual(try store.entrypointBreakdown(for: .fiveHour).totalTokens, 16_550)
    }

    func testSessionFileURLsIgnoresNonJSONLAndMissingProjectsDirectory() throws {
        let root = try makeFakeConfigDirectory()
        let urls = SessionLogParser.sessionFileURLs(inConfigDirectory: root)

        XCTAssertEqual(urls.count, 3)
        XCTAssertTrue(urls.allSatisfy { $0.pathExtension == "jsonl" })
        XCTAssertEqual(urls, urls.sorted { $0.path < $1.path }, "scan order must be deterministic")

        let empty = root.appendingPathComponent("no-projects-here", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertTrue(SessionLogParser.sessionFileURLs(inConfigDirectory: empty).isEmpty)
    }

    func testInitFromConfigDirectoryThrowsWhenDirectoryIsMissing() {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gone-\(UUID().uuidString)", isDirectory: true)

        XCTAssertThrowsError(try LocalLogUsageStore(configDirectory: missing)) { error in
            XCTAssertEqual(error as? ClaudeStatsError, .configDirectoryNotFound)
        }
    }

    func testConfigDirectoryWithoutProjectsTreeYieldsEmptyStore() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("claude-stats-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let store = try LocalLogUsageStore(configDirectory: root)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.skippedLines.isEmpty)
    }

    // MARK: - Incremental refresh

    func testAddingEventsKeepsTheStoreSortedAndPreservesTheClock() throws {
        let store = try makeStore(fixtures: ["cli"])
        let extra = SessionLogParser().parse(fileAt: try Self.fixtureURL("vscode"))
        let merged = store.adding(events: extra.events, skippedLines: extra.skippedLines)

        XCTAssertEqual(merged.events.count, store.events.count + extra.events.count)
        XCTAssertEqual(merged.events.map(\.timestamp), merged.events.map(\.timestamp).sorted())
        XCTAssertEqual(try merged.entrypointBreakdown(for: .fiveHour).tokens(for: .vscode), 150)
        XCTAssertEqual(try merged.entrypointBreakdown(for: .fiveHour).tokens(for: .cli), 13_800)
    }

    func testAddingOutOfOrderEventsStillSortsTheResult() {
        // Synthetic, deliberately out-of-order data — the fixture-based test
        // above happens to already be chronological end-to-end, which would
        // pass whether or not the merge actually sorted anything.
        let now = Self.referenceNow
        let store = LocalLogUsageStore(
            events: [
                UsageEvent(timestamp: now, entrypoint: .cli, modelID: "claude-sonnet-5", usage: TokenUsage(inputTokens: 1)),
            ],
            calendar: Self.utcCalendar,
            now: { now }
        )
        let outOfOrder = [
            UsageEvent(timestamp: now.addingTimeInterval(-3600), entrypoint: .cli, modelID: "claude-sonnet-5", usage: TokenUsage(inputTokens: 2)),
            UsageEvent(timestamp: now.addingTimeInterval(-7200), entrypoint: .cli, modelID: "claude-sonnet-5", usage: TokenUsage(inputTokens: 3)),
        ]
        let merged = store.adding(events: outOfOrder)

        let naiveConcatenation = store.events + outOfOrder
        XCTAssertNotEqual(naiveConcatenation.map(\.timestamp), merged.events.map(\.timestamp))
        XCTAssertEqual(merged.events.map(\.timestamp), merged.events.map(\.timestamp).sorted())
    }

    // breaks-if: the documented contract changes, i.e. `adding` starts dropping
    // events whose ReplyKey the store already holds without the doc saying so.
    func testAddingDoesNotDeduplicateByReplyKey() throws {
        let now = Self.referenceNow
        let key = ReplyKey(messageID: "msg_1", requestID: "req_1")
        let reply = UsageEvent(
            timestamp: now.addingTimeInterval(-60),
            entrypoint: .cli,
            modelID: "claude-sonnet-5",
            usage: TokenUsage(inputTokens: 10),
            replyKey: key
        )
        let store = LocalLogUsageStore(events: [reply], calendar: Self.utcCalendar, now: { now })
        let merged = store.adding(events: [reply])

        XCTAssertEqual(merged.events.count, 2)
        XCTAssertEqual(try merged.entrypointBreakdown(for: .fiveHour).tokens(for: .cli), 20)
    }

    func testEventsInRangeIsInclusiveAtBothEnds() throws {
        let store = try makeStore(fixtures: ["cli"])
        let start = SessionLogParser.parseTimestamp("2026-07-15T09:00:00.000Z")!
        let end = SessionLogParser.parseTimestamp("2026-07-15T11:30:00.000Z")!

        let slice = store.events(in: start, to: end)
        XCTAssertEqual(slice.count, 2)
        XCTAssertEqual(slice.first?.timestamp, start)
        XCTAssertEqual(slice.last?.timestamp, end)
        XCTAssertTrue(store.events(in: end, to: start).isEmpty, "inverted range yields nothing")
    }

    // MARK: - Folded daily history

    /// Days-ago shorthand relative to the frozen clock.
    private func date(daysAgo: Double) -> Date {
        Self.referenceNow.addingTimeInterval(-daysAgo * 86_400)
    }

    func testAddingEventsCarriesTheFoldedDailyCellsThrough() throws {
        let now = Self.referenceNow
        let foldedDay = Self.utcCalendar.startOfDay(for: date(daysAgo: 20))
        let dailyCells: [DailyUsageCell: DailyUsageTotals] = [
            DailyUsageCell(day: foldedDay, modelID: "claude-sonnet-5", entrypoint: .cli):
                DailyUsageTotals(
                    usage: TokenUsage(inputTokens: 100, outputTokens: 50),
                    estimatedCostUSD: 1
                )
        ]
        let base = LocalLogUsageStore(
            events: [],
            historicalDailyCells: dailyCells,
            calendar: Self.utcCalendar,
            now: { now }
        )
        let grown = base.adding(events: [UsageEvent(
            timestamp: date(daysAgo: 0.5),
            modelID: "claude-sonnet-5",
            usage: TokenUsage(inputTokens: 10, outputTokens: 5)
        )])
        // The folded daily cells have to ride along, or an
        // incrementally-refreshed store draws a chart that starts at the
        // newest event instead of at the oldest day anything happened.
        XCTAssertEqual(grown.historicalDailyCells, dailyCells)
        XCTAssertEqual(try grown.dailyUsage(days: 30).days.first, foldedDay)
    }

    // breaks-if: `windowStart(days:endingAt:calendar:)` steps back `days` instead of `days - 1`, or `chartWindowDays` changes
    func testTheChartWindowIsThirtyDaysAndSharedWithTheDailyQuery() throws {
        // The index's file cutoff and the app's chart both read this value.
        XCTAssertEqual(LocalLogUsageStore.chartWindowDays, 30)
        let now = Self.referenceNow
        let start = try XCTUnwrap(LocalLogUsageStore.windowStart(days: 30, endingAt: now, calendar: Self.utcCalendar))
        XCTAssertEqual(start, Self.utcCalendar.startOfDay(for: date(daysAgo: 29)))
        // One event on the first charted day, one the day before it.
        let store = LocalLogUsageStore(
            events: [
                UsageEvent(timestamp: start.addingTimeInterval(-1), usage: TokenUsage(inputTokens: 7)),
                UsageEvent(timestamp: start, usage: TokenUsage(inputTokens: 5)),
            ],
            calendar: Self.utcCalendar,
            now: { now }
        )
        let history = try store.dailyUsage(days: LocalLogUsageStore.chartWindowDays)
        XCTAssertEqual(history.days.first, start)
        XCTAssertEqual(history.total.reduce(0) { $0 + $1.totalTokens }, 5)
    }

    // MARK: - Protocol conformance

    func testConformsToUsageStoringAndIsUsableThroughTheProtocol() throws {
        let store: any UsageStoring = try makeStore()

        XCTAssertEqual(try store.entrypointBreakdown(for: .fiveHour).totalTokens, 16_550)
        XCTAssertFalse(try store.dailyUsage(days: 30).isEmpty)
        XCTAssertGreaterThan(try store.estimatedCostToday(), 0)
    }
}
