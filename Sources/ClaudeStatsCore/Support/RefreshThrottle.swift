import Foundation

/// Decides whether a throttled refresh (the quota poll) is due. Pure, with no
/// `Date()` call hidden inside, so the boundary and elapsed/not-elapsed cases
/// are unit-testable without waiting on a real clock. A `lastRun` later than
/// `now` (the clock moved backwards) counts as due, so a clock step back does
/// not pause the poll until the clock catches up.
public func isRefreshDue(lastRun: Date?, now: Date, interval: TimeInterval) -> Bool {
    guard let lastRun else { return true }
    let elapsed = now.timeIntervalSince(lastRun)
    // A negative elapsed time means the clock moved backwards; treat the stored run as stale.
    return elapsed < 0 || elapsed >= interval
}
