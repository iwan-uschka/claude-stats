import ClaudeStatsCore
import Foundation
import Sparkle

/// The only file that imports Sparkle. `AppModel` reaches it through
/// ``UpdaterControlling``, and the rules about settings and errors live in
/// `ClaudeStatsCore`, so no test has to build or start Sparkle.
///
/// Sparkle reads its feed URL, public key and check interval from the bundle's
/// `Info.plist` (`make_app.sh` writes them), so nothing starts outside a `.app`.
@MainActor
final class Updater: UpdaterControlling {
    /// Reports only checks the user started via ``checkForUpdates()``:
    /// `true` when one starts, `false` when its cycle ends. Scheduled checks
    /// are not tracked, and ``setChecking(_:)`` drops a cycle end that no
    /// reported `true` preceded.
    var onCheckingChanged: ((Bool) -> Void)?

    private let delegate = Delegate()
    /// Created in ``start(settings:)``, so a `swift run` binary never builds a
    /// Sparkle object.
    private var controller: SPUStandardUpdaterController?
    private var isChecking = false

    init() {
        delegate.onCycleFinished = { [weak self] in self?.setChecking(false) }
    }

    func start(settings: UpdateSettings) {
        // `AppModel` already refuses outside a bundle. This repeats it because
        // a started Sparkle without an `Info.plist` shows the user a
        // configuration error.
        guard !BuildEnvironment.isDevelopmentBuild, controller == nil else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
        self.controller = controller
        // Before the start, so the first scheduled check already follows the
        // stored choice rather than Sparkle's own copy of it.
        apply(settings)
        controller.startUpdater()
    }

    func apply(_ settings: UpdateSettings) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = settings.automaticallyChecks
        updater.automaticallyDownloadsUpdates = settings.effectiveAutomaticallyDownloads
    }

    func checkForUpdates() {
        // Sparkle ignores the call while it can't check (a download is
        // running). It then reports no end of cycle, so don't mark a check
        // as running.
        guard let controller, controller.updater.canCheckForUpdates else { return }
        setChecking(true)
        controller.checkForUpdates(nil)
    }

    private func setChecking(_ checking: Bool) {
        guard checking != isChecking else { return }
        isChecking = checking
        onCheckingChanged?(checking)
    }

    /// Sparkle calls its delegate on the main thread. A separate `NSObject`
    /// keeps the `@MainActor` updater out of the Objective-C protocol.
    private final class Delegate: NSObject, SPUUpdaterDelegate {
        var onCycleFinished: (@MainActor () -> Void)?

        /// The app switches the check flag itself from Settings, so Sparkle's
        /// own "may we check?" prompt never appears.
        func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
            false
        }

        func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
            guard let message = UpdateErrorPolicy.logMessage(for: error as NSError) else { return }
            NSLog("%@", message)
        }

        func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
            MainActor.assumeIsolated { onCycleFinished?() }
        }
    }
}
