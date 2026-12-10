import XCTest
@testable import ClaudeStatsCore

final class CswapQuotaProviderTests: XCTestCase {
    // MARK: - Fixtures

    /// Answers every run with a scripted result and records what was run.
    private final class StubRunner: CswapProcessRunning, @unchecked Sendable {
        let result: Result<CswapProcessOutput, CswapProcessError>
        private(set) var calls: [(URL, [String], TimeInterval)] = []

        init(_ result: Result<CswapProcessOutput, CswapProcessError>) {
            self.result = result
        }

        convenience init(json: String, exitStatus: Int32 = 0) {
            self.init(.success(CswapProcessOutput(exitStatus: exitStatus, standardOutput: Data(json.utf8))))
        }

        func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> CswapProcessOutput {
            calls.append((executable, arguments, timeout))
            return try result.get()
        }
    }

    private struct StubActiveAccount: ActiveAccountProviding {
        let account: QuotaAccount?
        func readActiveAccount() -> ActiveAccountReading { ActiveAccountReading(account: account) }
    }

    /// 2026-12-10T13:00:00Z, a little after the sample's fetch.
    private let now = Date(timeIntervalSince1970: 1_796_907_600)
    private let binary = URL(fileURLWithPath: "/opt/test/cswap")

    /// The real `cswap list --json` shape, trimmed, with the fields a test
    /// varies spliced in as raw JSON.
    private func payload(
        fiveHour: String = #"{"pct": 23.0, "resetsAt": "2026-12-10T15:40:00.258392+00:00", "countdown": "2h 40m"}"#,
        sevenDay: String = #"{"pct": 88.0, "resetsAt": "2026-12-11T23:00:00.258412+00:00", "expectedPct": 79.5}"#,
        scoped: String = #"[{"pct": 0.0, "resetsAt": "2026-12-11T23:00:00+00:00", "name": "Fable"}]"#,
        fetchedAt: String = #""2026-12-10T12:58:28Z""#,
        email: String = #""a@example.com""#,
        managed: String? = nil,
        otherRows: String = ""
    ) -> String {
        """
        {"schemaVersion": 1, "futureField": {"x": 1},
         "accounts": [{"number": 1, "active": true, "disabled": false,
           "email": \(email), "organizationName": "Example GmbH",
           "organizationUuid": "3b5960bf-0000", "isOrganization": true, \(managed.map { "\"managed\": \($0), " } ?? "")
           "usageStatus": "ok",
           "usage": {"fiveHour": \(fiveHour), "sevenDay": \(sevenDay), "scoped": \(scoped)},
           "usageFetchedAt": \(fetchedAt), "usageAgeSeconds": 89.9}\(otherRows)],
         "totalManagedAccounts": 2}
        """
    }

    private func provider(
        _ runner: StubRunner,
        settings: CswapSettings = CswapSettings(),
        located: URL?? = .none,
        stateAccount: QuotaAccount? = nil
    ) -> CswapQuotaProvider {
        let binary = located ?? binary
        return CswapQuotaProvider(
            settings: { settings },
            runner: runner,
            activeAccount: StubActiveAccount(account: stateAccount),
            locate: { $0.enabled ? binary : nil },
            now: { [now] in now }
        )
    }

    private func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)!
    }

    // MARK: - The happy path

    func testReadsBothWindowsScopedRowsAndFetchTime() async throws {
        let runner = StubRunner(json: payload())
        let snapshot = try await provider(runner).currentSnapshot()

        XCTAssertEqual(snapshot.confidence, .cswap)
        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
        XCTAssertEqual(snapshot.sevenDay?.percentUsed, 88)
        XCTAssertEqual(snapshot.capturedAt, date("2026-12-10T12:58:28Z"))
        XCTAssertEqual(snapshot.scopedWeekly.map(\.label), ["Fable"])
        XCTAssertEqual(snapshot.scopedWeekly.first?.resetsAt, date("2026-12-11T23:00:00Z"))
        XCTAssertNil(snapshot.usageCredits, "credits come from the backfill, never from cswap")
        XCTAssertEqual(runner.calls.first?.0, binary)
        XCTAssertEqual(runner.calls.first?.1, ["list", "--json"])
        XCTAssertEqual(runner.calls.first?.2, CswapQuotaProvider.defaultTimeout)
    }

    /// `resetsAt` arrives with microseconds and `+00:00`, the scoped one with
    /// whole seconds, `usageFetchedAt` with `Z`. All three must land on the
    /// exact instant, or the expiry check below compares against the wrong time.
    func testParsesMicrosecondOffsetAndZuluTimestamps() async throws {
        let snapshot = try await provider(StubRunner(json: payload())).currentSnapshot()

        let fiveHourReset = try XCTUnwrap(snapshot.fiveHour?.resetsAt)
        XCTAssertEqual(fiveHourReset.timeIntervalSince1970, date("2026-12-10T15:40:00Z").timeIntervalSince1970 + 0.258, accuracy: 0.001)
        XCTAssertEqual(snapshot.scopedWeekly.first?.resetsAt, date("2026-12-11T23:00:00Z"))
        XCTAssertEqual(snapshot.capturedAt, date("2026-12-10T12:58:28Z"))
    }

    func testAWindowWithoutResetsAtIsKeptWithNoReset() async throws {
        // Seen on an idle account: `"fiveHour": {"pct": 0.0}`.
        let snapshot = try await provider(StubRunner(json: payload(fiveHour: #"{"pct": 0.0}"#))).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour, QuotaWindow(percentUsed: 0, resetsAt: nil))
    }

    /// An additive change to cswap's schema must not change the read: unknown
    /// keys at the usage, window and scoped-row level yield the same snapshot
    /// as the plain fixture. (The root and the account-row levels already
    /// carry unknown keys in every fixture.)
    func testUnknownFieldsAreIgnored() async throws {
        let fiveHour = #"{"pct": 23.0, "resetsAt": "2026-12-10T15:40:00.258392+00:00", "newKey": [1, 2], "nested": {"a": null}}"#
        let scoped = #"[{"pct": 0.0, "resetsAt": "2026-12-11T23:00:00+00:00", "name": "Fable", "newKey": "x"}]"#
        let json = payload(fiveHour: fiveHour, scoped: scoped)
            .replacingOccurrences(of: #""usage": {"#, with: #""usage": {"newUsageKey": {"b": 1}, "#)
        XCTAssertTrue(json.contains("newUsageKey"), "precondition: the usage-level key was spliced in")

        let withUnknowns = try await provider(StubRunner(json: json)).currentSnapshot()
        let plain = try await provider(StubRunner(json: payload())).currentSnapshot()
        XCTAssertEqual(withUnknowns, plain)
        XCTAssertEqual(withUnknowns.fiveHour?.percentUsed, 23)
        XCTAssertEqual(withUnknowns.sevenDay?.percentUsed, 88)
        XCTAssertEqual(withUnknowns.scopedWeekly.map(\.label), ["Fable"])
    }

    func testScopedRowsAreSortedDeduplicatedAndNeedANameAndPercentage() async throws {
        let scoped = """
        [{"pct": 5, "name": "Sonnet"}, {"pct": 40, "name": "Fable"}, {"pct": 1, "name": "fable"},
         {"pct": 3}, {"name": "Opus"}, {"pct": 2, "name": "  "}]
        """
        let snapshot = try await provider(StubRunner(json: payload(scoped: scoped))).currentSnapshot()

        XCTAssertEqual(snapshot.scopedWeekly.map(\.label), ["Fable", "Sonnet"])
        XCTAssertEqual(snapshot.scopedWeekly.first?.percentUsed, 40)
    }

    // breaks-if: the `percentKeys` / `resetKeys` fallback in
    // `CswapQuotaProvider.window` is removed, so only `pct` is read.
    func testWindowAcceptsTheOtherReadersKeySpellings() async throws {
        let alt = #"{"utilization": 12.0, "resets_at": "2026-12-10T15:40:00Z"}"#
        let snapshot = try await provider(StubRunner(json: payload(fiveHour: alt))).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour, QuotaWindow(percentUsed: 12, resetsAt: date("2026-12-10T15:40:00Z")))
    }

    /// Scoped rows are not filtered for expiry, the same as the
    /// `weekly_scoped` reader's.
    func testAnExpiredScopedRowIsKept() async throws {
        let scoped = #"[{"pct": 9.0, "resetsAt": "2026-12-01T00:00:00Z", "name": "Fable"}]"#
        let snapshot = try await provider(StubRunner(json: payload(scoped: scoped))).currentSnapshot()

        XCTAssertEqual(snapshot.scopedWeekly.map(\.label), ["Fable"])
        XCTAssertEqual(snapshot.scopedWeekly.first?.percentUsed, 9)
    }

    func testMissingScopedListMeansNoRows() async throws {
        let snapshot = try await provider(StubRunner(json: payload(scoped: "null"))).currentSnapshot()
        XCTAssertEqual(snapshot.scopedWeekly, [])
    }

    // MARK: - Expiry and staleness

    // breaks-if: the `isLive(asOf:)` filter on the five-hour window is dropped.
    func testAnExpiredWindowIsDroppedNotShown() async throws {
        let expired = #"{"pct": 97.0, "resetsAt": "2026-12-10T12:59:59.999999+00:00"}"#
        let snapshot = try await provider(StubRunner(json: payload(fiveHour: expired))).currentSnapshot()

        XCTAssertNil(snapshot.fiveHour)
        XCTAssertEqual(snapshot.sevenDay?.percentUsed, 88)
    }

    // breaks-if: the `isLive(asOf:)` filter on the seven-day window is dropped.
    func testAnExpiredSevenDayWindowIsDroppedNotShown() async throws {
        let expired = #"{"pct": 97.0, "resetsAt": "2026-12-10T12:59:59.999999+00:00"}"#
        let snapshot = try await provider(StubRunner(json: payload(sevenDay: expired))).currentSnapshot()

        XCTAssertNil(snapshot.sevenDay)
        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
    }

    /// A reset exactly at `now` is still live, the shared rule's boundary.
    func testAWindowResettingExactlyNowIsStillLive() async throws {
        let boundary = #"{"pct": 50.0, "resetsAt": "2026-12-10T13:00:00Z"}"#
        let snapshot = try await provider(StubRunner(json: payload(fiveHour: boundary))).currentSnapshot()
        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 50)
    }

    // breaks-if: the "at least one window" guard is removed, so an all-expired
    // reading would win as an empty snapshot instead of falling back.
    func testBothWindowsExpiredOrMissingIsNoSource() async {
        let expired = #"{"pct": 1.0, "resetsAt": "2026-12-01T00:00:00Z"}"#
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(StubRunner(json: self.payload(fiveHour: expired, sevenDay: "null"))).currentSnapshot()
        }
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(StubRunner(json: self.payload(fiveHour: "{}", sevenDay: #"{"resetsAt": "2026-12-11T23:00:00Z"}"#))).currentSnapshot()
        }
    }

    // breaks-if: the staleness check in `currentSnapshot()` is removed.
    func testAFetchOlderThanTheThresholdIsStale() async {
        // 10 minutes and 1 second before `now`.
        let old = #""2026-12-10T12:49:59Z""#
        let snapshot = await assertThrowsStale(age: 601) {
            try await self.provider(StubRunner(json: self.payload(fetchedAt: old))).currentSnapshot()
        }
        XCTAssertEqual(snapshot?.confidence, .cswap)
    }

    func testAFetchExactlyAtTheThresholdIsNotStale() async throws {
        let edge = #""2026-12-10T12:50:00Z""#
        let snapshot = try await provider(StubRunner(json: payload(fetchedAt: edge))).currentSnapshot()
        XCTAssertEqual(snapshot.age(asOf: now), 600)
    }

    // breaks-if: a missing `usageFetchedAt` falls back to `now()`, dating an
    // unknown-age reading as fresh.
    func testMissingOrUnparseableFetchTimeIsRefused() async {
        for fetchedAt in ["null", #""yesterday""#] {
            let message = await assertThrowsUnexpectedQuotaResponse {
                try await self.provider(StubRunner(json: self.payload(fetchedAt: fetchedAt))).currentSnapshot()
            }
            XCTAssertEqual(message, "cswap list --json has no usageFetchedAt")
        }
    }

    // MARK: - Failures fall back

    // breaks-if: `locate` returning nil is treated as anything but "no source"
    // (the lowest-ranked error, so a machine without cswap reports what it
    // did before).
    func testMissingBinaryIsNoSourceAndRunsNothing() async {
        let runner = StubRunner(json: payload())
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(runner, located: .some(nil)).currentSnapshot()
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    // breaks-if: the `enabled` setting is not passed through to `locate`.
    func testTurnedOffInSettingsRunsNothing() async {
        let runner = StubRunner(json: payload())
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(runner, settings: CswapSettings(enabled: false)).currentSnapshot()
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    // breaks-if: the exit-status guard is removed, so a failed run's partial
    // stdout could be parsed as a reading.
    func testNonZeroExitIsUnexpected() async {
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: self.payload(), exitStatus: 2)).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap list --json exited with status 2")
    }

    // breaks-if: the `catch CswapProcessError.timedOut` branch in
    // `currentSnapshot()` is removed or stops naming the limit.
    func testTimeoutIsUnexpected() async {
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(.failure(.timedOut(8)))).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap list --json didn't answer within \(DisplayFormat.duration(8))")
    }

    // breaks-if: the `catch CswapProcessError.launchFailed` branch in
    // `currentSnapshot()` is removed or drops the reason.
    func testLaunchFailureIsUnexpected() async {
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(.failure(.launchFailed("bad interpreter")))).currentSnapshot()
        }
        XCTAssertEqual(message, "couldn't launch cswap: bad interpreter")
    }

    // breaks-if: the `catch CswapProcessError.killedBySignal` branch in
    // `currentSnapshot()` is removed or drops the signal number.
    func testDeathBySignalIsUnexpected() async {
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(.failure(.killedBySignal(9)))).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap was killed by signal 9")
    }

    // breaks-if: the JSON-object guard is dropped, so unparseable or
    // non-object output reaches the schemaVersion check with another message.
    func testGarbageOutputIsUnexpected() async {
        for garbage in ["", "Traceback (most recent call last):", "[1, 2]", "{\"schemaVersion\": 1"] {
            let message = await assertThrowsUnexpectedQuotaResponse {
                try await self.provider(StubRunner(json: garbage)).currentSnapshot()
            }
            XCTAssertEqual(message, "cswap list --json didn't return a JSON object", "input: \(garbage)")
        }
    }

    // breaks-if: the error envelope check is dropped or moved after the exit
    // status guard (the message would then be the generic exit-status one).
    func testErrorEnvelopeIsUnexpectedWithItsMessage() async {
        let envelope = #"{"schemaVersion": 1, "error": {"type": "ClaudeSwitchError", "message": "No accounts managed"}}"#
        for exitStatus: Int32 in [0, 1] {
            let message = await assertThrowsUnexpectedQuotaResponse {
                try await self.provider(StubRunner(json: envelope, exitStatus: exitStatus)).currentSnapshot()
            }
            XCTAssertEqual(message, "cswap reported an error: No accounts managed")
        }
    }

    // breaks-if: an empty `message` is passed through instead of falling
    // back to the envelope's `type`.
    func testErrorEnvelopeWithoutMessageNamesItsType() async {
        let envelope = #"{"schemaVersion": 1, "error": {"type": "ClaudeSwitchError", "message": ""}}"#
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: envelope, exitStatus: 1)).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap reported an error: ClaudeSwitchError")
    }

    // breaks-if: the "no message" fallback is removed from the error
    // envelope branch, or an empty envelope stops counting as an error.
    func testErrorEnvelopeWithNeitherMessageNorTypeSaysNoMessage() async {
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: #"{"schemaVersion": 1, "error": {}}"#, exitStatus: 1)).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap reported an error: no message")
    }

    // breaks-if: the schemaVersion check is dropped, so a breaking v2 shape
    // would be read as v1.
    func testUnsupportedOrMissingSchemaVersionIsRefused() async {
        let v2 = payload().replacingOccurrences(of: #""schemaVersion": 1"#, with: #""schemaVersion": 2"#)
        let none = payload().replacingOccurrences(of: #""schemaVersion": 1,"#, with: "")
        let v2Message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: v2)).currentSnapshot()
        }
        XCTAssertEqual(v2Message, "cswap list --json has unsupported schemaVersion 2")
        let noneMessage = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: none)).currentSnapshot()
        }
        XCTAssertEqual(noneMessage, "cswap list --json has unsupported schemaVersion (missing)")
    }

    // breaks-if: a list with no row marked active (or an empty list) is
    // reported as an unexpected response instead of the lowest-ranked "no
    // source".
    func testNoActiveAccountIsNoSource() async {
        let inactive = #"{"schemaVersion": 1, "accounts": [{"email": "a@example.com", "active": false, "usage": null}]}"#
        let notObject = #"{"schemaVersion": 1, "accounts": ["x", 3, null]}"#
        for json in [#"{"schemaVersion": 1, "accounts": []}"#, inactive, notObject] {
            await assertThrows(.noQuotaSourceAvailable) {
                try await self.provider(StubRunner(json: json)).currentSnapshot()
            }
        }
    }

    // breaks-if: the "accounts is a list" guard is dropped, so output that
    // lacks one is read as an empty list ("no source") instead of being
    // reported.
    func testMissingAccountsListIsUnexpected() async {
        for json in [#"{"schemaVersion": 1}"#, #"{"schemaVersion": 1, "accounts": null}"#,
                     #"{"schemaVersion": 1, "accounts": {"a": 1}}"#,
                     #"{"schemaVersion": 1, "active": {"email": "a@example.com", "managed": true}}"#] {
            let message = await assertThrowsUnexpectedQuotaResponse {
                try await self.provider(StubRunner(json: json)).currentSnapshot()
            }
            XCTAssertEqual(message, "cswap list --json has no accounts list", json)
        }
    }

    // breaks-if: the active row is taken as the first row instead of the one
    // marked `active: true`, so the default account's bars show another
    // account's numbers, for example after `cswap switch`.
    func testTheActiveRowIsTheOneMarkedActiveNotTheFirst() async throws {
        let first = #"{"number": 0, "active": false, "email": "first@example.com", "usage": {"fiveHour": {"pct": 99.0}}, "usageFetchedAt": "2026-12-10T12:58:28Z"}"#
        let json = payload(otherRows: "").replacingOccurrences(of: #""accounts": ["#, with: #""accounts": [\#(first), "#)
        let snapshot = try await provider(StubRunner(json: json)).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
        XCTAssertEqual(snapshot.account?.email, "a@example.com")
    }

    // breaks-if: the compactMap over QuotaJSON.object is replaced by a force
    // cast, so a malformed row ahead of the active one crashes or hides it.
    func testMalformedRowsBeforeTheActiveOneAreSkipped() async throws {
        let json = payload().replacingOccurrences(of: #""accounts": ["#, with: #""accounts": [1, null, "x", "#)
        let snapshot = try await provider(StubRunner(json: json)).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
        XCTAssertEqual(snapshot.account?.email, "a@example.com")
    }

    // breaks-if: the active row is taken with `last(where:)`, so output that
    // marks two rows active shows the later one.
    func testTheFirstOfTwoActiveRowsWins() async throws {
        let second = #", {"number": 2, "active": true, "email": "second@example.com", "usage": {"fiveHour": {"pct": 99.0}}, "usageFetchedAt": "2026-12-10T12:58:28Z"}"#
        let snapshot = try await provider(StubRunner(json: payload(otherRows: second))).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
        XCTAssertEqual(snapshot.account?.email, "a@example.com")
    }

    // breaks-if: the guard goes back to requiring `managed: true`, which real
    // `cswap list` rows never carry, so the default account's reading is
    // always thrown away.
    func testARowWithoutManagedIsServed() async throws {
        // The keys of a real row, from `cswap` 0.26.0.
        let json = #"{"schemaVersion": 1, "activeAccountNumber": 2, "accounts": [{"number": 2, "email": "a@example.com", "organizationName": "Example GmbH", "organizationUuid": "3b5960bf-0000", "isOrganization": true, "active": true, "usageStatus": "ok", "usage": {"fiveHour": {"pct": 77.0, "resetsAt": "2026-12-10T15:40:00+00:00"}}, "usageFetchedAt": "2026-12-10T12:58:28Z", "usageAgeSeconds": 92.0}]}"#
        let snapshot = try await provider(StubRunner(json: json)).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 77)
        XCTAssertEqual(snapshot.confidence, .cswap)
    }

    // breaks-if: only an absent `managed` is accepted, so a row that says
    // `true` or `null` is refused.
    func testAManagedValueOtherThanFalseIsServed() async throws {
        for value in ["true", "null"] {
            let snapshot = try await provider(StubRunner(json: payload(managed: value))).currentSnapshot()

            XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23, value)
        }
    }

    // breaks-if: the `managed != false` guard is dropped, so a usage object
    // beside an unmanaged login would be served.
    func testUnmanagedActiveAccountIsNoSource() async {
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(StubRunner(json: self.payload(managed: "false"))).currentSnapshot()
        }
        // A bare row, with nothing to read but the flag.
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(StubRunner(json: #"{"schemaVersion": 1, "accounts": [{"email": "x@example.com", "managed": false, "active": true}]}"#)).currentSnapshot()
        }
    }

    // breaks-if: every null-usage status is treated as actionable, so
    // `unavailable` surfaces as an error instead of "no source".
    func testNullUsageIsNoSourceWhenNothingCanBeDone() async {
        let json = #"{"schemaVersion": 1, "accounts": [{"email": "a@example.com", "active": true, "usageStatus": "unavailable", "usage": null}]}"#
        await assertThrows(.noQuotaSourceAvailable) {
            try await self.provider(StubRunner(json: json)).currentSnapshot()
        }
    }

    // breaks-if: the `actionableUsageStatuses` check is dropped, so
    // token_expired collapses to "no source".
    func testNullUsageWithAnActionableStatusSaysSo() async {
        let json = #"{"schemaVersion": 1, "accounts": [{"email": "a@example.com", "active": true, "usageStatus": "token_expired", "usage": null}]}"#
        let message = await assertThrowsUnexpectedQuotaResponse {
            try await self.provider(StubRunner(json: json)).currentSnapshot()
        }
        XCTAssertEqual(message, "cswap reports usage status token_expired")
    }

    // breaks-if: a status is dropped from `actionableUsageStatuses`, so that
    // status collapses to "no source" instead of naming itself.
    func testEveryActionableStatusSaysSo() async {
        for status in ["token_expired", "relogin_required", "keychain_unavailable", "foreign_credential"] {
            let json = #"{"schemaVersion": 1, "accounts": [{"email": "a@example.com", "active": true, "usageStatus": "\#(status)", "usage": null}]}"#
            let message = await assertThrowsUnexpectedQuotaResponse {
                try await self.provider(StubRunner(json: json)).currentSnapshot()
            }
            XCTAssertEqual(message, "cswap reports usage status \(status)", status)
        }
    }

    // breaks-if: a non-object `error` value is treated as an error envelope,
    // so a payload that is otherwise fine stops producing a reading.
    func testANonObjectErrorFieldIsNotAnEnvelope() async throws {
        let json = payload().replacingOccurrences(
            of: #""futureField""#, with: #""error": "boom", "futureField""#)
        let snapshot = try await provider(StubRunner(json: json)).currentSnapshot()

        XCTAssertEqual(snapshot.fiveHour?.percentUsed, 23)
    }

    // breaks-if: `scopedLimits` stops reading the `resetKeys` fallback, so a
    // snake_case `resets_at` on a scoped row is lost.
    func testScopedRowAcceptsTheSnakeCaseResetKey() async throws {
        let scoped = #"[{"pct": 5.0, "resets_at": "2026-12-11T23:00:00Z", "name": "Fable"}]"#
        let snapshot = try await provider(StubRunner(json: payload(scoped: scoped))).currentSnapshot()

        XCTAssertEqual(snapshot.scopedWeekly.first?.resetsAt, date("2026-12-11T23:00:00Z"))
    }

    // MARK: - Account

    private let stateAccount = QuotaAccount(
        uuid: "acct-uuid-1", email: "A@Example.com", organizationName: "Example GmbH",
        organizationUuid: "3b5960bf-0000")

    func testMatchingEmailTakesTheStateFileAccount() async throws {
        let snapshot = try await provider(StubRunner(json: payload()), stateAccount: stateAccount).currentSnapshot()
        XCTAssertEqual(snapshot.account, stateAccount)
    }

    // breaks-if: the organisation uuid decides even when both sides have an
    // email; two logins in one organisation would then share an identity.
    func testDifferentEmailInTheSameOrganisationKeepsCswapsAccount() async throws {
        let other = QuotaAccount(uuid: "acct-uuid-2", email: "b@example.com", organizationUuid: "3b5960bf-0000")
        let snapshot = try await provider(StubRunner(json: payload()), stateAccount: other).currentSnapshot()

        XCTAssertEqual(snapshot.account?.uuid, "cswap:a@example.com")
        XCTAssertEqual(snapshot.account?.displayName, "a@example.com")
        XCTAssertEqual(snapshot.account?.organizationName, "Example GmbH")
    }

    func testOrganisationUuidDecidesWhenAnEmailIsMissing() async throws {
        let noEmail = QuotaAccount(uuid: "acct-uuid-3", organizationUuid: "3b5960bf-0000")
        let snapshot = try await provider(StubRunner(json: payload()), stateAccount: noEmail).currentSnapshot()
        XCTAssertEqual(snapshot.account, noEmail)
    }

    func testNoStateAccountKeepsCswapsAccount() async throws {
        let snapshot = try await provider(StubRunner(json: payload())).currentSnapshot()
        XCTAssertEqual(snapshot.account?.uuid, "cswap:a@example.com")
    }

    func testNoEmailFallsBackToTheOrganisationUuid() async throws {
        let snapshot = try await provider(StubRunner(json: payload(email: #""  ""#))).currentSnapshot()
        XCTAssertEqual(snapshot.account?.uuid, "cswap:3b5960bf-0000")
        XCTAssertNil(snapshot.account?.email)
    }

    func testNothingToNameTheAccountByLeavesItUnknown() {
        XCTAssertNil(CswapQuotaProvider.account(["organizationName": "Only A Name"], stateAccount: nil))
    }

    func testClearCacheDoesNotThrow() throws {
        try provider(StubRunner(json: payload())).clearCache()
    }
}
