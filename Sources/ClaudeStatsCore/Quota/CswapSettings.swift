import Foundation

/// The user's choice about the optional `cswap` quota source: whether to use it
/// at all, and where its binary lives.
///
/// Read on every poll (``CswapQuotaProvider`` takes a closure that returns the
/// current value), so a change in Settings takes effect on the next poll
/// without rebuilding the provider.
///
/// ## Why the binary path is probed, not looked up on `PATH`
///
/// A GUI app launched from Finder or at login gets launchd's minimal `PATH`
/// (`/usr/bin:/bin:/usr/sbin:/sbin`), which never contains `~/.local/bin`,
/// where `uv tool install` and `pipx` put `cswap`. So the app probes a fixed
/// list of install locations instead, and the user can type a path when theirs
/// is somewhere else.
public struct CswapSettings: Sendable, Equatable {
    /// `false` turns the source off even when the binary is installed.
    /// Defaults to `true`, so an installed `cswap` is used without any setup.
    public var enabled: Bool
    /// A path the user typed, or `nil` to probe ``defaultCandidatePaths``.
    /// A leading `~` expands to the home directory. Blank counts as `nil`.
    /// A path that is still relative after that expansion resolves nothing.
    public var customPath: String?

    public init(enabled: Bool = true, customPath: String? = nil) {
        self.enabled = enabled
        self.customPath = customPath
    }

    /// Install locations probed in order when no custom path is set:
    /// `uv tool` / `pipx` first, then Homebrew on Apple silicon and on Intel.
    public static let defaultCandidatePaths = [
        "~/.local/bin/cswap",
        "/opt/homebrew/bin/cswap",
        "/usr/local/bin/cswap",
    ]

    /// The custom path trimmed, or `nil` when it is absent or blank.
    public var trimmedCustomPath: String? {
        guard let trimmed = customPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    /// The binary to run, or `nil` when the source is off or nothing
    /// executable was found.
    ///
    /// A custom path is the only one probed when it is set. Falling back to
    /// the defaults behind a path the user typed would run a binary they did
    /// not pick, and Settings would show the wrong one as in use.
    ///
    /// The default probe rejects directories: `isExecutableFile(atPath:)` is
    /// an `access(X_OK)` check, which a searchable directory passes too.
    public func resolvedBinary(
        homeDirectory: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory)
                && !isDirectory.boolValue
                && FileManager.default.isExecutableFile(atPath: $0)
        }
    ) -> URL? {
        guard enabled else { return nil }
        let candidates = trimmedCustomPath.map { [$0] } ?? Self.defaultCandidatePaths
        for candidate in candidates {
            let path = Self.expandingTilde(candidate, homeDirectory: homeDirectory)
            // A relative path would resolve against the working directory,
            // which is `/` for an app launched from Finder or at login.
            guard path.hasPrefix("/") else { continue }
            if isExecutable(path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// `~` and `~/…` expand against `homeDirectory`; anything else is returned
    /// as is. `~user` is not supported: nobody types it into this field.
    static func expandingTilde(_ path: String, homeDirectory: String) -> String {
        if path == "~" { return homeDirectory }
        guard path.hasPrefix("~/") else { return path }
        return (homeDirectory as NSString).appendingPathComponent(String(path.dropFirst(2)))
    }

    // MARK: - Persistence

    static let enabledDefaultsKey = "com.creativytool.claude-stats.cswapEnabled"
    static let customPathDefaultsKey = "com.creativytool.claude-stats.cswapPath"

    /// Reads the stored settings. An absent `enabled` key means on: the
    /// source is opt-out, used whenever the binary is found.
    public static func load(from defaults: UserDefaults) -> CswapSettings {
        CswapSettings(
            enabled: defaults.object(forKey: enabledDefaultsKey) as? Bool ?? true,
            customPath: defaults.string(forKey: customPathDefaultsKey)
        )
    }

    /// Writes both fields. A blank custom path removes the key, so the next
    /// ``load(from:)`` reads `nil` rather than an empty string. A non-blank
    /// one is stored as typed, untrimmed: Settings saves on every keystroke,
    /// and trimming there would eat a space the user is about to follow with
    /// more text. ``resolvedBinary(homeDirectory:isExecutable:)`` trims.
    public func save(to defaults: UserDefaults) {
        defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        if trimmedCustomPath != nil, let customPath {
            defaults.set(customPath, forKey: Self.customPathDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.customPathDefaultsKey)
        }
    }
}
