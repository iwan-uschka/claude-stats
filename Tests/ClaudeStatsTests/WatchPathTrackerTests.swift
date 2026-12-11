import XCTest
@testable import ClaudeStats

/// How `WatchPathTracker` moves the file watch when a directory such as
/// `~/.claude-swap-backup` appears after launch.
final class WatchPathTrackerTests: XCTestCase {
    private struct StartFailed: Error, CustomStringConvertible {
        let description: String
    }

    /// A tracker over fakes: `paths` is what the tracker sees, `failures`
    /// queues errors for the next starts, `started` records every successful start.
    private final class Harness {
        var paths = ["/config/projects"]
        var failures: [StartFailed] = []
        var hasHandler = true
        var started: [[String]] = []
        var moves = 0
        var logged: [String] = []

        lazy var tracker = WatchPathTracker(
            paths: { [unowned self] in self.paths },
            start: { [unowned self] paths in
                guard self.hasHandler else { return false }
                if !self.failures.isEmpty { throw self.failures.removeFirst() }
                self.started.append(paths)
                return true
            },
            onMoved: { [unowned self] in self.moves += 1 },
            log: { [unowned self] in self.logged.append($0) }
        )
    }

    func testTheFirstStartRecordsThePaths() throws {
        let harness = Harness()

        try harness.tracker.startWatching()

        XCTAssertEqual(harness.started, [["/config/projects"]])
        XCTAssertEqual(harness.tracker.watchedPaths, ["/config/projects"])
        XCTAssertEqual(harness.moves, 0)
    }

    // breaks-if: checkForMove drops its paths-unchanged guard, so every 30-second tick restarts the watcher and rescans the whole corpus.
    func testUnchangedPathsDoNotRestartTheWatcher() throws {
        let harness = Harness()
        try harness.tracker.startWatching()

        harness.tracker.checkForMove()
        harness.tracker.checkForMove()

        XCTAssertEqual(harness.started.count, 1)
        XCTAssertEqual(harness.moves, 0)
    }

    func testANewDirectoryMovesTheWatchAndRescans() throws {
        let harness = Harness()
        try harness.tracker.startWatching()

        harness.paths = ["/config/projects", "/home/.claude-swap-backup"]
        harness.tracker.checkForMove()
        harness.paths = ["/config/projects", "/home/.claude-swap-backup/sessions"]
        harness.tracker.checkForMove()

        XCTAssertEqual(harness.started.last, ["/config/projects", "/home/.claude-swap-backup/sessions"])
        XCTAssertEqual(harness.tracker.watchedPaths, harness.paths)
        XCTAssertEqual(harness.moves, 2)
    }

    // breaks-if: a failed restart records the new paths or still calls onMoved, so the next tick never retries and the scan runs without a watch on the new directory.
    func testAFailedRestartKeepsTheOldPathsSoTheNextCheckRetries() throws {
        let harness = Harness()
        try harness.tracker.startWatching()
        harness.paths = ["/config/projects", "/home/.claude-swap-backup"]
        harness.failures = [StartFailed(description: "streamCreationFailed")]

        harness.tracker.checkForMove()

        XCTAssertEqual(harness.tracker.watchedPaths, ["/config/projects"])
        XCTAssertEqual(harness.moves, 0)
        XCTAssertEqual(harness.logged.count, 1)

        harness.tracker.checkForMove()

        XCTAssertEqual(harness.tracker.watchedPaths, harness.paths)
        XCTAssertEqual(harness.moves, 1)
    }

    // breaks-if: a failed first start at launch records the paths anyway, so a watcher that never ran is never retried.
    func testAFailedFirstStartIsRetriedOnTheNextCheck() {
        let harness = Harness()
        harness.failures = [StartFailed(description: "streamCreationFailed")]

        XCTAssertThrowsError(try harness.tracker.startWatching())
        XCTAssertEqual(harness.tracker.watchedPaths, [])

        harness.tracker.checkForMove()

        XCTAssertEqual(harness.started, [["/config/projects"]])
        XCTAssertEqual(harness.moves, 1)
    }

    // breaks-if: checkForMove logs every failed tick, so a start that keeps failing prints the same line every 30 seconds for the life of the app.
    func testARepeatedFailureLogsOnceAndANewOneLogsAgain() throws {
        let harness = Harness()
        try harness.tracker.startWatching()
        harness.paths = ["/config/projects", "/home/.claude-swap-backup"]
        let same = StartFailed(description: "streamCreationFailed")
        harness.failures = [same, same, same, StartFailed(description: "otherFailure")]

        for _ in 0..<4 { harness.tracker.checkForMove() }

        XCTAssertEqual(harness.logged.count, 2)
        XCTAssertTrue(harness.logged[0].contains("streamCreationFailed"))
        XCTAssertTrue(harness.logged[1].contains("otherFailure"))
    }

    // breaks-if: a successful start keeps the last logged error, so the same failure after a recovery is never logged.
    func testTheSameFailureLogsAgainAfterARecovery() throws {
        let harness = Harness()
        try harness.tracker.startWatching()
        let failure = StartFailed(description: "streamCreationFailed")

        harness.paths = ["/config/projects", "/a"]
        harness.failures = [failure]
        harness.tracker.checkForMove()
        harness.tracker.checkForMove()
        harness.paths = ["/config/projects", "/b"]
        harness.failures = [failure]
        harness.tracker.checkForMove()

        XCTAssertEqual(harness.logged.count, 2)
    }

    // breaks-if: startWatching records the paths when there is no change handler yet, so the watch the handler later needs is never started.
    func testNothingIsRecordedBeforeThereIsAHandler() throws {
        let harness = Harness()
        harness.hasHandler = false

        try harness.tracker.startWatching()
        harness.tracker.checkForMove()

        XCTAssertEqual(harness.tracker.watchedPaths, [])
        XCTAssertEqual(harness.moves, 0)

        harness.hasHandler = true
        harness.tracker.checkForMove()

        XCTAssertEqual(harness.tracker.watchedPaths, ["/config/projects"])
        XCTAssertEqual(harness.moves, 1)
    }
}
