import XCTest
@testable import ClaudeStats
@testable import ClaudeStatsCore

/// How `AppDelegate` builds the session cache it hands the index.
final class AppDelegateTests: XCTestCase {
    // breaks-if: sessionCache(timeZone:) drops the time zone, the build's cache version or the caches folder, so every launch rejects the cache and parses the whole window again.
    @MainActor
    func testSessionCacheLivesInTheCachesFolder() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let cache = try XCTUnwrap(AppDelegate.sessionCache(timeZone: zone))
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)

        XCTAssertEqual(cache.url.lastPathComponent, "session-index.plist")
        XCTAssertEqual(
            cache.url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
            caches.standardizedFileURL
        )
        XCTAssertEqual(cache.appVersion, BuildEnvironment.cacheVersion)
        XCTAssertEqual(cache.timeZoneIdentifier, "Asia/Tokyo")
    }

    // breaks-if: a bundle-less dev binary falls back to the packaged app's identifier, so the two builds share one cache file and keep discarding each other's.
    @MainActor
    func testDevBinaryWithoutBundleIdentifierGetsItsOwnCacheFolder() throws {
        let cache = try XCTUnwrap(AppDelegate.sessionCache(timeZone: .current, bundleIdentifier: nil))

        XCTAssertEqual(cache.url.deletingLastPathComponent().lastPathComponent, "com.creativytool.claude-stats.dev")
    }

    @MainActor
    func testBundledAppUsesItsBundleIdentifierFolder() throws {
        let cache = try XCTUnwrap(AppDelegate.sessionCache(timeZone: .current, bundleIdentifier: "com.creativytool.claude-stats"))

        XCTAssertEqual(cache.url.deletingLastPathComponent().lastPathComponent, "com.creativytool.claude-stats")
    }
}
