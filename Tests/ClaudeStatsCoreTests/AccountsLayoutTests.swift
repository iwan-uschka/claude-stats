import XCTest
@testable import ClaudeStatsCore

final class AccountsLayoutTests: XCTestCase {
    private let reading = QuotaSnapshot(
        fiveHour: QuotaWindow(percentUsed: 10), sevenDay: nil, confidence: .cswap,
        capturedAt: Date(timeIntervalSince1970: 1_796_907_600))

    private func entry(
        _ number: Int, default isDefault: Bool = false, _ state: CswapAccountEntry.State? = nil
    ) -> CswapAccountEntry {
        CswapAccountEntry(
            id: "id\(number)", number: number, name: "acct\(number)", isDefault: isDefault,
            state: state ?? .reading(reading))
    }

    private func layout(_ entries: [CswapAccountEntry]) -> AccountsLayout {
        AccountsLayout(CswapAccountsReading(entries: entries))
    }

    func testWithoutCswapThereIsOneBlockAndOneColumn() {
        let result = layout([])
        XCTAssertEqual(result.blocks, [.defaultAccount])
        XCTAssertEqual(result.dimmedLines, [])
        XCTAssertFalse(result.isTwoColumn)
    }

    // breaks-if: the listed default entry gets an `.account` block beside the
    // `.defaultAccount` one, so a single account is drawn twice in two columns.
    func testOneListedAccountThatIsTheDefaultStaysSingleColumn() {
        let result = layout([entry(1, default: true)])
        XCTAssertEqual(result.blocks, [.defaultAccount])
        XCTAssertFalse(result.isTwoColumn)
    }

    func testTwoFullBlocksTakeTwoColumns() {
        let result = layout([entry(1, default: true), entry(2)])
        XCTAssertEqual(result.blocks, [.defaultAccount, .account(entry(2))])
        XCTAssertTrue(result.isTwoColumn)
    }

    func testBlocksFollowSlotOrderWithTheDefaultInItsOwnSlot() {
        let result = layout([entry(1), entry(2, default: true), entry(3)])
        XCTAssertEqual(result.blocks, [.account(entry(1)), .defaultAccount, .account(entry(3))])
    }

    // breaks-if: the default entry's own state decides whether it gets a
    // block, so a default account with no reading disappears from the popover.
    func testTheDefaultAccountAlwaysKeepsAFullBlock() {
        for state: CswapAccountEntry.State in [
            .dimmed(.reloginRequired), .dimmed(.apiKey), .dimmed(.noRecentReading(lastReadingAt: nil)),
            .noReading(lastReadingAt: nil),
        ] {
            let result = layout([entry(1, default: true, state)])
            XCTAssertEqual(result.blocks, [.defaultAccount], "\(state)")
            XCTAssertEqual(result.dimmedLines, [], "the default is never also a dimmed line: \(state)")
        }
    }

    // breaks-if: a login cswap does not list stops getting the first block, or
    // loses it when cswap lists other accounts.
    func testAnUnmanagedDefaultGetsTheFirstBlockAheadOfTheCswapAccounts() {
        let result = layout([entry(1), entry(2)])
        XCTAssertEqual(result.blocks, [.defaultAccount, .account(entry(1)), .account(entry(2))])
        XCTAssertTrue(result.isTwoColumn)
    }

    // breaks-if: every entry flagged default appends its own `.defaultAccount`
    // block, so two active rows draw the default twice and force two columns.
    func testARepeatedDefaultFlagPlacesOnlyOneDefaultBlock() {
        let result = layout([entry(1, default: true), entry(2, default: true)])
        XCTAssertEqual(result.blocks, [.defaultAccount])
        XCTAssertEqual(result.dimmedLines, [])
        XCTAssertFalse(result.isTwoColumn)
    }

    func testDimmedAccountsAreLinesUnderTheBlocksInSlotOrder() {
        let dimmed1 = entry(2, .dimmed(.apiKey))
        let dimmed2 = entry(4, .dimmed(.reloginRequired))
        let result = layout([entry(1, default: true), dimmed1, entry(3, .noReading(lastReadingAt: nil)), dimmed2])

        XCTAssertEqual(result.blocks, [.defaultAccount, .account(entry(3, .noReading(lastReadingAt: nil)))])
        XCTAssertEqual(result.dimmedLines, [dimmed1, dimmed2])
    }

    /// A dimmed line is not a block: a default plus dimmed accounts is one
    /// column, with the lines under the bars.
    // breaks-if: AccountsLayout.isTwoColumn counts dimmedLines, or the dimmed
    // branch in AccountsLayout.init appends to blocks.
    func testDimmedLinesAloneDoNotMakeTwoColumns() {
        let result = layout([entry(1, default: true), entry(2, .dimmed(.apiKey)), entry(3, .dimmed(.apiKey))])
        XCTAssertFalse(result.isTwoColumn)
        XCTAssertEqual(result.dimmedLines.count, 2)
    }

    // breaks-if: the unlisted-default block is only added when cswap lists a
    // full-block account, or dimmed entries count toward the column decision.
    func testAnUnmanagedDefaultWithOnlyDimmedAccountsIsOneColumn() {
        let dimmed = entry(1, .dimmed(.apiKey))
        let result = layout([dimmed])
        XCTAssertEqual(result.blocks, [.defaultAccount])
        XCTAssertEqual(result.dimmedLines, [dimmed])
        XCTAssertFalse(result.isTwoColumn)
    }

    func testANoReadingAccountCountsAsAFullBlock() {
        let result = layout([entry(1, default: true), entry(2, .noReading(lastReadingAt: nil))])
        XCTAssertTrue(result.isTwoColumn)
    }
}
