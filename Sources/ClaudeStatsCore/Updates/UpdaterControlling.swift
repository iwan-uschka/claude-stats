import Foundation

/// What ``AppModel`` needs from the in-app updater. The Sparkle-backed
/// implementation lives in the app target; tests use a stub, so no test builds
/// or starts Sparkle.
@MainActor
public protocol UpdaterControlling: AnyObject {
    /// Called on the main actor with `true` when a check starts and `false`
    /// when it ends, whoever started it.
    var onCheckingChanged: ((Bool) -> Void)? { get set }

    /// Applies `settings`, then starts the updater and its schedule.
    /// Called at most once.
    func start(settings: UpdateSettings)

    /// Copies a changed setting onto the running updater.
    func apply(_ settings: UpdateSettings)

    /// Runs a check the user asked for. Sparkle shows its own dialogs.
    func checkForUpdates()
}
