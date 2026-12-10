import XCTest
@testable import ClaudeStatsCore

final class CswapSettingsTests: XCTestCase {
    private let home = "/Users/tester"

    private func resolve(_ settings: CswapSettings, executables: Set<String>) -> String? {
        settings.resolvedBinary(homeDirectory: home, isExecutable: { executables.contains($0) })?.path
    }

    // MARK: - Resolution

    func testProbesLocalBinFirst() {
        let found = resolve(CswapSettings(), executables: [
            "/Users/tester/.local/bin/cswap", "/opt/homebrew/bin/cswap",
        ])
        XCTAssertEqual(found, "/Users/tester/.local/bin/cswap")
    }

    func testFallsThroughToHomebrewLocations() {
        XCTAssertEqual(resolve(CswapSettings(), executables: ["/opt/homebrew/bin/cswap"]), "/opt/homebrew/bin/cswap")
        XCTAssertEqual(resolve(CswapSettings(), executables: ["/usr/local/bin/cswap"]), "/usr/local/bin/cswap")
    }

    func testNothingExecutableFoundIsNil() {
        XCTAssertNil(resolve(CswapSettings(), executables: []))
    }

    // breaks-if: `resolvedBinary` ignores `enabled`.
    func testTurnedOffResolvesNothingEvenWhenInstalled() {
        XCTAssertNil(resolve(CswapSettings(enabled: false), executables: ["/Users/tester/.local/bin/cswap"]))
    }

    // breaks-if: a custom path that isn't executable falls back to the
    // defaults, running a binary the user didn't pick.
    func testACustomPathIsTheOnlyOneProbed() {
        let settings = CswapSettings(customPath: "/elsewhere/cswap")
        XCTAssertNil(resolve(settings, executables: ["/Users/tester/.local/bin/cswap"]))
        XCTAssertEqual(resolve(settings, executables: ["/elsewhere/cswap"]), "/elsewhere/cswap")
    }

    func testACustomPathIsTrimmedAndExpandsTilde() {
        let settings = CswapSettings(customPath: "  ~/bin/cswap \n")
        XCTAssertEqual(resolve(settings, executables: ["/Users/tester/bin/cswap"]), "/Users/tester/bin/cswap")
    }

    func testABlankCustomPathMeansAutoDetect() {
        let settings = CswapSettings(customPath: "   ")
        XCTAssertNil(settings.trimmedCustomPath)
        XCTAssertEqual(resolve(settings, executables: ["/usr/local/bin/cswap"]), "/usr/local/bin/cswap")
    }

    func testTildeExpansionBoundaries() {
        XCTAssertEqual(CswapSettings.expandingTilde("~", homeDirectory: home), home)
        XCTAssertEqual(CswapSettings.expandingTilde("~/x", homeDirectory: home), "/Users/tester/x")
        XCTAssertEqual(CswapSettings.expandingTilde("~other/x", homeDirectory: home), "~other/x")
        XCTAssertEqual(CswapSettings.expandingTilde("/a/~/b", homeDirectory: home), "/a/~/b")
    }

    func testTheRealProbeRejectsANonExecutableFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cswap-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("cswap")
        try Data("#!/bin/sh\n".utf8).write(to: file)

        let settings = CswapSettings(customPath: file.path)
        XCTAssertNil(settings.resolvedBinary())

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertEqual(settings.resolvedBinary()?.path, file.path)
    }

    // MARK: - Persistence

    private func makeDefaults(_ name: String = #function) throws -> UserDefaults {
        let suite = "de.bitgrip.claude-stats.tests.cswap.\(name)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    // breaks-if: the absent `enabled` key reads as `false` (the
    // `defaults.bool(forKey:)` default), making the source opt-in.
    func testNothingStoredMeansOnAndAutoDetect() throws {
        XCTAssertEqual(CswapSettings.load(from: try makeDefaults()), CswapSettings(enabled: true, customPath: nil))
    }

    func testSaveAndLoadRoundTrip() throws {
        let defaults = try makeDefaults()
        CswapSettings(enabled: false, customPath: "/x/cswap ").save(to: defaults)
        XCTAssertEqual(CswapSettings.load(from: defaults), CswapSettings(enabled: false, customPath: "/x/cswap "))
    }

    func testSavingABlankPathRemovesIt() throws {
        let defaults = try makeDefaults()
        CswapSettings(customPath: "/x/cswap").save(to: defaults)
        CswapSettings(customPath: "  ").save(to: defaults)
        XCTAssertNil(CswapSettings.load(from: defaults).customPath)
    }
}
