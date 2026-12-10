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

    // breaks-if: the throttle guard in isRefreshDue is removed or the comparison is inverted
    func testReturnsFalseWhenIntervalHasNotYetElapsed() {
        let now = Date()
        let lastRun = now.addingTimeInterval(-3599)
        XCTAssertFalse(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }

    // breaks-if: the comparison changes from `>=` to `>`, so a run exactly one
    // interval ago is not due yet
    func testExactBoundaryIsDue() {
        let now = Date()
        let lastRun = now.addingTimeInterval(-3600)
        XCTAssertTrue(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }

    // breaks-if: the `elapsed < 0` guard in isRefreshDue is removed, so a clock
    // that moved backwards pauses the poll until it passes `lastRun + interval`
    func testFutureLastRunIsDue() {
        let now = Date()
        let lastRun = now.addingTimeInterval(60)
        XCTAssertTrue(isRefreshDue(lastRun: lastRun, now: now, interval: 3600))
    }

    func testZeroIntervalIsAlwaysDue() {
        let now = Date()
        XCTAssertTrue(isRefreshDue(lastRun: now, now: now, interval: 0))
    }
}
