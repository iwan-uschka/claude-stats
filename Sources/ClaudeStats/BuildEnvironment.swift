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

    /// The version a parsed-session cache is tied to: the marketing version
    /// (`dev` without one) plus the executable's modification date. The date
    /// stays the same across launches of one build and moves on a rebuild, so
    /// a locally packaged `.app` built from unreleased code with the last
    /// release's version does not reuse that release's cache. Without a
    /// readable date the value is new on every call, so no cache is reused.
    static var cacheVersion: String {
        cacheVersion(info: Bundle.main.infoDictionary, executableURL: Bundle.main.executableURL)
    }

    /// ``cacheVersion`` from its inputs, so a test can pass a bundle's
    /// `Info.plist` and executable that the test process doesn't have.
    static func cacheVersion(info: [String: Any]?, executableURL: URL?) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        // Not `URL.resourceValues`: a URL caches what it read, so a second
        // call could report the date from before a rebuild.
        let modified = executableURL.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        // Unknown build: a one-off value, so no earlier cache is accepted.
        guard let modified else { return "\(version)-unknown-\(UUID().uuidString)" }
        return "\(version)-\(modified.timeIntervalSince1970)"
    }
}
