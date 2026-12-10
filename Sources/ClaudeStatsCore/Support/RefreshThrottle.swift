import Foundation

/// Decides whether a throttled refresh (the quota poll) is due. Pure, with no
/// `Date()` call hidden inside, so the boundary and elapsed/not-elapsed cases
/// are unit-testable without waiting on a real clock.
public func isRefreshDue(lastRun: Date?, now: Date, interval: TimeInterval) -> Bool {
    guard let lastRun else { return true }
    return now.timeIntervalSince(lastRun) >= interval
}
