import Foundation

/// Keeps a file watch on the paths that matter now. FSEvents reports nothing
/// for a path that did not exist when the watch began, so `AppDelegate` asks
/// this type on a timer whether the paths moved, for example because
/// `~/.claude-swap-backup` appeared after launch.
///
/// The watcher itself stays outside: `start` starts a new one on the given
/// paths and retires the old one only once the new one runs, so a failed start
/// leaves the old watch in place.
final class WatchPathTracker {
    /// The paths to watch at this moment.
    private let paths: () -> [String]
    /// Starts a watch on the paths. Returns `false` when there is nothing to
    /// start yet (no change handler), which records nothing.
    private let start: ([String]) throws -> Bool
    /// Runs after a moved watch started, since the old watch missed whatever
    /// the new one's start does not replay.
    private let onMoved: () -> Void
    private let log: (String) -> Void

    /// What the running watch covers. Empty until a start succeeds, so a
    /// failed first start is retried on the next check.
    private(set) var watchedPaths: [String] = []
    /// The last start error logged, so a start that keeps failing the same way
    /// logs once rather than on every check.
    private var lastError: String?

    init(
        paths: @escaping () -> [String],
        start: @escaping ([String]) throws -> Bool,
        onMoved: @escaping () -> Void,
        log: @escaping (String) -> Void = { print($0) }
    ) {
        self.paths = paths
        self.start = start
        self.onMoved = onMoved
        self.log = log
    }

    /// Starts the watch on the current paths. Throws what `start` throws.
    func startWatching() throws {
        _ = try restart(on: paths())
    }

    /// Moves the watch when the paths changed, then calls `onMoved`. A failed
    /// start keeps the old paths, so the next check tries again.
    func checkForMove() {
        let current = paths()
        guard current != watchedPaths else { return }
        do {
            if try restart(on: current) { onMoved() }
        } catch {
            let message = "\(error)"
            guard message != lastError else { return }
            lastError = message
            log("[ClaudeStats] Failed to restart config-directory watcher: \(message)")
        }
    }

    /// Starts a watch on `paths` and records them. `false` when `start` had
    /// nothing to start.
    private func restart(on paths: [String]) throws -> Bool {
        guard try start(paths) else { return false }
        watchedPaths = paths
        lastError = nil
        return true
    }
}
