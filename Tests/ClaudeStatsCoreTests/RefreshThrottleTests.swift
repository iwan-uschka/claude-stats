import XCTest
@testable import ClaudeStatsCore

final class RefreshThrottleTests: XCTestCase {
    func testNilLastCheckIsDue() {
        XCTAssertTrue(isRefreshDue(lastRun: nil, now: Date(), interval: 3600))
    }

    func testReturnsTrueOnceIntervalHasElapsed() {
        let now = Date()
        let lastRun = now.addingTimeInterval(-3601)
        XCTAssertTrue(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }

    func testReturnsFalseWhenIntervalHasNotYetElapsed() {
        let now = Date()
        let lastRun = now.addingTimeInterval(-3599)
        XCTAssertFalse(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }

    func testExactBoundaryIsDue() {
        let now = Date()
        let lastRun = now.addingTimeInterval(-3600)
        XCTAssertTrue(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }
}
