import ClaudeStatsCore
import XCTest

@testable import ClaudeStats

/// The Sparkle-backed ``Updater`` outside a `.app` bundle. A test process is a
/// development build, so these tests cover the guards that keep Sparkle from
/// starting there. None of them builds a Sparkle object.
@MainActor
final class UpdaterTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        // Every test below relies on the guard in `start(settings:)` firing.
        XCTAssertTrue(BuildEnvironment.isDevelopmentBuild, "the test process should not run from a .app bundle")
    }

    // breaks-if: `checkForUpdates` loses its controller guard, so a click
    // before the updater started marks a check as running that nothing ends.
    func testACheckBeforeStartReportsNothing() {
        let updater = Updater()
        var changes: [Bool] = []
        updater.onCheckingChanged = { changes.append($0) }

        updater.checkForUpdates()
        updater.apply(UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true))

        XCTAssertEqual(changes, [])
    }

    // breaks-if: `start(settings:)` loses its `isDevelopmentBuild` guard, so a
    // `swift run` binary builds a Sparkle controller and the following check
    // reports a running check.
    func testStartInADevelopmentBuildCreatesNoController() {
        let updater = Updater()
        var changes: [Bool] = []
        updater.onCheckingChanged = { changes.append($0) }

        updater.start(settings: UpdateSettings())
        updater.start(settings: UpdateSettings())
        updater.checkForUpdates()
        updater.apply(UpdateSettings())

        XCTAssertEqual(changes, [])
    }
}
