import XCTest
@testable import ClaudeStatsCore

/// The account list read out of `cswap list --json`: which rows become blocks
/// or dimmed lines, in what order, and what every failure of the run leaves.
final class CswapAccountsTests: XCTestCase {
    // MARK: - Fixtures

    private final class StubRunner: CswapProcessRunning, @unchecked Sendable {
        private let lock = NSLock()
        private let result: Result<CswapProcessOutput, CswapProcessError>
        private(set) var calls: [(URL, [String], TimeInterval)] = []

        init(_ result: Result<CswapProcessOutput, CswapProcessError>) {
            self.result = result
        }

        convenience init(json: String, exitStatus: Int32 = 0) {
            self.init(.success(CswapProcessOutput(exitStatus: exitStatus, standardOutput: Data(json.utf8))))
        }

        var runCount: Int { lock.withLock { calls.count } }

        func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> CswapProcessOutput {
            lock.withLock { calls.append((executable, arguments, timeout)) }
            return try result.get()
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ date: Date) { current = date }
        var now: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    /// 2026-12-10T13:00:00Z.
    private let now = Date(timeIntervalSince1970: 1_796_907_600)
    private let binary = URL(fileURLWithPath: "/opt/test/cswap")

    /// An ISO-8601 string `seconds` after `now`.
    private func iso(_ seconds: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: now.addingTimeInterval(seconds))
    }

    private func date(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    private func usage(
        fiveHour: String? = nil, sevenDay: String? = nil, scoped: String = "[]", spend: String? = nil
    ) -> String {
        let five = fiveHour ?? #"{"pct": 23.0, "resetsAt": "\#(iso(3600))"}"#
        let seven = sevenDay ?? #"{"pct": 88.0, "resetsAt": "\#(iso(86_400))"}"#
        let spendPart = spend.map { #", "spend": \#($0)"# } ?? ""
        return #"{"fiveHour": \#(five), "sevenDay": \#(seven), "scoped": \#(scoped)\#(spendPart)}"#
    }

    /// One raw row. A `nil` string argument leaves that key out; `usage` is raw JSON.
    private func row(
        number: Int? = 1,
        alias: String? = nil,
        email: String? = "a@example.com",
        active: Bool = false,
        disabled: Bool = false,
        managed: Bool? = nil,
        status: String? = "ok",
        usage: String? = nil,
        fetchedAt: TimeInterval? = -60,
        lastGood: TimeInterval? = nil
    ) -> String {
        var parts = [#""active": \#(active)"#, #""disabled": \#(disabled)"#]
        if let managed { parts.append(#""managed": \#(managed)"#) }
        if let number { parts.append(#""number": \#(number)"#) }
        if let alias { parts.append(#""alias": "\#(alias)""#) }
        if let email { parts.append(#""email": "\#(email)""#) }
        if let status { parts.append(#""usageStatus": "\#(status)""#) }
        parts.append(#""usage": \#(usage ?? self.usage())"#)
        if let fetchedAt { parts.append(#""usageFetchedAt": "\#(iso(fetchedAt))""#) }
        if let lastGood { parts.append(#""lastGoodFetchedAt": "\#(iso(lastGood))""#) }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    private func list(_ rows: [String]) -> String {
        #"{"schemaVersion": 1, "accounts": [\#(rows.joined(separator: ", "))]}"#
    }

    private func provider(
        _ runner: StubRunner,
        settings: CswapSettings = CswapSettings(),
        located: URL?? = .none,
        clock: Clock? = nil
    ) -> CswapQuotaProvider {
        let binary = located ?? binary
        let clock = clock ?? Clock(now)
        return CswapQuotaProvider(
            settings: { settings },
            runner: runner,
            locate: { $0.enabled ? binary : nil },
            now: { clock.now }
        )
    }

    private func entries(_ rows: [String]) async -> [CswapAccountEntry] {
        await provider(StubRunner(json: list(rows))).currentCswapAccounts().entries
    }

    // MARK: - Naming and order

    func testNamesAnAccountByAliasThenEmailThenOrganisation() async {
        let result = await entries([
            row(number: 1, alias: "work", email: "a@example.com"),
            row(number: 2, alias: nil, email: "b@example.com"),
            row(number: 3, alias: " ", email: nil).replacingOccurrences(
                of: #""usageStatus""#, with: #""organizationName": "Example GmbH", "usageStatus""#),
        ])
        XCTAssertEqual(result.map(\.name), ["work", "b@example.com", "Example GmbH"])
    }

    func testEntriesAreInSlotOrderWithUnnumberedRowsLastInListedOrder() async {
        let result = await entries([
            row(number: 3, email: "c@example.com"),
            row(number: nil, email: "x@example.com"),
            row(number: 1, email: "a@example.com"),
            row(number: nil, email: "y@example.com"),
            row(number: 2, email: "b@example.com"),
        ])
        XCTAssertEqual(
            result.map(\.name),
            ["a@example.com", "b@example.com", "c@example.com", "x@example.com", "y@example.com"])
    }

    // breaks-if: the `value == value.rounded()` or `abs(value) < 1_000_000`
    // guard on the slot number is removed, or equal slots lose listed order.
    func testSlotNumbersOutsideTheWholeNumberRangeCountAsUnnumbered() async {
        func numbered(_ raw: String, _ email: String) -> String {
            row(number: 1, email: email).replacingOccurrences(of: #""number": 1"#, with: #""number": \#(raw)"#)
        }
        let result = await entries([
            numbered("1.5", "half@example.com"),
            numbered("1000000", "million@example.com"),
            numbered("999999", "max@example.com"),
            numbered("-1", "negative@example.com"),
            numbered("2", "first-two@example.com"),
            numbered("2", "second-two@example.com"),
        ])
        XCTAssertEqual(result.map(\.number), [-1, 2, 2, 999_999, nil, nil])
        XCTAssertEqual(
            result.map(\.name),
            [
                "negative@example.com", "first-two@example.com", "second-two@example.com",
                "max@example.com", "half@example.com", "million@example.com",
            ])
    }

    func testTheActiveRowIsTheDefaultAndADisabledRowIsShownLikeAnyOther() async throws {
        let result = await entries([
            row(number: 1, email: "a@example.com", active: false, disabled: true),
            row(number: 2, email: "b@example.com", active: true),
        ])
        XCTAssertEqual(result.map(\.isDefault), [false, true])
        XCTAssertEqual(result.map(\.isDisabled), [true, false])
        XCTAssertTrue(result.allSatisfy(\.isFullBlock), "a disabled account keeps its full block")
        let defaultEntry = CswapAccountsReading(entries: result).defaultEntry
        XCTAssertEqual(defaultEntry?.name, "b@example.com")
    }

    /// After `cswap switch` the next list marks another row active, and that
    /// row is the default from then on.
    func testSwitchingMovesTheDefaultMarker() async {
        let before = await entries([row(number: 1, active: true), row(number: 2, email: "b@example.com")])
        let after = await entries([row(number: 1), row(number: 2, email: "b@example.com", active: true)])
        XCTAssertEqual(CswapAccountsReading(entries: before).defaultEntry?.number, 1)
        XCTAssertEqual(CswapAccountsReading(entries: after).defaultEntry?.number, 2)
    }

    // MARK: - A usable reading

    func testAGoodRowIsAReadingWithTheWindowsScopedRowsAndAccount() async throws {
        let scoped = #"[{"pct": 40.0, "name": "Fable"}]"#
        let result = await entries([row(usage: usage(scoped: scoped), fetchedAt: -90)])

        guard case .reading(let snapshot) = try XCTUnwrap(result.first).state else {
            return XCTFail("expected a reading, got \(String(describing: result.first?.state))")
        }
        XCTAssertEqual(snapshot.confidence, .cswap)
        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
        XCTAssertEqual(snapshot.sevenDay?.percentUsed, 88)
        XCTAssertEqual(snapshot.scopedWeekly.map(\.label), ["Fable"])
        XCTAssertEqual(snapshot.capturedAt, date(-90))
        XCTAssertEqual(snapshot.account?.uuid, "cswap:a@example.com")
    }

    func testAnExpiredWindowIsDroppedButTheOtherSurvives() async throws {
        let expired = #"{"pct": 97.0, "resetsAt": "\#(iso(-1))"}"#
        let result = await entries([row(usage: usage(fiveHour: expired))])

        guard case .reading(let snapshot) = try XCTUnwrap(result.first).state else {
            return XCTFail("expected a reading")
        }
        XCTAssertNil(snapshot.fiveHour)
        XCTAssertEqual(snapshot.sevenDay?.percentUsed, 88)
    }

    // MARK: - No reading, and the 24-hour boundary

    // breaks-if: the usage-null branch of `CswapAccountParser.state` stops
    // checking `lastGoodFetchedAt`, so a recently good account becomes a
    // dimmed line (or an old one keeps a block).
    func testNullUsageWithAGoodReadingUnder24HoursKeepsItsBlock() async throws {
        let ages: [TimeInterval] = [3600, 24 * 3600 - 1]
        for age in ages {
            let result = await entries([row(status: "unavailable", usage: "null", fetchedAt: nil, lastGood: -age)])
            XCTAssertEqual(
                try XCTUnwrap(result.first).state, .noReading(lastReadingAt: date(-age)), "age \(age) s")
        }
    }

    // breaks-if: the 24-hour comparison becomes `<=`, so a reading exactly 24
    // hours old keeps its block.
    func testAReadingExactly24HoursOldIsADimmedLine() async throws {
        let age = CswapAccountParser.noReadingHorizon
        let result = await entries([row(status: "unavailable", usage: "null", fetchedAt: nil, lastGood: -age)])
        XCTAssertEqual(
            try XCTUnwrap(result.first).state, .dimmed(.noRecentReading(lastReadingAt: date(-age))))
    }

    func testNullUsageWithAReadingOlderThan24HoursIsADimmedLineWithItsDate() async throws {
        let result = await entries([
            row(status: "unavailable", usage: "null", fetchedAt: nil, lastGood: -(24 * 3600 + 1))
        ])
        XCTAssertEqual(
            try XCTUnwrap(result.first).state,
            .dimmed(.noRecentReading(lastReadingAt: date(-(24 * 3600 + 1)))))
    }

    func testNullUsageWithNoGoodReadingAtAllIsADimmedLineWithoutADate() async throws {
        let result = await entries([row(status: "unavailable", usage: "null", fetchedAt: nil, lastGood: nil)])
        XCTAssertEqual(try XCTUnwrap(result.first).state, .dimmed(.noRecentReading(lastReadingAt: nil)))
        XCTAssertFalse(try XCTUnwrap(result.first).isFullBlock)
    }

    // breaks-if: the per-account staleness check is removed, so a reading
    // cswap fetched an hour ago is drawn as live numbers.
    func testAStaleReadingIsNotShownAsLiveNumbers() async throws {
        let threshold = QuotaSnapshot.defaultStalenessThreshold
        let stale = await entries([row(fetchedAt: -(threshold + 1), lastGood: -(threshold + 1))])
        XCTAssertEqual(
            try XCTUnwrap(stale.first).state, .noReading(lastReadingAt: date(-(threshold + 1))))

        // Exactly at the threshold is still fresh, the same boundary the
        // default account's reading uses.
        let edge = await entries([row(fetchedAt: -threshold)])
        guard case .reading = try XCTUnwrap(edge.first).state else {
            return XCTFail("a fetch exactly at the threshold is still a reading")
        }
    }

    func testAReadingWithNoLiveWindowFallsBackToNoReading() async throws {
        let expired = #"{"pct": 97.0, "resetsAt": "\#(iso(-1))"}"#
        let result = await entries([
            row(usage: usage(fiveHour: expired, sevenDay: expired), fetchedAt: -60, lastGood: -60)
        ])
        XCTAssertEqual(try XCTUnwrap(result.first).state, .noReading(lastReadingAt: date(-60)))
    }

    func testAStaleReadingWithoutLastGoodUsesItsOwnFetchTimeForTheBoundary() async throws {
        let old = -(24 * 3600.0 + 5)
        let result = await entries([row(fetchedAt: old, lastGood: nil)])
        XCTAssertEqual(try XCTUnwrap(result.first).state, .dimmed(.noRecentReading(lastReadingAt: date(old))))
    }

    // MARK: - Statuses

    // breaks-if: `relogin_required` stops short-circuiting, so the row
    // waits for the 24-hour rule or shows numbers it has.
    func testReloginRequiredIsADimmedLineWhateverElseTheRowCarries() async throws {
        let recent = await entries([row(status: "relogin_required", usage: "null", fetchedAt: nil, lastGood: -60)])
        XCTAssertEqual(try XCTUnwrap(recent.first).state, .dimmed(.reloginRequired))

        let withNumbers = await entries([row(status: "relogin_required")])
        XCTAssertEqual(try XCTUnwrap(withNumbers.first).state, .dimmed(.reloginRequired))
    }

    // breaks-if: `api_key` stops short-circuiting, so an API-key account
    // waits for 24 hours of "no reading" before it shrinks.
    func testAnApiKeyAccountIsADimmedLineWithoutWaiting() async throws {
        let result = await entries([row(status: "api_key", usage: "null", fetchedAt: nil, lastGood: -60)])
        XCTAssertEqual(try XCTUnwrap(result.first).state, .dimmed(.apiKey))
    }

    // breaks-if: an unknown `usageStatus` makes the parser drop the row or
    // throw instead of deciding by the data the row carries.
    func testAnUnknownUsageStatusIsDecidedByTheData() async throws {
        let live = await entries([row(status: "something_new")])
        guard case .reading = try XCTUnwrap(live.first).state else {
            return XCTFail("a row with live usage is a reading under any status")
        }
        let empty = await entries([row(status: "something_new", usage: "null", fetchedAt: nil, lastGood: -60)])
        XCTAssertEqual(try XCTUnwrap(empty.first).state, .noReading(lastReadingAt: date(-60)))

        let noStatus = await entries([row(status: nil)])
        guard case .reading = try XCTUnwrap(noStatus.first).state else {
            return XCTFail("a missing usageStatus is not an error")
        }
    }

    // MARK: - Malformed rows

    // breaks-if: one bad row aborts the whole list, or a row without a
    // name, a row cswap does not manage, or a row that is not an object is
    // shown.
    func testMalformedRowsAreSkippedAndTheOthersStillShow() async {
        let json = """
        {"schemaVersion": 1, "accounts": [
          "not an object", 42, null, [1, 2],
          {"number": 1, "active": false, "usage": null},
          \(row(number: 2, email: "unmanaged@example.com", managed: false)),
          \(row(number: 3, email: "ok@example.com"))
        ]}
        """
        let result = await provider(StubRunner(json: json)).currentCswapAccounts().entries
        XCTAssertEqual(result.map(\.name), ["ok@example.com"])
    }

    // breaks-if: spend's percentage is read from a key `cswap` does not send,
    // so its own figure is replaced by `used / limit`.
    func testSpendTakesCswapsOwnPercentage() {
        let spend: [String: Any] = ["used": 20.87, "limit": 33.0, "currency": "EUR", "pct": 64.0]

        XCTAssertEqual(CswapAccountParser.spendCredits(spend)?.percentUsed, 64)
    }

    // breaks-if: a row field read with a force-cast or a throwing decode makes one
    // wrong-typed field drop or crash the row instead of falling back to defaults.
    func testRowFieldsOfTheWrongTypeDoNotThrow() async {
        let json = """
        {"schemaVersion": 1, "accounts": [
          {"number": "one", "alias": 7, "email": "a@example.com", "active": "maybe", "disabled": [1],
           "usage": "none", "usageFetchedAt": 12, "lastGoodFetchedAt": {"x": 1}, "usageStatus": 9}
        ]}
        """
        let result = await provider(StubRunner(json: json)).currentCswapAccounts().entries
        XCTAssertEqual(result.map(\.name), ["a@example.com"])
        XCTAssertEqual(result.first?.isDefault, false)
        XCTAssertNil(result.first?.number)
        XCTAssertEqual(result.first?.state, .dimmed(.noRecentReading(lastReadingAt: nil)))
    }

    // MARK: - Usage credits from `spend`

    func testSpendIsConvertedFromMajorUnitsUsingTheCurrencysOwnExponent() async throws {
        let spend = #"{"used": 20.87, "limit": 33.0, "currency": "eur"}"#
        let result = await entries([row(usage: usage(spend: spend))])

        guard case .reading(let snapshot) = try XCTUnwrap(result.first).state else {
            return XCTFail("expected a reading")
        }
        let credits = try XCTUnwrap(snapshot.usageCredits)
        XCTAssertEqual(credits.used, MoneyAmount(amountMinor: 2087, currency: "EUR", exponent: 2))
        XCTAssertEqual(credits.limit, MoneyAmount(amountMinor: 3300, currency: "EUR", exponent: 2))
        XCTAssertEqual(credits.percentUsed, 20.87 / 33 * 100, accuracy: 0.0001)
        XCTAssertFalse(credits.limitReached)
    }

    func testAZeroDecimalCurrencyIsNotDividedBy100() throws {
        let credits = try XCTUnwrap(CswapAccountParser.spendCredits(
            ["used": 3300, "limit": 5000, "currency": "JPY", "percent": 66]))
        XCTAssertEqual(credits.used, MoneyAmount(amountMinor: 3300, currency: "JPY", exponent: 0))
        XCTAssertEqual(credits.percentUsed, 66, "a stated percent is kept as it is")
    }

    func testAReachedLimitIsFlagged() throws {
        let credits = try XCTUnwrap(CswapAccountParser.spendCredits(["used": 33, "limit": 33, "currency": "EUR"]))
        XCTAssertTrue(credits.limitReached)
        XCTAssertEqual(credits.percentUsed, 100)
    }

    // breaks-if: a spend object missing a piece produces a partial or
    // zero-limit credits bar instead of none.
    func testSpendWithAMissingOrUnusablePieceGivesNoCredits() {
        let bad: [Any?] = [
            nil, "x", ["limit": 33, "currency": "EUR"], ["used": 1, "currency": "EUR"],
            ["used": 1, "limit": 33], ["used": 1, "limit": 33, "currency": " "],
            ["used": 1, "limit": 0, "currency": "EUR"], ["used": -1, "limit": 33, "currency": "EUR"],
            ["used": 1, "limit": 33, "currency": "EUR", "enabled": false],
        ]
        for value in bad {
            XCTAssertNil(CswapAccountParser.spendCredits(value), "\(String(describing: value))")
        }
    }

    // breaks-if: the range guard in spendCredits is removed, so `Int(Double)`
    // traps on an amount outside `Int`'s range and crashes the app.
    func testAnAmountTooLargeForIntGivesNoCreditsInsteadOfCrashing() throws {
        XCTAssertNil(CswapAccountParser.spendCredits(["used": 1, "limit": 1e300, "currency": "EUR"]))
        XCTAssertNil(CswapAccountParser.spendCredits(["used": 1e300, "limit": 1e301, "currency": "EUR"]))
        // Below the bound, a large amount still converts.
        let credits = try XCTUnwrap(CswapAccountParser.spendCredits(
            ["used": 1, "limit": 1e15, "currency": "EUR"]))
        XCTAssertEqual(credits.limit.amountMinor, 100_000_000_000_000_000)
    }

    // MARK: - The run behind it

    func testAskedForTheListWithOneRun() async {
        let runner = StubRunner(json: list([row(active: true)]))
        let p = provider(runner)
        _ = try? await p.currentSnapshot()
        _ = await p.currentCswapAccounts()

        XCTAssertEqual(runner.runCount, 1, "the snapshot and the accounts share one run")
        XCTAssertEqual(runner.calls.first?.1, ["list", "--json"])
        XCTAssertEqual(runner.calls.first?.2, CswapQuotaProvider.defaultTimeout)
    }

    // breaks-if: the output memo never expires, so a later poll reads the
    // first run's numbers forever.
    func testALaterPollRunsCswapAgain() async {
        let runner = StubRunner(json: list([row(active: true)]))
        let clock = Clock(now)
        let p = provider(runner, clock: clock)
        _ = await p.currentCswapAccounts()

        clock.advance(CswapQuotaProvider.outputReuseWindow - 0.5)
        _ = await p.currentCswapAccounts()
        XCTAssertEqual(runner.runCount, 1, "still inside the reuse window")

        clock.advance(1)
        _ = await p.currentCswapAccounts()
        XCTAssertEqual(runner.runCount, 2, "past the window")
    }

    // breaks-if: the memo ignores the binary, so a path changed in Settings
    // is answered with the old binary's output.
    func testAnotherBinaryIsNotServedFromTheMemo() async {
        let runner = StubRunner(json: list([row(active: true)]))
        let current = LockedURL(binary)
        let p = CswapQuotaProvider(
            settings: { CswapSettings() }, runner: runner,
            locate: { _ in current.value }, now: { self.now })
        _ = await p.currentCswapAccounts()
        current.value = URL(fileURLWithPath: "/opt/other/cswap")
        _ = await p.currentCswapAccounts()

        XCTAssertEqual(runner.runCount, 2)
    }

    // breaks-if: clearCache() leaves the kept run in place, so a manual
    // clear or an account switch inside the reuse window reads old output.
    func testClearingTheCacheDropsTheKeptRun() async throws {
        let runner = StubRunner(json: list([row(active: true)]))
        let p = provider(runner)
        _ = await p.currentCswapAccounts()

        try p.clearCache()
        _ = await p.currentCswapAccounts()
        XCTAssertEqual(runner.runCount, 2, "the clear forces a new run")

        // Clearing twice in a row is harmless.
        try p.clearCache()
        try p.clearCache()
        _ = await p.currentCswapAccounts()
        XCTAssertEqual(runner.runCount, 3)
    }

    /// Throws `CancellationError` on its first run, the way a cancelled poll
    /// ends inside the runner, and answers `json` after that.
    private final class CancelledOnceRunner: CswapProcessRunning, @unchecked Sendable {
        private let lock = NSLock()
        private let json: String
        private var count = 0
        init(json: String) { self.json = json }
        var runCount: Int { lock.withLock { count } }

        func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> CswapProcessOutput {
            let first = lock.withLock { () -> Bool in
                count += 1
                return count == 1
            }
            if first { throw CancellationError() }
            return CswapProcessOutput(exitStatus: 0, standardOutput: Data(json.utf8))
        }
    }

    // breaks-if: runList keeps a CancellationError in the memo, so the poll after a
    // cancelled one is answered from the cancelled run instead of starting cswap.
    func testACancelledRunIsNotKept() async {
        let runner = CancelledOnceRunner(json: list([row(active: true)]))
        let p = CswapQuotaProvider(
            settings: { CswapSettings() }, runner: runner,
            locate: { _ in self.binary }, now: { self.now })

        let cancelled = await p.currentCswapAccounts()
        XCTAssertEqual(cancelled, .unavailable)

        let next = await p.currentCswapAccounts()
        XCTAssertEqual(runner.runCount, 2, "the cancelled run was not reused")
        XCTAssertEqual(next.entries.count, 1)
    }

    private final class LockedURL: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL
        init(_ url: URL) { self.url = url }
        var value: URL {
            get { lock.withLock { url } }
            set { lock.withLock { url = newValue } }
        }
    }

    // breaks-if: a failed run is not kept, so one poll waits out a hung
    // cswap twice (the snapshot, then the accounts).
    func testAFailedRunIsSharedToo() async {
        let runner = StubRunner(.failure(.timedOut(8)))
        let p = provider(runner)
        _ = try? await p.currentSnapshot()
        let accounts = await p.currentCswapAccounts()

        XCTAssertEqual(runner.runCount, 1)
        XCTAssertEqual(accounts, .unavailable)
    }

    // MARK: - Failures leave the single-account view

    // breaks-if: `currentCswapAccounts()` surfaces a failed run as entries (or
    // crashes) instead of an empty reading.
    func testEveryFailureOfTheRunIsAnEmptyReading() async {
        let ok = list([row(active: true)])
        let cases: [(String, StubRunner)] = [
            ("launch failure", StubRunner(.failure(.launchFailed("bad interpreter")))),
            ("timeout", StubRunner(.failure(.timedOut(8)))),
            ("killed by signal", StubRunner(.failure(.killedBySignal(9)))),
            ("non-zero exit", StubRunner(json: ok, exitStatus: 2)),
            ("empty output", StubRunner(json: "")),
            ("not json", StubRunner(json: "Traceback (most recent call last):")),
            ("not an object", StubRunner(json: "[1, 2]")),
            ("another schemaVersion", StubRunner(json: ok.replacingOccurrences(of: #""schemaVersion": 1"#, with: #""schemaVersion": 2"#))),
            ("missing schemaVersion", StubRunner(json: #"{"accounts": []}"#)),
            ("error envelope", StubRunner(json: #"{"schemaVersion": 1, "error": {"message": "boom"}}"#, exitStatus: 1)),
            ("no accounts list", StubRunner(json: #"{"schemaVersion": 1}"#)),
            ("empty accounts", StubRunner(json: list([]))),
        ]
        for (name, runner) in cases {
            let reading = await provider(runner).currentCswapAccounts()
            XCTAssertEqual(reading, .unavailable, name)
            XCTAssertNil(reading.defaultEntry, name)
        }
    }

    // breaks-if: the binary lookup is skipped for the accounts call, so a
    // machine without cswap (or with it turned off) starts a process.
    func testMissingOrTurnedOffCswapRunsNothing() async {
        let missingRunner = StubRunner(json: list([row(active: true)]))
        let missing = await provider(missingRunner, located: .some(nil)).currentCswapAccounts()
        XCTAssertEqual(missing, .unavailable)
        XCTAssertEqual(missingRunner.runCount, 0)

        let offRunner = StubRunner(json: list([row(active: true)]))
        let off = await provider(offRunner, settings: CswapSettings(enabled: false)).currentCswapAccounts()
        XCTAssertEqual(off, .unavailable)
        XCTAssertEqual(offRunner.runCount, 0)
    }

    // MARK: - Through the composing provider

    private struct StubQuotaProvider: QuotaProviding {
        let reading: CswapAccountsReading
        func currentSnapshot() async throws -> QuotaSnapshot { throw ClaudeStatsError.noQuotaSourceAvailable }
        func clearCache() throws {}
        func currentCswapAccounts() async -> CswapAccountsReading { reading }
    }

    func testFreshestForwardsTheCswapSourcesAccountsAndNothingElse() async {
        let reading = CswapAccountsReading(entries: [
            CswapAccountEntry(id: "1", number: 1, name: "work", isDefault: true,
                              state: .dimmed(.apiKey))
        ])
        let with = FreshestQuotaProvider(
            cswap: StubQuotaProvider(reading: reading),
            statusline: StubQuotaProvider(reading: CswapAccountsReading(entries: [
                CswapAccountEntry(id: "x", number: 9, name: "passive", isDefault: false, state: .dimmed(.apiKey))
            ])),
            cachedState: StubQuotaProvider(reading: .unavailable))
        let forwarded = await with.currentCswapAccounts()
        XCTAssertEqual(forwarded, reading)

        let without = FreshestQuotaProvider(
            statusline: StubQuotaProvider(reading: reading), cachedState: StubQuotaProvider(reading: reading))
        let none = await without.currentCswapAccounts()
        XCTAssertEqual(none, .unavailable)
    }
}
