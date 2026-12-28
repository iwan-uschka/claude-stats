import ClaudeStatsCore
import XCTest

@testable import ClaudeStats

/// The model's side of in-app updates, against a stub. Nothing here builds or
/// starts Sparkle.
@MainActor
final class AppModelUpdaterTests: XCTestCase {
    private final class StubUpdater: UpdaterControlling {
        var onCheckingChanged: ((Bool) -> Void)?
        /// What each `start` was handed.
        var started: [UpdateSettings] = []
        /// What each `apply` was handed.
        var applied: [UpdateSettings] = []
        var checkCount = 0
        /// Whether `checkForUpdates` reports a running check, as Sparkle does.
        var reportsChecking = true

        func start(settings: UpdateSettings) { started.append(settings) }
        func apply(_ settings: UpdateSettings) { applied.append(settings) }
        func checkForUpdates() {
            checkCount += 1
            if reportsChecking { onCheckingChanged?(true) }
        }
    }

    private func makeDefaults(_ name: String = #function) throws -> UserDefaults {
        let suite = "com.creativytool.claude-stats.tests.\(name)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeModel(
        updater: StubUpdater?,
        inBundle: Bool = true,
        defaults: UserDefaults
    ) -> AppModel {
        AppModel(
            quotaProvider: MockQuotaProvider(),
            usageStore: MockUsageStore(),
            promoNoticeProvider: MockPromoNoticeProvider(notices: []),
            updater: updater,
            runsFromAppBundle: inBundle,
            defaults: defaults
        )
    }

    func testTheUpdaterStartsWithTheStoredSettingsInsideABundle() throws {
        let defaults = try makeDefaults()
        UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true).save(to: defaults)
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: defaults)

        model.startUpdater()

        XCTAssertEqual(updater.started, [UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true)])
        XCTAssertTrue(model.updaterStarted)
    }

    // breaks-if: `startUpdater` stops checking `runsFromAppBundle`, so a bare
    // `swift run` binary starts Sparkle without an Info.plist.
    func testTheUpdaterDoesNotStartOutsideABundle() throws {
        let updater = StubUpdater()
        let model = makeModel(updater: updater, inBundle: false, defaults: try makeDefaults())

        model.startUpdater()
        model.checkForUpdates()

        XCTAssertTrue(updater.started.isEmpty)
        XCTAssertEqual(updater.checkCount, 0)
        XCTAssertFalse(model.updaterStarted)
        XCTAssertFalse(model.canCheckForUpdates)
    }

    // breaks-if: `startUpdater` loses its `!updaterStarted` guard, so a second
    // call starts the updater twice.
    func testStartingTwiceStartsOnce() throws {
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: try makeDefaults())

        model.startUpdater()
        model.startUpdater()

        XCTAssertEqual(updater.started.count, 1)
    }

    func testTheUpdaterIsAvailableWithAnUpdaterInsideABundle() throws {
        let defaults = try makeDefaults()

        XCTAssertTrue(makeModel(updater: StubUpdater(), defaults: defaults).updaterAvailable)
    }

    // breaks-if: `updaterAvailable` stops checking `runsFromAppBundle` or the
    // updater, so Settings hides the development-build caption on a `swift run`
    // binary whose update controls do nothing.
    func testTheUpdaterIsUnavailableOutsideABundleOrWithoutAnUpdater() throws {
        let defaults = try makeDefaults()

        XCTAssertFalse(makeModel(updater: StubUpdater(), inBundle: false, defaults: defaults).updaterAvailable)
        XCTAssertFalse(makeModel(updater: nil, defaults: defaults).updaterAvailable)
    }

    // breaks-if: `startUpdater` stops requiring a non-nil `updater`, so a model
    // without one reports `updaterStarted` and, through it, `canCheckForUpdates`.
    func testAModelWithoutAnUpdaterStartsNothingAndCannotCheck() throws {
        let model = makeModel(updater: nil, defaults: try makeDefaults())

        model.startUpdater()
        model.checkForUpdates()

        XCTAssertFalse(model.updaterStarted)
        XCTAssertFalse(model.canCheckForUpdates)
    }

    func testDefaultsAreChecksOnAndDownloadsOff() throws {
        let model = makeModel(updater: StubUpdater(), defaults: try makeDefaults())

        XCTAssertTrue(model.updateSettings.automaticallyChecks)
        XCTAssertFalse(model.updateSettings.automaticallyDownloads)
        XCTAssertTrue(model.updateSettings.canChooseAutomaticDownload)
    }

    func testChangedSwitchesPersistAndReachTheRunningUpdater() throws {
        let defaults = try makeDefaults()
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: defaults)
        model.startUpdater()

        model.setAutomaticallyDownloadsUpdates(true)
        model.setAutomaticallyChecksForUpdates(false)

        let expected = UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true)
        XCTAssertEqual(model.updateSettings, expected)
        XCTAssertEqual(UpdateSettings.load(from: defaults), expected)
        XCTAssertEqual(updater.applied.last, expected)
        // A model built over the same domain, which is the next launch, agrees.
        XCTAssertEqual(makeModel(updater: nil, defaults: defaults).updateSettings, expected)
    }

    // breaks-if: `setAutomaticallyDownloadsUpdates` stops checking
    // `canChooseAutomaticDownload`, so a disabled switch can still change the
    // stored choice.
    func testTheDownloadSwitchChangesNothingWhileChecksAreOff() throws {
        let defaults = try makeDefaults()
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: defaults)
        model.startUpdater()
        model.setAutomaticallyChecksForUpdates(false)
        let appliedBefore = updater.applied.count

        model.setAutomaticallyDownloadsUpdates(true)

        XCTAssertFalse(model.updateSettings.canChooseAutomaticDownload)
        XCTAssertFalse(model.updateSettings.automaticallyDownloads)
        XCTAssertFalse(UpdateSettings.load(from: defaults).automaticallyDownloads)
        XCTAssertEqual(updater.applied.count, appliedBefore)
    }

    // breaks-if: `updateSettingsChanged` applies to the updater before it has
    // started, so Sparkle gets configured outside a bundle or twice.
    func testAChangeBeforeTheUpdaterStartsIsStoredButNotApplied() throws {
        let defaults = try makeDefaults()
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: defaults)

        model.setAutomaticallyChecksForUpdates(false)

        XCTAssertTrue(updater.applied.isEmpty)
        XCTAssertFalse(UpdateSettings.load(from: defaults).automaticallyChecks)
    }

    // breaks-if: `checkForUpdates` stops guarding on `isCheckingForUpdates`,
    // or the model stops following `onCheckingChanged`, so a second click
    // starts a second check while the button should be disabled.
    func testTheCheckButtonIsDisabledWhileACheckRuns() throws {
        let updater = StubUpdater()
        let model = makeModel(updater: updater, defaults: try makeDefaults())
        model.startUpdater()
        XCTAssertTrue(model.canCheckForUpdates)

        model.checkForUpdates()
        XCTAssertTrue(model.isCheckingForUpdates)
        XCTAssertFalse(model.canCheckForUpdates)

        model.checkForUpdates()
        XCTAssertEqual(updater.checkCount, 1)

        updater.onCheckingChanged?(false)
        XCTAssertTrue(model.canCheckForUpdates)
        model.checkForUpdates()
        XCTAssertEqual(updater.checkCount, 2)
    }

    // breaks-if: the model marks a check as running by itself instead of
    // following the updater, so a check Sparkle refused leaves the button
    // disabled for good.
    func testACheckTheUpdaterRefusedLeavesTheButtonEnabled() throws {
        let updater = StubUpdater()
        updater.reportsChecking = false
        let model = makeModel(updater: updater, defaults: try makeDefaults())
        model.startUpdater()

        model.checkForUpdates()

        XCTAssertFalse(model.isCheckingForUpdates)
        XCTAssertTrue(model.canCheckForUpdates)
    }
}
