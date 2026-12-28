import ClaudeStatsCore
import XCTest

/// Reads the sources, because a test process can neither run `main()` nor have
/// the packaged app's bundle identifier.
final class LegacyDefaultsMigrationWiringTests: XCTestCase {
    private static let rootURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // ClaudeStatsTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root

    // breaks-if: `main()` stops running the migration, or runs it after AppKit or the app delegate could read the defaults.
    func testMainMigratesBeforeAppKitAndTheDelegateStart() throws {
        let source = try String(
            contentsOf: Self.rootURL.appendingPathComponent("Sources/ClaudeStats/ClaudeStatsApp.swift"),
            encoding: .utf8)
        let migration = try XCTUnwrap(source.range(of: "\n        LegacyDefaultsMigration.run()\n"))
        let application = try XCTUnwrap(source.range(of: "NSApplication.shared"))
        let delegate = try XCTUnwrap(source.range(of: "= AppDelegate()"))

        XCTAssertLessThan(migration.lowerBound, application.lowerBound)
        XCTAssertLessThan(migration.lowerBound, delegate.lowerBound)
    }

    // breaks-if: `main()` stops deleting the old session cache.
    func testMainDeletesTheOldSessionCache() throws {
        let source = try String(
            contentsOf: Self.rootURL.appendingPathComponent("Sources/ClaudeStats/ClaudeStatsApp.swift"),
            encoding: .utf8)

        let main = try XCTUnwrap(source.range(of: "static func main() {"))
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: main.upperBound..<source.endIndex))

        XCTAssertTrue(source[main.upperBound..<end.lowerBound]
            .contains("\n        LegacyDefaultsMigration.removeLegacySessionCache()"))
    }

    // breaks-if: make_app.sh and the migration name different bundle identifiers, so the packaged app never migrates.
    func testThePackagedAppHasTheIdentifierTheMigrationExpects() throws {
        let script = try String(
            contentsOf: Self.rootURL.appendingPathComponent("make_app.sh"), encoding: .utf8)

        XCTAssertTrue(script.contains(
            "<key>CFBundleIdentifier</key><string>\(LegacyDefaultsMigration.bundleIdentifier)</string>"))
    }
}
