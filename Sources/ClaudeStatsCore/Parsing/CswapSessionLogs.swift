import Foundation

/// Where `cswap run <account>` keeps the session logs of a run.
///
/// claude-swap starts Claude Code with its own config directory,
/// `~/.claude-swap-backup/sessions/<slot>-<email>/`, so that run's logs land in
/// `<that directory>/projects/` and not in `~/.claude/projects`. This type
/// finds those `projects` directories and nothing else. The app never opens
/// anything else in a session directory: its credentials and state files stay
/// unread. It runs no `cswap` binary.
///
/// A `projects` that is a symbolic link is skipped. `cswap run --share-history`
/// creates one that points into `~/.claude`, whose logs the app already reads
/// there, so following it would only read them twice.
public enum CswapSessionLogs {
    /// `~/.claude-swap-backup/sessions`, the location claude-swap's README
    /// documents.
    public static func sessionsDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(".claude-swap-backup", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    /// The `projects` directory of every session directory under
    /// `sessionsDirectory`, sorted by path.
    ///
    /// Anything that is not a plain directory is passed over: a file in
    /// `sessions/` (`.DS_Store`, a note), a symbolic link standing in for a
    /// session directory, a hidden entry. So is a session directory without a
    /// `projects` directory, or one whose `projects` is a symbolic link or a
    /// file. A missing or unreadable `sessions/` gives an empty list, and one
    /// session directory that cannot be read does not hide the others.
    public static func projectsDirectories(
        inSessionsDirectory sessionsDirectory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: sessionsDirectory.path) else {
            return []
        }
        var directories: [URL] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let session = sessionsDirectory.appendingPathComponent(name, isDirectory: true)
            guard isPlainDirectory(session, fileManager: fileManager) else { continue }
            let projects = session.appendingPathComponent("projects", isDirectory: true)
            guard isPlainDirectory(projects, fileManager: fileManager) else { continue }
            directories.append(projects)
        }
        return directories
    }

    /// The directory a watcher should watch to hear about new session logs:
    /// `sessions/` once it exists, `~/.claude-swap-backup` before that, and
    /// `nil` when neither does.
    ///
    /// FSEvents reports nothing for a path that did not exist when the watch
    /// started, even after it is created. The backup directory exists as soon
    /// as an account is added, and a watch on it also sees `sessions/` appear
    /// and fill. Call this again later: a `nil`, or the backup directory, turns
    /// into `sessions/` once an account has run.
    public static func watchedDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> URL? {
        let sessions = sessionsDirectory(homeDirectory: homeDirectory)
        for candidate in [sessions, sessions.deletingLastPathComponent()] {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return candidate
            }
        }
        return nil
    }

    /// ``projectsDirectories(inSessionsDirectory:fileManager:)``, or nothing at
    /// all when the user turned `cswap` off in Settings. In that case
    /// `sessions/` is not even listed.
    public static func projectsDirectories(
        settings: CswapSettings,
        sessionsDirectory: URL = sessionsDirectory(),
        fileManager: FileManager = .default
    ) -> [URL] {
        guard settings.enabled else { return [] }
        return projectsDirectories(inSessionsDirectory: sessionsDirectory, fileManager: fileManager)
    }

    /// `true` for a directory that is not a symbolic link. `attributesOfItem`
    /// does not follow links, so a link reports its own type.
    private static func isPlainDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }
}
