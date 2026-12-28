import AppKit
import ClaudeStatsCore
import SwiftUI
import XCTest

@testable import ClaudeStats

/// The popover's other-accounts state: how a poll fills `cswapAccounts`, which
/// layout that gives, and the size the hosting view asks the popover for.
@MainActor
final class AppModelAccountsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_907_600)

    private func makeModel(_ provider: any QuotaProviding, name: String = #function) throws -> AppModel {
        let suite = "com.creativytool.claude-stats.tests.accounts.\(name)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return AppModel(
            quotaProvider: provider,
            usageStore: MockUsageStore(),
            promoNoticeProvider: MockPromoNoticeProvider(notices: []),
            defaults: defaults
        )
    }

    private func entry(
        _ number: Int, name: String, isDefault: Bool = false, state: CswapAccountEntry.State? = nil
    ) -> CswapAccountEntry {
        CswapAccountEntry(
            id: "\(number)-\(name)", number: number, name: name, isDefault: isDefault,
            state: state ?? .reading(MockQuotaProvider.sampleOtherAccountSnapshot(now: now)))
    }

    func testAPollFillsTheAccountsAndTheLayoutGoesTwoColumn() async throws {
        let provider = MockQuotaProvider(accounts: MockQuotaProvider.sampleTwoAccounts(now: now))
        let model = try makeModel(provider)
        XCTAssertFalse(model.accountsLayout.isTwoColumn)

        await model.refresh(force: true)?.value

        XCTAssertEqual(model.cswapAccounts.entries.count, 2)
        XCTAssertTrue(model.accountsLayout.isTwoColumn)
    }

    // breaks-if: a poll whose cswap run failed leaves the previous poll's
    // accounts on screen, so a vanished cswap still shows stale account blocks.
    func testAFailedCswapRunReturnsToTheSingleAccountView() async throws {
        var provider = MockQuotaProvider(accounts: MockQuotaProvider.sampleTwoAccounts(now: now))
        let model = try makeModel(provider)
        await model.refresh(force: true)?.value
        XCTAssertTrue(model.accountsLayout.isTwoColumn)

        provider.accounts = .unavailable
        await model.refresh(force: true)?.value

        XCTAssertEqual(model.cswapAccounts, .unavailable)
        XCTAssertFalse(model.accountsLayout.isTwoColumn)
        XCTAssertEqual(model.accountsLayout.blocks, [.defaultAccount])
    }

    func testTheSectionTitleAndDefaultFollowACswapSwitch() async throws {
        var provider = MockQuotaProvider(accounts: CswapAccountsReading(entries: [
            entry(1, name: "me", isDefault: true), entry(2, name: "work"),
        ]))
        let model = try makeModel(provider)
        await model.refresh(force: true)?.value
        XCTAssertEqual(model.quotaSectionTitle, "me")

        provider.accounts = CswapAccountsReading(entries: [
            entry(1, name: "me"), entry(2, name: "work", isDefault: true),
        ])
        await model.refresh(force: true)?.value

        XCTAssertEqual(model.quotaSectionTitle, "work")
        XCTAssertEqual(model.cswapAccounts.defaultEntry?.name, "work")
    }

    func testAnUnmanagedDefaultLoginGetsItsOwnFirstBlock() async throws {
        let provider = MockQuotaProvider(accounts: CswapAccountsReading(entries: [
            entry(1, name: "a"), entry(2, name: "b"),
        ]))
        let model = try makeModel(provider)

        await model.refresh(force: true)?.value

        XCTAssertEqual(model.accountsLayout.blocks.first, .defaultAccount)
        XCTAssertEqual(model.accountsLayout.blocks.count, 3)
    }

    func testOneFullBlockPlusDimmedLinesStaysSingleColumn() async throws {
        let provider = MockQuotaProvider(accounts: CswapAccountsReading(entries: [
            entry(1, name: "me", isDefault: true),
            entry(2, name: "key", state: .dimmed(.apiKey)),
            entry(3, name: "old", state: .dimmed(.reloginRequired)),
        ]))
        let model = try makeModel(provider)

        await model.refresh(force: true)?.value

        XCTAssertFalse(model.accountsLayout.isTwoColumn)
        XCTAssertEqual(model.accountsLayout.dimmedLines.count, 2)
    }

    /// Polls `condition` for up to 2 s, then fails, so a poll that never
    /// reaches the held read fails the test instead of hanging the suite.
    private func waitUntil(_ message: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        _ = try XCTUnwrap(nil as Void?, message)
    }

    /// Answers the accounts read only once released, so a test can cancel the
    /// poll while it is suspended there.
    private actor HeldAccountsProvider: QuotaProviding {
        private var held: CheckedContinuation<Void, Never>?
        private(set) var isHolding = false
        let accounts: CswapAccountsReading

        init(accounts: CswapAccountsReading) { self.accounts = accounts }

        func currentSnapshot() async throws -> QuotaSnapshot { MockQuotaProvider.sampleSnapshot() }
        nonisolated func clearCache() throws {}

        func currentCswapAccounts() async -> CswapAccountsReading {
            isHolding = true
            await withCheckedContinuation { held = $0 }
            return accounts
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

    // breaks-if: a poll superseded while it reads the accounts still writes
    // them, so an old answer lands over the newer poll's.
    func testASupersededPollDoesNotOverwriteTheAccounts() async throws {
        let provider = HeldAccountsProvider(accounts: MockQuotaProvider.sampleTwoAccounts(now: now))
        let model = try makeModel(provider)

        let poll = try XCTUnwrap(model.refresh(force: true))
        try await waitUntil("the poll never reached the held read") { await provider.isHolding }
        poll.cancel()
        await provider.release()
        await poll.value

        XCTAssertEqual(model.cswapAccounts, .unavailable)
    }

    /// Answers the snapshot read only once released, and counts the accounts
    /// reads, so a test can cancel the poll during the snapshot read.
    private actor HeldSnapshotProvider: QuotaProviding {
        private var held: CheckedContinuation<Void, Never>?
        private(set) var isHolding = false
        private(set) var accountsReads = 0

        func currentSnapshot() async throws -> QuotaSnapshot {
            isHolding = true
            await withCheckedContinuation { held = $0 }
            return MockQuotaProvider.sampleSnapshot()
        }

        nonisolated func clearCache() throws {}

        func currentCswapAccounts() async -> CswapAccountsReading {
            accountsReads += 1
            return .unavailable
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

    // breaks-if: a poll cancelled during the snapshot read still asks for the
    // accounts, so a superseded poll can start a `cswap` run it then drops.
    func testAPollCancelledDuringTheSnapshotReadSkipsTheAccountsRead() async throws {
        let provider = HeldSnapshotProvider()
        let model = try makeModel(provider)

        let poll = try XCTUnwrap(model.refresh(force: true))
        try await waitUntil("the poll never reached the held read") { await provider.isHolding }
        poll.cancel()
        await provider.release()
        await poll.value

        let reads = await provider.accountsReads
        XCTAssertEqual(reads, 0)
    }

    // MARK: - Popover size

    private func fittingSize(of model: AppModel) -> NSSize {
        let hosting = NSHostingView(rootView: PopoverView(model: model, clock: PopoverClock(now: now)))
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }

    func testTheHostingViewAsksForOneColumnWidthWithOneAccount() {
        let size = fittingSize(of: .previewShowcaseSingleAccount(now: now))
        XCTAssertEqual(size.width, PopoverMetrics.popoverWidth, accuracy: 0.5)
    }

    func testTheHostingViewAsksForTwoColumnWidthWithTwoBlocks() {
        let size = fittingSize(of: .previewShowcase(now: now))
        XCTAssertEqual(size.width, PopoverMetrics.twoColumnPopoverWidth, accuracy: 0.5)
    }

    private func accounts(_ count: Int) -> CswapAccountsReading {
        CswapAccountsReading(entries: (1...count).map { entry($0, name: "acct\($0)", isDefault: $0 == 1) })
    }

    // breaks-if: the left column's height stops feeding the popover's, so the
    // account blocks are cut off while the right column reads "Reading session
    // logs…" and is short.
    func testTheLeftColumnSetsTheHeightWhileTheSessionLogsLoad() {
        let two = fittingSize(of: .previewLoadingHistory(accounts: accounts(2)))
        let four = fittingSize(of: .previewLoadingHistory(accounts: accounts(4)))

        XCTAssertGreaterThan(four.height, two.height + 100)
    }

    // breaks-if: the right column stops feeding the popover's height, so it is
    // cut off to the height of a short left column.
    func testTheRightColumnSetsTheHeightWhenItIsTaller() {
        let loading = fittingSize(of: .previewLoadingHistory(accounts: accounts(2)))
        let loaded = fittingSize(of: .preview(accounts: accounts(2)))

        XCTAssertGreaterThan(loaded.height, loading.height + 100)
    }

    // breaks-if: the popover is sized by the right column alone again, so a taller
    // left column is cut off while the session logs load.
    func testALongerAccountsListGrowsTheLoadingPopoverAndNeverShrinksTheLoadedOne() {
        let loading2 = fittingSize(of: .previewLoadingHistory(accounts: accounts(2)))
        let loading6 = fittingSize(of: .previewLoadingHistory(accounts: accounts(6)))
        let loaded6 = fittingSize(of: .preview(accounts: accounts(6)))

        XCTAssertGreaterThan(loading6.height, loading2.height)
        XCTAssertGreaterThanOrEqual(loaded6.height, loading6.height)
    }

    // breaks-if: the cap on the left column is removed, so a long list of
    // accounts grows the popover past the screen instead of scrolling.
    func testManyAccountsScrollOnceTheColumnReachesItsCap() {
        let many = fittingSize(of: .previewLoadingHistory(accounts: accounts(40)))
        let manyMore = fittingSize(of: .previewLoadingHistory(accounts: accounts(80)))

        XCTAssertEqual(many.height, manyMore.height, accuracy: 1)
        XCTAssertLessThan(many.height, PopoverMetrics.accountsColumnMaxHeight + 200)
    }

    /// The width follows `cswapAccounts` while the popover is open: it is the
    /// layout the status item re-fits the popover to.
    func testTheWidthChangesWhenAPollChangesTheLayout() async throws {
        var provider = MockQuotaProvider()
        let model = try makeModel(provider)
        let hosting = NSHostingView(rootView: PopoverView(model: model, clock: PopoverClock(now: now)))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.fittingSize.width, PopoverMetrics.popoverWidth, accuracy: 0.5)

        provider.accounts = MockQuotaProvider.sampleTwoAccounts(now: now)
        await model.refresh(force: true)?.value
        // SwiftUI applies a published change on a later run loop pass. Suspend
        // so the main run loop turns once before the size is read.
        try await Task.sleep(nanoseconds: 50_000_000)
        hosting.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.fittingSize.width, PopoverMetrics.twoColumnPopoverWidth, accuracy: 0.5)
    }
}
