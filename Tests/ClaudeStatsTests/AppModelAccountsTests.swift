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
        let suite = "de.bitgrip.claude-stats.tests.accounts.\(name)"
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
        while await !provider.isHolding { try await Task.sleep(nanoseconds: 5_000_000) }
        poll.cancel()
        await provider.release()
        await poll.value

        XCTAssertEqual(model.cswapAccounts, .unavailable)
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

    // breaks-if: the left column's height feeds the popover's, so a long list
    // of accounts grows the popover instead of scrolling inside it.
    func testManyAccountsScrollInsteadOfGrowingThePopover() {
        let few = fittingSize(of: .previewShowcase(now: now))
        let entries = (1...12).map { entry($0, name: "acct\($0)", isDefault: $0 == 1) }
        let many = fittingSize(of: .preview(accounts: CswapAccountsReading(entries: entries)))

        XCTAssertEqual(many.height, few.height, accuracy: 1)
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
        hosting.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.fittingSize.width, PopoverMetrics.twoColumnPopoverWidth, accuracy: 0.5)
    }
}
