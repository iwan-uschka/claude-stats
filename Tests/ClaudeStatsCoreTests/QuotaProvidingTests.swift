import XCTest
@testable import ClaudeStatsCore

final class QuotaProvidingTests: XCTestCase {
    private func staleSnapshot(_ confidence: QuotaConfidence) -> QuotaSnapshot {
        QuotaSnapshot(
            fiveHour: nil,
            sevenDay: nil,
            confidence: confidence,
            capturedAt: Date(timeIntervalSince1970: 1_787_935_500)
        )
    }

    func testStaleQuotaSourceErrorDescriptionIncludesAge() {
        let error = ClaudeStatsError.staleQuotaSource(snapshot: staleSnapshot(.official), age: 601)
        XCTAssertEqual(error.errorDescription, "Quota data is stale (hasn't reported in \(DisplayFormat.duration(601))). Open a terminal running Claude Code to refresh it.")
    }

    /// The statusline hook's "open a terminal" advice is wrong for the other
    /// source: Claude Code rewrites its own usage cache on a schedule of its
    /// own, which no terminal of ours prods.
    func testStaleQuotaSourceErrorDescriptionForCachedOfficialDoesNotBlameTheTerminal() {
        let error = ClaudeStatsError.staleQuotaSource(snapshot: staleSnapshot(.cachedOfficial), age: 601)
        XCTAssertEqual(error.errorDescription, "Quota data is stale (hasn't reported in \(DisplayFormat.duration(601))). Claude Code hasn't refreshed its own usage cache yet — this isn't triggered by having a terminal open, and can take a while.")
    }

    /// Neither a terminal nor Claude Code's cache refreshes cswap's reading;
    /// the advice points at cswap itself.
    func testStaleQuotaSourceErrorDescriptionForCswapPointsAtCswap() {
        let error = ClaudeStatsError.staleQuotaSource(snapshot: staleSnapshot(.cswap), age: 601)
        XCTAssertEqual(error.errorDescription, "Quota data is stale (cswap last fetched usage \(DisplayFormat.duration(601)) ago). Run `cswap status` in a terminal to see why it can't refresh.")
    }

    /// `currentUsageCredits()`'s default implementation just reads the
    /// snapshot's credits fields off ``QuotaProviding/currentSnapshot()`` — the
    /// path every conformer without its own staleness gate to bypass takes.
    func testDefaultCurrentUsageCreditsReadsOffSnapshot() async throws {
        let snapshot = MockQuotaProvider.sampleSnapshotWithUsageCredits()
        let provider = MockQuotaProvider(snapshot: snapshot)

        let reading = try await provider.currentUsageCredits()

        XCTAssertEqual(reading.credits, snapshot.usageCredits)
        XCTAssertEqual(reading.disabledReason, snapshot.usageCreditsDisabledReason)
    }

    /// A source with no view of the state file answers "don't know" — even
    /// when its snapshot is stamped — so it can never trigger `AppModel`'s
    /// automatic cache clear.
    func testDefaultCurrentAccountIsNil() async {
        var snapshot = MockQuotaProvider.sampleSnapshot()
        snapshot.account = MockQuotaProvider.sampleAccount()
        let provider = MockQuotaProvider(snapshot: snapshot)

        let account = await provider.currentAccount()

        XCTAssertNil(account)
    }

    /// A conformer that overrides nothing but the two required members, so
    /// the extension defaults are what answer.
    private struct DefaultsOnlyProvider: QuotaProviding {
        func currentSnapshot() async throws -> QuotaSnapshot { throw ClaudeStatsError.noQuotaSourceAvailable }
        func clearCache() throws {}
    }

    /// A source with no view of other accounts lists none, so the popover
    /// keeps its single-account view.
    // breaks-if: the `currentCswapAccounts()` default in the QuotaProviding
    // extension returns anything other than `.unavailable`.
    func testDefaultCurrentCswapAccountsIsUnavailable() async {
        let reading = await DefaultsOnlyProvider().currentCswapAccounts()
        XCTAssertEqual(reading, .unavailable)
        XCTAssertTrue(reading.entries.isEmpty)
    }

    /// ``MockQuotaProvider/error`` is the seam the app's own error-path tests
    /// lean on to exercise a failing quota source — nothing proved the mock
    /// itself actually honours it, or that it takes priority over a snapshot
    /// that's also set.
    // breaks-if: the `if let error = box.error { throw error }` guard in
    // `MockQuotaProvider.currentSnapshot()` is removed, or moved after the
    // snapshot check.
    func testErrorPropertyMakesCurrentSnapshotThrowInsteadOfReturningTheSnapshot() async {
        var provider = MockQuotaProvider(snapshot: MockQuotaProvider.sampleSnapshot())
        provider.error = .unexpectedQuotaResponse("boom")

        await assertThrows(.unexpectedQuotaResponse("boom")) {
            try await provider.currentSnapshot()
        }
    }
}
