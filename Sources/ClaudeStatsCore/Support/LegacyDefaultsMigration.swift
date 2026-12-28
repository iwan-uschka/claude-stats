import Foundation

/// Handles what the app left under its previous bundle identifier: copies the
/// preferences into its current defaults domain, once, and deletes the old
/// session cache.
///
/// The old domain is read through `UserDefaults`, never by opening its plist
/// file. The app is not sandboxed, so this needs no Full Disk Access.
public enum LegacyDefaultsMigration {
    /// Must equal the `CFBundleIdentifier` that `make_app.sh` writes. With any
    /// other identifier ``run(bundleIdentifier:defaults:legacyDomain:)`` does
    /// nothing.
    public static let bundleIdentifier = "com.creativytool.claude-stats"
    public static let legacyBundleIdentifier = "de.bitgrip.claude-stats"

    /// Set once the old domain was copied. Without it, a setting the user
    /// removes later (clearing the `cswap` path deletes its key) would come
    /// back from the old domain on the next launch.
    static let completedDefaultsKey = "\(bundleIdentifier).migratedLegacyDefaults"

    /// Call before anything reads `defaults` and before Sparkle starts.
    ///
    /// Copies the app's own keys under the new prefix and Sparkle's `SU*` keys
    /// under their own names. Values are copied as stored, whatever their type,
    /// because the code that loads a setting already falls back on a bad one. A
    /// key `defaults` already holds keeps its value. The old domain is left as
    /// it is. AppKit's own keys, such as window frames, are not copied.
    ///
    /// - Parameter bundleIdentifier: the running bundle's identifier. A
    ///   `swift run` binary has none, so it copies nothing.
    public static func run(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        defaults: UserDefaults = .standard,
        legacyDomain: String = legacyBundleIdentifier
    ) {
        guard bundleIdentifier == Self.bundleIdentifier,
              defaults.object(forKey: completedDefaultsKey) == nil,
              let legacy = defaults.persistentDomain(forName: legacyDomain)
        else { return }

        for (key, value) in legacy {
            guard let newKey = migratedKey(for: key), defaults.object(forKey: newKey) == nil else { continue }
            defaults.set(value, forKey: newKey)
        }
        // Last, so a launch that stops halfway copies the rest next time.
        defaults.set(true, forKey: completedDefaultsKey)
    }

    /// Deletes the session cache stored under the old identifier. The app never
    /// reads it again, and it holds project folder names and account emails.
    /// Only that one file goes. A missing file or a failed delete is ignored,
    /// and the next launch tries again.
    ///
    /// - Parameters:
    ///   - bundleIdentifier: the running bundle's identifier. Anything but the
    ///     packaged app's deletes nothing.
    ///   - cacheURL: the old cache file, or `nil` without a caches directory.
    public static func removeLegacySessionCache(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        cacheURL: URL? = SessionCorpusCache.defaultURL(bundleIdentifier: legacyBundleIdentifier),
        fileManager: FileManager = .default
    ) {
        guard bundleIdentifier == Self.bundleIdentifier, let cacheURL else { return }
        try? fileManager.removeItem(at: cacheURL)
    }

    /// The name `key` gets in the new domain, or `nil` when it is not copied.
    static func migratedKey(for key: String) -> String? {
        let legacyPrefix = legacyBundleIdentifier + "."
        if key.hasPrefix(legacyPrefix) {
            return bundleIdentifier + "." + key.dropFirst(legacyPrefix.count)
        }
        return key.hasPrefix("SU") ? key : nil
    }
}
