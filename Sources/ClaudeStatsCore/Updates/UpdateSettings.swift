import Foundation

/// The user's two choices about in-app updates. This is the source of truth;
/// the app copies it onto Sparkle on every launch and on every change, and
/// never reads Sparkle's own stored copy back.
public struct UpdateSettings: Sendable, Equatable {
    /// Whether Sparkle looks for updates on its own schedule. Defaults to `true`.
    public var automaticallyChecks: Bool
    /// Whether Sparkle downloads and installs an update it found without
    /// asking. Defaults to `false`. Only meaningful while ``automaticallyChecks``
    /// is on.
    public var automaticallyDownloads: Bool

    public init(automaticallyChecks: Bool = true, automaticallyDownloads: Bool = false) {
        self.automaticallyChecks = automaticallyChecks
        self.automaticallyDownloads = automaticallyDownloads
    }

    /// Whether Settings lets the user touch the download switch. It does not
    /// while automatic checks are off, because nothing would find an update
    /// to download.
    public var canChooseAutomaticDownload: Bool { automaticallyChecks }

    /// What Sparkle is told to do. The stored download choice is kept while
    /// checks are off, so switching checks back on restores it, but nothing
    /// downloads in the meantime.
    public var effectiveAutomaticallyDownloads: Bool { automaticallyChecks && automaticallyDownloads }

    // MARK: - Persistence

    static let automaticallyChecksDefaultsKey = "com.creativytool.claude-stats.updatesAutomaticallyCheck"
    static let automaticallyDownloadsDefaultsKey = "com.creativytool.claude-stats.updatesAutomaticallyDownload"

    /// Reads the stored settings. An absent key, or one holding a non-Bool
    /// value, means the default: checks on, downloads off.
    public static func load(from defaults: UserDefaults) -> UpdateSettings {
        UpdateSettings(
            automaticallyChecks: defaults.object(forKey: automaticallyChecksDefaultsKey) as? Bool ?? true,
            automaticallyDownloads: defaults.object(forKey: automaticallyDownloadsDefaultsKey) as? Bool ?? false
        )
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(automaticallyChecks, forKey: Self.automaticallyChecksDefaultsKey)
        defaults.set(automaticallyDownloads, forKey: Self.automaticallyDownloadsDefaultsKey)
    }
}
