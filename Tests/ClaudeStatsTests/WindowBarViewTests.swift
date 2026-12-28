import XCTest
@testable import ClaudeStats
@testable import ClaudeStatsCore

final class WindowBarViewTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_954_400)
    private var upcoming: QuotaWindow {
        QuotaWindow(percentUsed: 50, resetsAt: now.addingTimeInterval(3600))
    }

    private func row(_ window: QuotaWindow?, note: String? = nil) -> WindowBarView {
        WindowBarView(title: "7-day", window: window, now: now, helpNote: note)
    }

    private func resetLine() throws -> String {
        try XCTUnwrap(DisplayFormat.resetTimeLine(upcoming, from: now))
    }

    func testTooltipIsTheResetTime() throws {
        XCTAssertEqual(row(upcoming).tooltip, try resetLine())
    }

    func testANoteGoesUnderTheResetTime() throws {
        XCTAssertEqual(row(upcoming, note: "Why.").tooltip, "\(try resetLine())\nWhy.")
    }

    // breaks-if: a row with no reset gets a blank line or a made-up time.
    func testWithoutAResetOnlyTheNoteIsLeft() {
        XCTAssertEqual(row(nil).tooltip, "")
        XCTAssertEqual(row(QuotaWindow(percentUsed: 0)).tooltip, "")
        XCTAssertEqual(row(QuotaWindow(percentUsed: 0), note: "Why.").tooltip, "Why.")
    }

    @MainActor
    func testTheScopedWeeklyRowKeepsItsExplanationUnderTheResetTime() throws {
        let suite = "com.creativytool.claude-stats.tests.windowbar"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = AppModel(
            quotaProvider: MockQuotaProvider(),
            usageStore: MockUsageStore(),
            promoNoticeProvider: MockPromoNoticeProvider(notices: []),
            defaults: defaults
        )
        let view = PopoverView(model: model, clock: PopoverClock(now: now))
        let limit = QuotaScopedLimit(
            label: "Fable", percentUsed: 5, resetsAt: now.addingTimeInterval(3600))
        let lines = view.scopedWeeklyRow(limit).tooltip.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.hasPrefix("Resets ") == true)
        XCTAssertTrue(lines.last?.contains("scoped weekly limit for Fable") == true)
    }
}
