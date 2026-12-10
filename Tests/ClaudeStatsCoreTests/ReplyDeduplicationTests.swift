import XCTest
@testable import ClaudeStatsCore

/// One reply is counted once: Claude Code writes a reply as several lines that
/// repeat the same `usage`, and a resumed session copies lines into a new file.
/// Covers the parser (within a file, and across files for a one-shot parse) and
/// ``SessionCorpusIndex`` (across files, through every kind of incremental
/// rebuild).
final class ReplyDeduplicationTests: XCTestCase {

    static let referenceNow = SessionLogParser.parseTimestamp("2026-07-15T12:00:00.000Z")!

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private final class ParseCounter {
        private(set) var parsedPaths: [String] = []
        func reset() { parsedPaths = [] }
        func parse(_ url: URL) -> SessionLogParser.ParseResult {
            parsedPaths.append(url.lastPathComponent)
            return SessionLogParser().parse(fileAt: url)
        }
    }

    // MARK: - Fixtures

    private var configDirectory: URL!
    private var projectDirectory: URL!

    override func setUpWithError() throws {
        configDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("reply-dedup-tests-\(UUID().uuidString)", isDirectory: true)
        projectDirectory = configDirectory.appendingPathComponent("projects/-tmp-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { [configDirectory] in
            if let configDirectory { try? FileManager.default.removeItem(at: configDirectory) }
        }
    }

    /// One `assistant` line. `messageID: nil` leaves `message.id` out,
    /// `requestID: nil` leaves `requestId` out.
    private func line(
        messageID: String? = "msg_1",
        requestID: String? = "req_1",
        hoursAgo: Double = 1,
        entrypoint: String = "cli",
        model: String = "claude-sonnet-5",
        inputTokens: Int = 100,
        outputTokens: Int = 50
    ) -> String {
        let timestamp = Self.referenceNow.addingTimeInterval(-hoursAgo * 3600)
        let iso = timestamp.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let request = requestID.map { #""requestId":"\#($0)","# } ?? ""
        let identifier = messageID.map { #""id":"\#($0)","# } ?? ""
        return #"{"type":"assistant","entrypoint":"\#(entrypoint)","timestamp":"\#(iso)","isSidechain":false,"sessionId":"s1",\#(request)"message":{\#(identifier)"role":"assistant","model":"\#(model)","usage":{"input_tokens":\#(inputTokens),"output_tokens":\#(outputTokens),"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
    }

    private func parse(_ lines: [String]) -> SessionLogParser.ParseResult {
        SessionLogParser().parse(jsonlText: lines.joined(separator: "\n") + "\n", path: "/test.jsonl")
    }

    @discardableResult
    private func write(_ name: String, _ lines: [String]) throws -> URL {
        let url = projectDirectory.appendingPathComponent("\(name).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    private func makeIndex(
        clock: Clock,
        counter: ParseCounter = ParseCounter(),
        retention: TimeInterval = SessionCorpusIndex.defaultRetention
    ) -> SessionCorpusIndex {
        SessionCorpusIndex(
            configDirectory: configDirectory,
            retention: retention,
            calendar: Self.utcCalendar,
            now: { clock.now },
            parseFile: { counter.parse($0) }
        )
    }

    private func change(_ name: String, _ flags: FileChange.Flags) -> FileChange {
        FileChange(path: projectDirectory.appendingPathComponent("\(name).jsonl").path, flags: flags)
    }

    /// Everything the snapshot reports, reduced to what must not depend on how
    /// the index got there: per-event data, folded totals per model and per
    /// day. Event order is left out on purpose, a promoted copy lands at the
    /// end of its file's events.
    private struct Totals: Equatable {
        var events: [String]
        var byModel: [String: TokenUsage]
        var daily: [String: TokenUsage]
        var grandTotal: Int
    }

    private func totals(of store: LocalLogUsageStore) -> Totals {
        let events = store.events.map {
            "\($0.timestamp.timeIntervalSince1970)|\($0.entrypoint?.rawValue ?? "-")|\($0.modelID ?? "-")|\($0.usage)"
        }.sorted()
        var byModel: [String: TokenUsage] = [:]
        for (model, total) in store.historicalByModel { byModel[model ?? "-"] = total.usage }
        var daily: [String: TokenUsage] = [:]
        for (cell, total) in store.historicalDailyCells {
            daily["\(cell.day.timeIntervalSince1970)|\(cell.modelID ?? "-")|\(cell.entrypoint?.rawValue ?? "-")"] = total.usage
        }
        let grandTotal = store.events.reduce(0) { $0 + $1.usage.totalTokens }
            + store.historicalByModel.values.reduce(0) { $0 + $1.usage.totalTokens }
        return Totals(events: events, byModel: byModel, daily: daily, grandTotal: grandTotal)
    }

    private func tokens(_ store: LocalLogUsageStore) -> Int { totals(of: store).grandTotal }

    // MARK: - Parser: one reply, several lines

    func testAReplyWrittenAsSeveralLinesIsOneEvent() {
        let result = parse([line(), line(), line()])
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events.first?.usage.inputTokens, 100)
        XCTAssertEqual(result.events.first?.usage.outputTokens, 50)
    }

    // breaks-if: the collapse in ParseResult.collapseRepeatedReplies compares only token counts, not the reply key
    func testTwoRepliesWithIdenticalTokensAreBothCounted() {
        let result = parse([line(messageID: "msg_1", requestID: "req_1"), line(messageID: "msg_2", requestID: "req_2")])
        XCTAssertEqual(result.events.count, 2)
    }

    // breaks-if: the key ignores requestId, so the same message.id under two requests collapses
    func testTheSameMessageIDUnderAnotherRequestIsAnotherReply() {
        let result = parse([line(messageID: "msg_1", requestID: "req_1"), line(messageID: "msg_1", requestID: "req_2")])
        XCTAssertEqual(result.events.count, 2)
    }

    // breaks-if: a line without message.id is given a key, or skipped, instead of counted as it is
    func testLinesWithoutMessageIDAreAllCounted() {
        let result = parse([line(messageID: nil), line(messageID: nil), line(messageID: nil, requestID: nil)])
        XCTAssertEqual(result.events.count, 3)
        XCTAssertTrue(result.events.allSatisfy { $0.replyKey == nil })
    }

    // breaks-if: an empty message.id is hashed like a real id, so every line with one collapses into one reply
    func testAnEmptyMessageIDIsNotAKey() {
        let result = parse([line(messageID: ""), line(messageID: "")])
        XCTAssertEqual(result.events.count, 2)
        XCTAssertTrue(result.events.allSatisfy { $0.replyKey == nil })
    }

    // breaks-if: message.id or requestId decode strictly as String again, so a non-string value fails the whole line
    func testANonStringMessageIDOrRequestIDKeepsTheLine() {
        let numericID = line(messageID: "msg_1")
            .replacingOccurrences(of: #""id":"msg_1""#, with: #""id":42"#)
        let objectRequest = line(requestID: "req_1")
            .replacingOccurrences(of: #""requestId":"req_1""#, with: #""requestId":{"x":1}"#)
        let nullRequest = line(requestID: "req_1")
            .replacingOccurrences(of: #""requestId":"req_1""#, with: #""requestId":null"#)
        let result = parse([numericID, objectRequest, nullRequest])

        XCTAssertTrue(result.skippedLines.isEmpty)
        XCTAssertEqual(result.events.count, 2, "the two lines with a usable id and no usable requestId are one reply")
        XCTAssertNil(result.events[0].replyKey)
        XCTAssertEqual(result.events[1].replyKey, ReplyKey(messageID: "msg_1", requestID: nil))
    }

    // breaks-if: the hash seed or constants change, or Hasher replaces the fixed FNV mixing
    func testReplyKeyHashIsStableAcrossRuns() {
        XCTAssertEqual(ReplyKey(messageID: "msg_1", requestID: "req_1").hash, 0xdad8_7b47_36e7_4c8b)
        XCTAssertEqual(ReplyKey(messageID: "msg_ü", requestID: "req_1").hash, 0xfc73_77ea_abb9_7e02)
        XCTAssertNotEqual(ReplyKey(messageID: "msg_1", requestID: nil), ReplyKey(messageID: "msg_1", requestID: ""))
        XCTAssertEqual(ReplyKey(messageID: "msg_1", requestID: nil), ReplyKey(messageID: "msg_1", requestID: nil))
    }

    // breaks-if: a missing requestId makes the parser skip the check or treat it as an empty string
    func testAMissingRequestIDIsPartOfTheKey() {
        let twoWithout = parse([line(requestID: nil), line(requestID: nil)])
        XCTAssertEqual(twoWithout.events.count, 1, "copies that both lack a requestId are one reply")

        let mixed = parse([line(requestID: nil), line(requestID: "req_1"), line(requestID: "")])
        XCTAssertEqual(mixed.events.count, 3, "no requestId, an id and an empty id are three different keys")
    }

    func testTheEarliestCopyIsCountedWhateverTheLineOrder() {
        let result = parse([
            line(hoursAgo: 1, entrypoint: "cli"),
            line(hoursAgo: 3, entrypoint: "sdk-cli"),
            line(hoursAgo: 2, entrypoint: "claude-vscode"),
        ])
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events[0].entrypoint, .sdkAgent, "the copy 3 hours ago is the earliest")
        XCTAssertEqual(result.events[0].timestamp, Self.referenceNow.addingTimeInterval(-3 * 3600))
    }

    func testCopiesWithTheSameTimestampKeepTheFirstLine() {
        let result = parse([line(entrypoint: "cli"), line(entrypoint: "sdk-cli")])
        XCTAssertEqual(result.events.map(\.entrypoint), [.cli])
    }

    func testCollapsingKeepsThePositionOfTheFirstCopy() {
        let result = parse([
            line(messageID: "msg_a", requestID: "req_a", inputTokens: 1),
            line(messageID: "msg_b", requestID: "req_b", inputTokens: 2),
            line(messageID: "msg_a", requestID: "req_a", inputTokens: 1),
            line(messageID: nil, inputTokens: 3),
        ])
        XCTAssertEqual(result.events.map(\.usage.inputTokens), [1, 2, 3])
    }

    // breaks-if: collapseRepeatedReplies drops the only event, or fails on an empty event list
    func testEmptyAndSingleLineFilesNeedNoCollapsing() {
        XCTAssertEqual(parse([]).events.count, 0)
        XCTAssertEqual(parse([line()]).events.count, 1)
    }

    // breaks-if: collapseRepeatedReplies drops or swallows malformed lines instead of leaving them in skippedLines
    func testMalformedLinesAreStillReportedNextToCollapsedReplies() {
        let result = parse([line(), line(), #"{"type":"assistant","truncated"#])
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.skippedLines.count, 1)
    }

    func testParsingTheSameTextTwiceGivesTheSameKeys() {
        let lines = [line(), line(messageID: "msg_2", requestID: "req_2")]
        XCTAssertEqual(parse(lines).events.map(\.replyKey), parse(lines).events.map(\.replyKey))
        XCTAssertNotEqual(parse(lines).events[0].replyKey, parse(lines).events[1].replyKey)
    }

    // MARK: - Parser: across files

    func testParseAllSessionsCountsAReplyOnceAcrossFiles() throws {
        try write("a", [line(), line()])
        try write("b", [line()])
        let result = SessionLogParser().parseAllSessions(inConfigDirectory: configDirectory)
        XCTAssertEqual(result.events.count, 1)
    }

    func testParseAllSessionsKeepsTheEarliestCopyAcrossFiles() throws {
        try write("a", [line(hoursAgo: 1, entrypoint: "cli")])
        try write("b", [line(hoursAgo: 2, entrypoint: "sdk-cli")])
        let result = SessionLogParser().parseAllSessions(inConfigDirectory: configDirectory)
        XCTAssertEqual(result.events.map(\.entrypoint), [.sdkAgent])
    }

    func testParseAllSessionsBreaksATieByPath() throws {
        try write("b", [line(entrypoint: "sdk-cli")])
        try write("a", [line(entrypoint: "cli")])
        let result = SessionLogParser().parseAllSessions(inConfigDirectory: configDirectory)
        XCTAssertEqual(result.events.map(\.entrypoint), [.cli], "a.jsonl sorts first")
    }

    // MARK: - Index: counted once

    func testIndexCountsAReplyWrittenAsSeveralLinesOnce() throws {
        try write("a", [line(), line(), line()])
        let store = makeIndex(clock: Clock(Self.referenceNow)).rebuild()
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.events.reduce(0) { $0 + $1.usage.outputTokens }, 50)
    }

    func testIndexCountsTheCostOfAReplyOnce() throws {
        try write("a", [line(), line()])
        try write("b", [line()])
        let store = makeIndex(clock: Clock(Self.referenceNow)).rebuild()
        let single = try XCTUnwrap(SessionLogParser().parse(jsonlText: line() + "\n", path: "x").events.first)
        XCTAssertGreaterThan(single.estimatedCostUSD, 0)
        XCTAssertEqual(store.events.reduce(0) { $0 + $1.estimatedCostUSD }, single.estimatedCostUSD, accuracy: 1e-12)
    }

    func testIndexCountsAReplyInTwoFilesOnce() throws {
        try write("a", [line()])
        try write("b", [line()])
        XCTAssertEqual(makeIndex(clock: Clock(Self.referenceNow)).rebuild().events.count, 1)
    }

    // breaks-if: the registry keys on tokens or timestamps instead of the reply key
    func testIndexCountsTwoRepliesWithIdenticalTokensBoth() throws {
        try write("a", [line(messageID: "msg_1", requestID: "req_1")])
        try write("b", [line(messageID: "msg_2", requestID: "req_2")])
        XCTAssertEqual(makeIndex(clock: Clock(Self.referenceNow)).rebuild().events.count, 2)
    }

    // breaks-if: the index drops lines that carry no message.id
    func testIndexStillCountsLinesWithoutMessageID() throws {
        try write("a", [line(messageID: nil), line(messageID: nil)])
        try write("b", [line(messageID: nil)])
        XCTAssertEqual(makeIndex(clock: Clock(Self.referenceNow)).rebuild().events.count, 3)
    }

    func testIndexCountsTheEarliestCopyAcrossFiles() throws {
        try write("a", [line(hoursAgo: 1, entrypoint: "cli")])
        try write("b", [line(hoursAgo: 2, entrypoint: "sdk-cli")])
        let events = makeIndex(clock: Clock(Self.referenceNow)).rebuild().events
        XCTAssertEqual(events.map(\.entrypoint), [.sdkAgent])
    }

    func testIndexBreaksATieByPath() throws {
        try write("b", [line(entrypoint: "sdk-cli")])
        try write("a", [line(entrypoint: "cli")])
        let events = makeIndex(clock: Clock(Self.referenceNow)).rebuild().events
        XCTAssertEqual(events.map(\.entrypoint), [.cli])
    }

    // breaks-if: a rebuild of unchanged files registers or folds a reply a second time
    func testARepeatedRebuildChangesNothing() throws {
        try write("a", [line(), line(messageID: "msg_2", requestID: "req_2")])
        try write("b", [line(), line(hoursAgo: 400)])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        let first = totals(of: index.rebuild())
        XCTAssertEqual(totals(of: index.rebuild()), first)
        XCTAssertEqual(totals(of: index.rebuild(changed: FileChangeBatch(changes: [change("a", .modified)]))), first)
    }

    // MARK: - Index: ownership moves

    func testDeletingTheFileThatCountsAReplyHandsItToTheOtherCopy() throws {
        let a = try write("a", [line()])
        try write("b", [line()])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        XCTAssertEqual(index.rebuild().events.count, 1)

        try FileManager.default.removeItem(at: a)
        XCTAssertEqual(index.rebuild().events.count, 1, "b's copy counts now")
        XCTAssertEqual(
            index.rebuild(changed: FileChangeBatch(changes: [change("a", .removed)])).events.count, 1
        )
    }

    func testDeletingTheOnlyFileOfAReplyRemovesIt() throws {
        let a = try write("a", [line()])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        XCTAssertEqual(index.rebuild().events.count, 1)
        try FileManager.default.removeItem(at: a)
        XCTAssertEqual(index.rebuild().events.count, 0)
    }

    func testDeletingTheFileThatCountsAFoldedReplyHandsItToTheOtherCopy() throws {
        let a = try write("a", [line(hoursAgo: 400)])
        try write("b", [line(hoursAgo: 400)])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        let both = index.rebuild()
        let single = tokens(both)
        XCTAssertEqual(single, 150, "an aged reply is folded once, not twice")

        try FileManager.default.removeItem(at: a)
        XCTAssertEqual(tokens(index.rebuild()), single, "b's aged copy is folded in when a goes")
    }

    // breaks-if: dropping a file that only shadows a reply also removes the copy another file counts
    func testDeletingTheNonCountingFileChangesNothing() throws {
        try write("a", [line()])
        let b = try write("b", [line()])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        let before = totals(of: index.rebuild())
        try FileManager.default.removeItem(at: b)
        XCTAssertEqual(totals(of: index.rebuild()), before)
    }

    func testARewrittenFileThatDropsTheReplyHandsItOver() throws {
        let a = try write("a", [line(), line(messageID: "msg_2", requestID: "req_2", inputTokens: 7)])
        try write("b", [line()])
        let index = makeIndex(clock: Clock(Self.referenceNow))
        XCTAssertEqual(index.rebuild().events.count, 2)

        try Data((line(messageID: "msg_2", requestID: "req_2", inputTokens: 7) + "\n").utf8).write(to: a)
        let store = index.rebuild(changed: FileChangeBatch(changes: [change("a", .modified)]))
        XCTAssertEqual(store.events.count, 2, "msg_1 is b's alone now, msg_2 is still a's")
    }

    func testAnEarlierCopyInANewFileTakesOverARecentReply() throws {
        try write("b", [line(hoursAgo: 1, entrypoint: "cli")])
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)
        XCTAssertEqual(index.rebuild().events.map(\.entrypoint), [.cli])

        try write("c", [line(hoursAgo: 2, entrypoint: "sdk-cli")])
        counter.reset()
        let store = index.rebuild(changed: FileChangeBatch(changes: [change("c", .created)]))
        XCTAssertEqual(store.events.map(\.entrypoint), [.sdkAgent])
        XCTAssertEqual(counter.parsedPaths, ["c.jsonl"], "a recent copy moves aside without a reparse")
    }

    /// The copy b folded cannot be taken back out of b's totals, so b is parsed
    /// again and rebuilt without it.
    func testAnEarlierCopyInANewFileTakesOverAFoldedReply() throws {
        try write("b", [line(hoursAgo: 400, entrypoint: "cli")])
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)
        XCTAssertEqual(tokens(index.rebuild()), 150)

        try write("c", [line(hoursAgo: 500, entrypoint: "sdk-cli")])
        counter.reset()
        let store = index.rebuild(changed: FileChangeBatch(changes: [change("c", .created)]))
        XCTAssertEqual(tokens(store), 150, "still one reply")
        XCTAssertEqual(counter.parsedPaths.sorted(), ["b.jsonl", "c.jsonl"])
        XCTAssertEqual(totals(of: store), totals(of: makeIndex(clock: Clock(Self.referenceNow)).rebuild()))
    }

    // breaks-if: the index reparses files that only share history with the changed file
    func testAppendingToAFileDoesNotReparseTheFilesSharingItsHistory() throws {
        try write("a", [line(hoursAgo: 400), line(messageID: "msg_2", requestID: "req_2", hoursAgo: 3)])
        try write("b", [line(hoursAgo: 400), line(messageID: "msg_2", requestID: "req_2", hoursAgo: 3)])
        let counter = ParseCounter()
        let index = makeIndex(clock: Clock(Self.referenceNow), counter: counter)
        _ = index.rebuild()

        try write("a", [
            line(hoursAgo: 400), line(messageID: "msg_2", requestID: "req_2", hoursAgo: 3),
            line(messageID: "msg_3", requestID: "req_3", hoursAgo: 0.5),
        ])
        counter.reset()
        let store = index.rebuild(changed: FileChangeBatch(changes: [change("a", .modified)]))
        XCTAssertEqual(counter.parsedPaths, ["a.jsonl"])
        XCTAssertEqual(store.events.count, 2)
        XCTAssertEqual(tokens(store), 450)
    }

    func testACopyThatAgesPastTheCutoffAfterItsFileLostTheReplyIsFolded() throws {
        let a = try write("a", [line(hoursAgo: 1)])
        try write("b", [line(hoursAgo: 1)])
        let clock = Clock(Self.referenceNow)
        let index = makeIndex(clock: clock, retention: 3 * 3600)
        XCTAssertEqual(index.rebuild().events.count, 1)

        clock.now = Self.referenceNow.addingTimeInterval(5 * 3600)
        try FileManager.default.removeItem(at: a)
        let store = index.rebuild()
        XCTAssertEqual(store.events.count, 0)
        XCTAssertEqual(tokens(store), 150, "b's copy is promoted straight into the folded totals")
    }

    // MARK: - Index: any sequence of rebuilds equals one fresh parse

    private struct SeededGenerator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    func testEverySequenceOfRebuildsMatchesAFreshParse() throws {
        let names = ["a", "b", "c", "d"]
        let ages: [Double] = [0.5, 1, 2, 30, 190, 200, 400, 500]
        let entrypoints = ["cli", "sdk-cli", "claude-vscode"]
        // Each write gets its own strictly later mtime. The index skips a file
        // whose mtime and size match its cache, and a rewrite can keep the size,
        // so a coarse filesystem clock would otherwise hide the change.
        var fileStamp = Date(timeIntervalSince1970: 1_700_000_000)
        for seed in 1...12 {
            var random = SeededGenerator(state: UInt64(seed))
            for name in names { try? FileManager.default.removeItem(at: projectDirectory.appendingPathComponent("\(name).jsonl")) }
            let clock = Clock(Self.referenceNow)
            let index = makeIndex(clock: clock)
            var scoped = false

            for step in 0..<40 {
                let name = names[random.next(names.count)]
                let url = projectDirectory.appendingPathComponent("\(name).jsonl")
                var flags: FileChange.Flags = .modified
                if random.next(5) == 0 {
                    try? FileManager.default.removeItem(at: url)
                    flags = .removed
                } else {
                    var lines: [String] = []
                    for _ in 0..<(1 + random.next(5)) {
                        let reply = random.next(6)
                        let hasID = random.next(8) != 0
                        lines.append(line(
                            messageID: hasID ? "msg_\(reply)" : nil,
                            requestID: random.next(5) == 0 ? nil : "req_\(reply)",
                            hoursAgo: ages[random.next(ages.count)],
                            entrypoint: entrypoints[random.next(entrypoints.count)],
                            inputTokens: 10 + reply
                        ))
                    }
                    try write(name, lines)
                    fileStamp = fileStamp.addingTimeInterval(1)
                    try FileManager.default.setAttributes([.modificationDate: fileStamp], ofItemAtPath: url.path)
                }
                if random.next(6) == 0 { clock.now = clock.now.addingTimeInterval(Double(1 + random.next(120)) * 3600) }

                let store = scoped
                    ? index.rebuild(changed: FileChangeBatch(changes: [change(name, flags)]))
                    : index.rebuild()
                scoped = random.next(3) != 0

                let fresh = makeIndex(clock: clock).rebuild()
                XCTAssertEqual(totals(of: store), totals(of: fresh), "seed \(seed), step \(step)")

                // And against a parse that never saw the index: the same
                // replies, counted once, before any folding.
                let parsed = SessionLogParser().parseAllSessions(inConfigDirectory: configDirectory)
                XCTAssertEqual(
                    tokens(store), parsed.events.reduce(0) { $0 + $1.usage.totalTokens },
                    "seed \(seed), step \(step)"
                )
            }
        }
    }
}
