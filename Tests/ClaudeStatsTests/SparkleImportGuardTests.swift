import XCTest

/// Sparkle stays behind one file so the rest of the app, and every test, can
/// be built and run without it.
final class SparkleImportGuardTests: XCTestCase {
    private static let sourcesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // ClaudeStatsTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("Sources", isDirectory: true)

    /// `import Sparkle`, `@_exported import Sparkle`, `import class Sparkle.SPUUpdater`.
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
