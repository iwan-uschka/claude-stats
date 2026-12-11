import Foundation
import XCTest

@testable import ClaudeStats

/// ``BuildEnvironment/cacheVersion(info:executableURL:)``, the value a
/// parsed-session cache is tied to. The test process is never a `.app`, so the
/// bundle's `Info.plist` and executable are passed in.
final class BuildEnvironmentTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BuildEnvironmentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeExecutable(modified: Date) throws -> URL {
        let url = directory.appendingPathComponent("ClaudeStats")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data("binary".utf8).write(to: url)
        }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    func testAPackagedBuildCombinesItsVersionWithTheExecutableDate() throws {
        let executable = try makeExecutable(modified: Date(timeIntervalSince1970: 1_000))

        let version = BuildEnvironment.cacheVersion(
            info: ["CFBundleShortVersionString": "0.9.19"],
            executableURL: executable
        )

        XCTAssertEqual(version, "0.9.19-1000.0")
    }

    /// The same executable gives the same value on every launch, so the cache
    /// is reused.
    // breaks-if: cacheVersion includes something that changes between launches
    func testTheSameBuildGivesTheSameValue() throws {
        let executable = try makeExecutable(modified: Date(timeIntervalSince1970: 1_000))
        let info: [String: Any] = ["CFBundleShortVersionString": "0.9.19"]

        XCTAssertEqual(
            BuildEnvironment.cacheVersion(info: info, executableURL: executable),
            BuildEnvironment.cacheVersion(info: info, executableURL: executable)
        )
    }

    /// A rebuild that keeps the marketing version must not reuse the cache
    /// written by the earlier build.
    // breaks-if: cacheVersion drops the executable's modification date for a packaged build
    func testARebuildWithTheSameVersionGivesANewValue() throws {
        let info: [String: Any] = ["CFBundleShortVersionString": "0.9.19"]
        let before = BuildEnvironment.cacheVersion(
            info: info,
            executableURL: try makeExecutable(modified: Date(timeIntervalSince1970: 1_000))
        )
        let after = BuildEnvironment.cacheVersion(
            info: info,
            executableURL: try makeExecutable(modified: Date(timeIntervalSince1970: 2_000))
        )

        XCTAssertNotEqual(before, after)
    }

    /// A dev binary has no `Info.plist` version and is told apart by the date.
    // breaks-if: a missing marketing version stops falling back to "dev"
    func testAMissingVersionFallsBackToDev() throws {
        let executable = try makeExecutable(modified: Date(timeIntervalSince1970: 1_000))

        XCTAssertEqual(BuildEnvironment.cacheVersion(info: nil, executableURL: executable), "dev-1000.0")
        XCTAssertEqual(
            BuildEnvironment.cacheVersion(info: ["CFBundleShortVersionString": 3], executableURL: executable),
            "dev-1000.0"
        )
    }

    /// Without a readable executable date the build can't be told apart from
    /// an earlier one, so each call gives a value no earlier launch wrote.
    // breaks-if: an unreadable executable date falls back to a constant such as "dev-0"
    func testAnUnreadableExecutableDateNeverMatchesAnEarlierLaunch() {
        let missing = directory.appendingPathComponent("does-not-exist")

        for url in [missing, nil] {
            let first = BuildEnvironment.cacheVersion(info: nil, executableURL: url)
            let second = BuildEnvironment.cacheVersion(info: nil, executableURL: url)
            XCTAssertNotEqual(first, second)
            XCTAssertTrue(first.hasPrefix("dev-unknown-"), first)
        }
    }

    /// A different marketing version with the same date is another build.
    // breaks-if: cacheVersion drops the marketing version
    func testAnotherVersionGivesAnotherValue() throws {
        let executable = try makeExecutable(modified: Date(timeIntervalSince1970: 1_000))

        XCTAssertNotEqual(
            BuildEnvironment.cacheVersion(info: ["CFBundleShortVersionString": "0.9.19"], executableURL: executable),
            BuildEnvironment.cacheVersion(info: ["CFBundleShortVersionString": "0.9.20"], executableURL: executable)
        )
    }
}
