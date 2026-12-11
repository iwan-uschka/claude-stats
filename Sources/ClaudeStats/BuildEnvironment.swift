import Foundation

/// Single source of truth for "is this a `swift build`/`swift run` dev binary,
/// not the packaged `.app` release". Login items, the dev-build UI markers and
/// the updater all depend on it (search for `isDevelopmentBuild` before
/// changing the check); the updater must not start Sparkle without the
/// bundle's `Info.plist`.
enum BuildEnvironment {
    /// `SMAppService.mainApp` (login items) and dev-build UI markers all need
    /// a real `.app` bundle; a bundle-less dev binary doesn't have one.
    static var isDevelopmentBuild: Bool {
        Bundle.main.bundleURL.pathExtension != "app"
    }

    /// Shared label suffix for dev-build UI markers (tooltip, accessibility
    /// description) so the wording doesn't drift between call sites.
    static let devBuildSuffix = " (dev)"

    /// The version a parsed-session cache is tied to. A packaged build uses its
    /// marketing version and build number. A dev binary has no stable version,
    /// so it uses the executable's modification date, which a rebuild moves.
    static var cacheVersion: String {
        let info = Bundle.main.infoDictionary
        if !isDevelopmentBuild,
           let version = info?["CFBundleShortVersionString"] as? String {
            return "\(version) (\(info?["CFBundleVersion"] as? String ?? "?"))"
        }
        let modified = Bundle.main.executableURL
            .flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        return "dev-\(modified?.timeIntervalSince1970 ?? 0)"
    }
}
