import XCTest

/// Sparkle stays behind one file under `Sources/`, so `AppModel` and
/// `ClaudeStatsCore` can be built and run without touching it, and
/// `ClaudeStatsCoreTests` builds without Sparkle at all. The guard scans
/// `Sources/` only. `ClaudeStatsTests` links the app target, so it builds
/// against Sparkle regardless, and an `import Sparkle` under `Tests/` goes
/// unchecked.
final class SparkleImportGuardTests: XCTestCase {
    private static let sourcesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // ClaudeStatsTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("Sources", isDirectory: true)

    /// `import Sparkle`, `@_exported import Sparkle`, `import class Sparkle.SPUUpdater`.
    ///
    /// Known limitation: the pattern reads lines, not Swift. A line starting
    /// with `import Sparkle` inside a `/* ... */` block or a multi-line string
    /// literal counts as an import, so the guard reports a phantom importer
    /// (a loud failure, never a missed import).
    static let importPattern = #"(?m)^\s*(@\w+(\([^)]*\))?\s+)*import\s+(\w+\s+)?Sparkle\b"#

    static func importsSparkle(_ source: String) -> Bool {
        source.range(of: importPattern, options: .regularExpression) != nil
    }

    // breaks-if: a second file under Sources/ imports Sparkle, or `Updater.swift`
    // is renamed or stops importing it.
    func testOnlyUpdaterSwiftImportsSparkle() throws {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: Self.sourcesURL, includingPropertiesForKeys: nil))
        var importers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            if Self.importsSparkle(source) {
                importers.append(url.path.replacingOccurrences(of: Self.sourcesURL.path + "/", with: ""))
            }
        }

        XCTAssertEqual(importers, ["ClaudeStats/Updater.swift"])
    }

    // breaks-if: `importPattern` stops matching an indented, attributed or
    // selective import, so such an import in another file slips past the guard.
    func testTheDetectorSeesEveryFormOfSparkleImport() {
        for line in [
            "import Sparkle",
            "  import Sparkle",
            "@_exported import Sparkle",
            "@preconcurrency import Sparkle",
            "import class Sparkle.SPUUpdater",
            "import Foundation\nimport Sparkle\n",
        ] {
            XCTAssertTrue(Self.importsSparkle(line), line)
        }
    }

    // breaks-if: `importPattern` loses its `\b` or its line-start anchor, so
    // `SparkleKit` or a mention inside a `//` comment counts as an import.
    func testTheDetectorIgnoresOtherModulesAndMentions() {
        for line in [
            "import SparkleKit",
            "import Foundation",
            "// import Sparkle",
            "/// Sparkle is imported only in Updater.swift",
        ] {
            XCTAssertFalse(Self.importsSparkle(line), line)
        }
    }
}
