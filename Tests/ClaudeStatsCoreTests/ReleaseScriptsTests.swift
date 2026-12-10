import CryptoKit
import XCTest

/// Runs the real `make_release.sh`, `scripts/appcast_add.sh`,
/// `scripts/changelog_html.sh` and `scripts/verify_sparkle_signature.swift`
/// inside a throwaway git repository, with fake `security`, `sign_update`,
/// `zip` and `make_app.sh`. Nothing here reads a keychain, signs with a real
/// key, builds the app or touches the real repository. The Swift verifier
/// runs for real, against keys made in each test.
final class ReleaseScriptsTests: XCTestCase {
    private var base: URL!
    private var repo: URL!
    private var fakeBin: URL!
    private var log: URL!
    private var securityOutput: URL!
    private var signature: URL!
    private var keychainSecret: URL!

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // ClaudeStatsCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root

    /// What the fake `zip` writes, so a test knows the bytes `sign_update` signs.
    private let zipBytes = Data("ZIPBYTES".utf8)
    private let secret = "PRIVATE-KEY-SENTINEL-do-not-leak"

    /// The key pair the release is "made" with: the public half sits in
    /// `Resources/SparklePublicKey.txt`, the private half signs in the test.
    private var privateKey = Curve25519.Signing.PrivateKey()
    private var publicKeyText: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    private let identityHash = String(repeating: "A", count: 40)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let fm = FileManager.default
        base = fm.temporaryDirectory.appendingPathComponent("ReleaseScriptsTests-\(UUID().uuidString)", isDirectory: true)
        repo = base.appendingPathComponent("repo", isDirectory: true)
        fakeBin = base.appendingPathComponent("bin", isDirectory: true)
        log = base.appendingPathComponent("calls.log")
        securityOutput = base.appendingPathComponent("security-output.txt")
        signature = base.appendingPathComponent("signature.txt")
        keychainSecret = base.appendingPathComponent("keychain-secret.txt")
        try fm.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try Data().write(to: log)
        try Data(secret.utf8).write(to: keychainSecret)
        try writeFakes()
        try identityPresent(true)
        try makeRepo()
        try setSignature(of: zipBytes)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
        try super.tearDownWithError()
    }

    // MARK: - Fakes and the throwaway repo

    private func writeFake(_ name: String, body: String, in directory: URL? = nil) throws {
        let url = (directory ?? fakeBin).appendingPathComponent(name)
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func writeFakes() throws {
        try writeFake("security", body: """
            echo "security $*" >> "$FAKE_LOG"
            cat "$FAKE_SECURITY_OUTPUT"
            """)
        try installSignUpdate()
        // Writes fixed bytes to the archive, so the signature a test makes
        // beforehand is the one `sign_update` "computes".
        try writeFake("zip", body: """
            echo "zip $*" >> "$FAKE_LOG"
            for argument in "$@"; do case "$argument" in *.zip) target="$argument" ;; esac; done
            printf 'ZIPBYTES' > "$target"
            """)
        // The verifier is the real one; the wrapper only records the call.
        try writeFake("swift", body: """
            echo "swift $*" >> "$FAKE_LOG"
            exec /usr/bin/swift "$@"
            """)
    }

    private func installSignUpdate() throws {
        // The fake keeps the "private key" in a file of its own and reads it
        // as the keychain would. The release never sees it.
        try writeFake("sign_update", body: """
            echo "sign_update $*" >> "$FAKE_LOG"
            : "$(cat "$FAKE_KEYCHAIN_SECRET")"
            [ -n "${FAKE_SIGN_FAIL:-}" ] && exit 1
            echo "sparkle:edSignature=\\"$(cat "$FAKE_SIGNATURE")\\" length=\\"8\\""
            """)
    }

    private func removeSignUpdate() throws {
        try FileManager.default.removeItem(at: fakeBin.appendingPathComponent("sign_update"))
    }

    private func identityPresent(_ present: Bool) throws {
        var text = "Policy: Code Signing\n  Matching identities\n"
        if present { text += "  1) \(identityHash) \"Claude Stats Signing\" (CSSMERR_TP_NOT_TRUSTED)\n" }
        text += "     \(present ? 1 : 0) identities found\n"
        try Data(text.utf8).write(to: securityOutput)
    }

    private func setSignature(of data: Data, with key: Curve25519.Signing.PrivateKey? = nil) throws {
        let value = try (key ?? privateKey).signature(for: data).base64EncodedString()
        try Data(value.utf8).write(to: signature)
    }

    private static let changelog = """
        # Changelog

        ## [Unreleased]

        ### Changed
        - Reads `a & b` and <c> faster.
          A wrapped line.

        ## [1.0.0] - 2020-01-01

        ### Added
        - First release.

        """

    /// Stands in for `make_app.sh`: logs its call and environment, then writes
    /// the `Info.plist` Sparkle's checks read.
    private static let makeAppStub = """
        #!/bin/bash
        echo "make_app $* REQUIRE_IDENTITY=${CLAUDE_STATS_REQUIRE_IDENTITY:-}" >> "$FAKE_LOG"
        [ -n "${FAKE_MAKE_APP_FAIL:-}" ] && exit 1
        [ -n "${FAKE_MAKE_APP_NO_APP:-}" ] && exit 0
        mkdir -p ClaudeStats.app/Contents
        KEY=${FAKE_APP_KEY-$(tr -d '[:space:]' < Resources/SparklePublicKey.txt)}
        KEYLINE=""
        [ -n "$KEY" ] && KEYLINE="<key>SUPublicEDKey</key><string>$KEY</string>"
        MIN=${FAKE_MIN_SYSTEM-14.0}
        MINLINE=""
        [ -n "$MIN" ] && MINLINE="<key>LSMinimumSystemVersion</key><string>$MIN</string>"
        cat > ClaudeStats.app/Contents/Info.plist << EOF
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
          <key>CFBundleShortVersionString</key><string>$1</string>
          <key>CFBundleVersion</key><string>${FAKE_BUILD-$1}</string>
          $KEYLINE
          $MINLINE
        </dict></plist>
        EOF
        """

    /// A git repository holding copies of the release scripts, a fake
    /// `make_app.sh`, a valid public key, an empty feed and a changelog with
    /// entries under `[Unreleased]`, committed on `main`.
    private func makeRepo() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: repo.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for file in ["make_release.sh", ".gitignore"] {
            try fm.copyItem(
                at: Self.repoRoot.appendingPathComponent(file), to: repo.appendingPathComponent(file))
        }
        try fm.copyItem(
            at: Self.repoRoot.appendingPathComponent("scripts"), to: repo.appendingPathComponent("scripts"))
        // Not a copy of the committed appcast.xml, which gains an item per release.
        try Data((feed([]) + "\n").utf8).write(to: repo.appendingPathComponent("appcast.xml"))
        try writeFake("make_app.sh", body: "", in: repo)
        try Data(Self.makeAppStub.utf8).write(to: repo.appendingPathComponent("make_app.sh"))
        try Data((publicKeyText + "\n").utf8).write(to: repo.appendingPathComponent("Resources/SparklePublicKey.txt"))
        try Data(Self.changelog.utf8).write(to: repo.appendingPathComponent("CHANGELOG.md"))
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Tester")
        try git("config", "user.email", "tester@example.com")
        try git("add", ".")
        try git("commit", "-q", "-m", "Start")
    }

    // MARK: - Running things

    private struct Result {
        var status: Int32
        var stdout: String
        var stderr: String
        var output: String { stdout + stderr }
    }

    private func environment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = [
            "HOME": base.path,
            "PATH": "\(fakeBin.path):/usr/bin:/bin",
            "FAKE_LOG": log.path,
            "FAKE_SECURITY_OUTPUT": securityOutput.path,
            "FAKE_SIGNATURE": signature.path,
            "FAKE_KEYCHAIN_SECRET": keychainSecret.path,
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_SYSTEM": "/dev/null",
        ]
        env.merge(extra) { _, new in new }
        return env
    }

    private func run(_ executable: String, _ arguments: [String], environment extra: [String: String] = [:]) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = repo
        process.environment = environment(extra)
        // Files, not pipes: a child that fills one pipe while the test reads
        // the other would block forever, and a hang is worse than a failure.
        let outFile = base.appendingPathComponent("stdout-\(UUID().uuidString)")
        let errFile = base.appendingPathComponent("stderr-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: outFile.path, contents: nil)
        FileManager.default.createFile(atPath: errFile.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: outFile)
            try? FileManager.default.removeItem(at: errFile)
        }
        let out = try FileHandle(forWritingTo: outFile)
        let err = try FileHandle(forWritingTo: errFile)
        defer {
            try? out.close()
            try? err.close()
        }
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        let stdout = try Data(contentsOf: outFile)
        let stderr = try Data(contentsOf: errFile)
        return Result(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self))
    }

    private func makeRelease(_ version: String = "1.2.3", environment extra: [String: String] = [:]) throws -> Result {
        try run("/bin/bash", [repo.appendingPathComponent("make_release.sh").path, version], environment: extra)
    }

    private func appcastAdd(_ tag: String? = "v1.2.3") throws -> Result {
        try run("/bin/bash", [repo.appendingPathComponent("scripts/appcast_add.sh").path] + (tag.map { [$0] } ?? []))
    }

    private func changelogHTML(_ changelog: String, version: String) throws -> Result {
        let file = base.appendingPathComponent("changelog.md")
        try Data(changelog.utf8).write(to: file)
        return try run("/bin/bash", [repo.appendingPathComponent("scripts/changelog_html.sh").path, file.path, version])
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = try run("/usr/bin/git", arguments)
        XCTAssertEqual(result.status, 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func calls(_ tool: String) throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
            .filter { $0 == tool || $0.hasPrefix(tool + " ") }
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: repo.appendingPathComponent(path).path)
    }

    // MARK: - Appcast text

    private let emptySignature = String(repeating: "A", count: 86) + "=="

    private func item(version: String = "1.2.3", build: String? = nil, signature: String? = nil) -> String {
        """
            <item>
              <title>Version \(version)</title>
              <pubDate>Thu, 2 Jan 2020 03:04:05 +0100</pubDate>
              <sparkle:version>\(build ?? version)</sparkle:version>
              <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <description><![CDATA[
            <p>Notes</p>
              ]]></description>
              <enclosure url="https://example.com/\(version).zip" length="8" type="application/octet-stream" sparkle:edSignature="\(signature ?? emptySignature)"/>
            </item>
        """
    }

    private func feed(_ items: [String]) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>Claude Stats</title>
        \(items.map { $0 + "\n" }.joined())  </channel>
        </rss>
        """
    }

    private func writeAppcast(_ text: String) throws {
        try Data((text + "\n").utf8).write(to: repo.appendingPathComponent("appcast.xml"))
        try git("add", "appcast.xml")
        try git("commit", "-q", "-m", "Feed")
    }

    private func writeItem(_ text: String, tag: String = "v1.2.3") throws {
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent("build"), withIntermediateDirectories: true)
        try Data((text + "\n").utf8).write(
            to: repo.appendingPathComponent("build/ClaudeStats-\(tag)-appcast-item.xml"))
    }

    private func wellFormed(_ text: String) throws -> Bool {
        let file = base.appendingPathComponent("check.xml")
        try Data(text.utf8).write(to: file)
        return try run("/usr/bin/xmllint", ["--noout", file.path]).status == 0
    }

    // MARK: - Assertions shared by the refusals

    /// A refusal before the first change: nothing committed, tagged, stamped
    /// or built, no signing and no verification run.
    private func assertNothingChanged(_ result: Result, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(result.status, 1, result.output, file: file, line: line)
        XCTAssertFalse(try git("log", "--format=%s").contains("Release 1.2.3"), file: file, line: line)
        XCTAssertEqual(try git("tag"), "", file: file, line: line)
        XCTAssertEqual(try read("CHANGELOG.md"), Self.changelog, file: file, line: line)
        XCTAssertFalse(exists("CHANGELOG.md.bak"), file: file, line: line)
        XCTAssertEqual(try calls("make_app"), [], file: file, line: line)
        XCTAssertEqual(try calls("sign_update"), [], file: file, line: line)
        XCTAssertEqual(try calls("swift"), [], file: file, line: line)
        XCTAssertEqual(try calls("zip"), [], file: file, line: line)
    }

    /// A failure after the commit: the commit, the tag, the stamp and the
    /// release files are gone.
    private func assertUndone(_ result: Result, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(result.status, 1, result.output, file: file, line: line)
        XCTAssertFalse(try git("log", "--format=%s").contains("Release 1.2.3"), file: file, line: line)
        XCTAssertEqual(try git("tag"), "", file: file, line: line)
        XCTAssertEqual(try git("status", "--porcelain"), "", file: file, line: line)
        XCTAssertEqual(try read("CHANGELOG.md"), Self.changelog, file: file, line: line)
        XCTAssertFalse(exists("CHANGELOG.md.bak"), file: file, line: line)
        XCTAssertFalse(exists("ClaudeStats-v1.2.3.zip"), file: file, line: line)
        XCTAssertFalse(exists("ClaudeStats-v1.2.3.zip.sha256"), file: file, line: line)
        XCTAssertFalse(exists("build/ClaudeStats-v1.2.3-appcast-item.xml"), file: file, line: line)
        XCTAssertTrue(result.stdout.contains("CHANGELOG.md restored"), result.stdout, file: file, line: line)
    }

    // MARK: - The committed appcast.xml

    private func committedAppcast() throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent("appcast.xml"), encoding: .utf8)
    }

    /// `text` without the lines of its `<item>` elements.
    private func withoutItems(_ text: String) -> String {
        var inItem = false
        return text.components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "<item>" { inItem = true }
            defer { if trimmed == "</item>" { inItem = false } }
            return !inItem
        }.joined(separator: "\n")
    }

    func testTheCommittedAppcastIsAnRSSFeedWithTheSparkleNamespace() throws {
        let text = try committedAppcast()

        XCTAssertTrue(try wellFormed(text))
        XCTAssertTrue(text.contains("<rss version=\"2.0\""), text)
        XCTAssertTrue(text.contains("xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\""), text)
        XCTAssertTrue(text.contains("<title>Claude Stats</title>"), text)
    }

    // breaks-if: the empty feed text inside appcast_add.sh and the committed
    // appcast.xml drift apart outside its items, so a first run without the
    // file starts from a different feed than the committed one.
    func testAMissingAppcastStartsFromTheCommittedText() throws {
        try writeItem(item())
        try FileManager.default.removeItem(at: repo.appendingPathComponent("appcast.xml"))

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        let created = try read("appcast.xml")
        XCTAssertTrue(created.contains("<sparkle:version>1.2.3</sparkle:version>"), created)
        XCTAssertEqual(withoutItems(created), withoutItems(try committedAppcast()))
    }

    // MARK: - make_release.sh: checks before the first change

    // breaks-if: make_release.sh stops requiring a strict x.y.z version, so
    // "0.1" stamps the changelog but make_app.sh ships the previous version.
    func testAMissingOrMalformedVersionStopsTheReleaseBeforeAnyChange() throws {
        for version in ["", "0.1", "1.2.3.4", "v1.2.3", "1.2.x"] {
            let result = try makeRelease(version)

            try assertNothingChanged(result)
            XCTAssertTrue(
                result.stdout.contains(version.isEmpty ? "version required" : "version must be x.y.z"),
                "\(version): \(result.stdout)")
        }
    }

    // breaks-if: make_release.sh drops its clean-tree check, so a stray file
    // ends up in the zip of a release whose commit does not hold it.
    func testADirtyTreeStopsTheReleaseBeforeAnyChange() throws {
        try Data("stray\n".utf8).write(to: repo.appendingPathComponent("stray.txt"))

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("working tree is not clean"), result.stdout)
    }

    // breaks-if: make_release.sh drops its existing-tag check, so a second
    // run stamps and commits before `git tag` fails.
    func testAnExistingTagStopsTheReleaseBeforeAnyChange() throws {
        try git("tag", "v1.2.3")
        let head = try git("rev-parse", "HEAD")

        let result = try makeRelease()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stdout.contains("tag v1.2.3 already exists"), result.stdout)
        XCTAssertEqual(try git("rev-parse", "HEAD"), head)
        XCTAssertEqual(try git("rev-parse", "v1.2.3^{commit}"), head)
        XCTAssertEqual(try read("CHANGELOG.md"), Self.changelog)
        XCTAssertEqual(try calls("make_app"), [])
    }

    // breaks-if: make_release.sh drops its empty-[Unreleased] check, so a
    // release ships with no notes.
    func testAnEmptyUnreleasedSectionStopsTheReleaseBeforeAnyChange() throws {
        let changelog = "# Changelog\n\n## [Unreleased]\n\n## [1.0.0] - 2020-01-01\n\n- First release.\n"
        try Data(changelog.utf8).write(to: repo.appendingPathComponent("CHANGELOG.md"))
        try git("commit", "-q", "-am", "Empty Unreleased")
        let head = try git("rev-parse", "HEAD")

        let result = try makeRelease()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stdout.contains("[Unreleased] section in CHANGELOG.md is empty"), result.stdout)
        XCTAssertEqual(try git("rev-parse", "HEAD"), head)
        XCTAssertEqual(try git("tag"), "")
        XCTAssertEqual(try read("CHANGELOG.md"), changelog)
        XCTAssertEqual(try calls("make_app"), [])
    }

    // breaks-if: the key check in make_release.sh moves below the changelog
    // stamp, or a missing key file (exit 2) stops being an error there.
    func testAMissingPublicKeyFileStopsTheReleaseBeforeAnyChange() throws {
        try FileManager.default.removeItem(at: repo.appendingPathComponent("Resources/SparklePublicKey.txt"))
        try git("commit", "-q", "-am", "Drop key")

        let result = try makeRelease()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stdout.contains("missing or empty"), result.stdout)
        XCTAssertTrue(result.stdout.contains("generate_keys --account claude-stats"), result.stdout)
        XCTAssertEqual(try calls("make_app"), [])
        XCTAssertEqual(try git("tag"), "")
        XCTAssertEqual(try read("CHANGELOG.md"), Self.changelog)
    }

    // breaks-if: make_release.sh drops its branch check, so a release from a
    // branch (or a detached HEAD) checks a feed the app never reads.
    func testAReleaseOffMainIsRefusedBeforeAnyChange() throws {
        try git("checkout", "-q", "-b", "feature")
        let onBranch = try makeRelease()
        try assertNothingChanged(onBranch)
        XCTAssertTrue(onBranch.stdout.contains("on 'feature'"), onBranch.stdout)

        try git("checkout", "-q", "--detach")
        let detached = try makeRelease()
        try assertNothingChanged(detached)
        XCTAssertTrue(detached.stdout.contains("a release is cut on main"), detached.stdout)
    }

    // breaks-if: make_release.sh stops running `sparkle_public_key.sh`, or
    // lets exit 1 (a malformed key) through.
    func testAMalformedPublicKeyFileStopsTheReleaseBeforeAnyChange() throws {
        try Data("not a key\n".utf8).write(to: repo.appendingPathComponent("Resources/SparklePublicKey.txt"))
        try git("commit", "-q", "-am", "Bad key")

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stderr.contains("not a Sparkle public key"), result.stderr)
    }

    // breaks-if: make_release.sh ignores CLAUDE_STATS_SPARKLE_KEY_FILE and
    // reads Resources/SparklePublicKey.txt regardless.
    func testThePublicKeyFileCanBeChosenByEnvironment() throws {
        let other = base.appendingPathComponent("other-key.txt")
        try Data("not a key\n".utf8).write(to: other)

        let result = try makeRelease(environment: ["CLAUDE_STATS_SPARKLE_KEY_FILE": other.path])

        try assertNothingChanged(result)
        XCTAssertTrue(result.stderr.contains("not a Sparkle public key"), result.stderr)
    }

    // breaks-if: make_release.sh drops its `signing_identity.sh` check, so a
    // release without the certificate goes on to build.
    func testAMissingSigningIdentityStopsTheReleaseAndBuildsNothing() throws {
        try identityPresent(false)

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("Claude Stats Signing"), result.stdout)
        XCTAssertTrue(result.stdout.contains("never signs ad hoc"), result.stdout)
    }

    // breaks-if: make_release.sh stops checking that `sign_update` exists
    // before it changes anything, so the release fails after the build.
    func testAMissingSignUpdateStopsTheReleaseBeforeAnyChange() throws {
        try removeSignUpdate()

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("sign_update not found"), result.stdout)
    }

    // breaks-if: make_release.sh ignores CLAUDE_STATS_SIGN_UPDATE or accepts a
    // path that is not an executable file.
    func testASignUpdatePathThatIsNotExecutableStopsTheRelease() throws {
        let result = try makeRelease(environment: ["CLAUDE_STATS_SIGN_UPDATE": base.appendingPathComponent("nothing").path])

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("sign_update not found"), result.stdout)
    }

    func testSignUpdateCanBeChosenByEnvironment() throws {
        try removeSignUpdate()
        let elsewhere = base.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try writeFake("tool", body: """
            echo "elsewhere $*" >> "$FAKE_LOG"
            echo "sparkle:edSignature=\\"$(cat "$FAKE_SIGNATURE")\\" length=\\"8\\""
            """, in: elsewhere)

        let result = try makeRelease(environment: ["CLAUDE_STATS_SIGN_UPDATE": elsewhere.appendingPathComponent("tool").path])

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try calls("elsewhere"), ["elsewhere --account claude-stats ClaudeStats-v1.2.3.zip"])
    }

    // breaks-if: the feed check in make_release.sh is removed, so a release
    // that Sparkle would treat as a downgrade is built, signed and published
    // before `appcast_add.sh` refuses it.
    func testAReleaseThatIsNotNewerThanTheFeedIsRefusedBeforeAnyChange() throws {
        // Equal and lower; the next test covers a numeric (not text) comparison.
        for newest in ["1.2.3", "2.0.0"] {
            try writeAppcast(feed([item(version: newest)]))

            let result = try makeRelease()

            try assertNothingChanged(result)
            XCTAssertTrue(result.stdout.contains("not higher than the newest item"), result.stdout)
        }
    }

    // breaks-if: the build comparison orders numbers as text, so 0.9.10 looks
    // older than 0.9.9 and a valid release is refused.
    func testBuildNumbersCompareAsNumbersNotText() throws {
        try writeAppcast(feed([item(version: "0.9.9")]))

        let result = try makeRelease("0.9.10")

        XCTAssertEqual(result.status, 0, result.output)
    }

    // breaks-if: make_release.sh stops refusing a malformed appcast.xml
    // before it makes changes.
    func testAMalformedFeedStopsTheReleaseBeforeAnyChange() throws {
        try writeAppcast("<rss><channel>")

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("not well-formed"), result.stdout)
    }

    // breaks-if: appcast_newest_build in appcast_lib.sh skips an item with an
    // empty sparkle:version, so the feed looks empty and a downgrade passes.
    func testAFeedItemWithAnEmptyBuildNumberStopsTheReleaseBeforeAnyChange() throws {
        try writeAppcast(feed([item(version: "9.0.0", build: "")]))

        let result = try makeRelease()

        try assertNothingChanged(result)
        XCTAssertTrue(result.stdout.contains("non-numeric build number"), result.stdout)
    }

    // breaks-if: appcast_newest_build in appcast_lib.sh stops refusing a
    // non-numeric build already in the feed, so the release compares against
    // an arbitrary item or skips the bad one.
    func testANonNumericBuildInTheFeedStopsTheReleaseBeforeAnyChange() throws {
        for build in ["abc", "1.2.3-beta"] {
            try writeAppcast(feed([item(version: "1.0.0", build: build)]))

            let result = try makeRelease()

            try assertNothingChanged(result)
            XCTAssertTrue(result.stdout.contains("non-numeric build number"), "\(build): \(result.stdout)")
        }
    }

    // MARK: - make_release.sh: a full run

    func testAReleaseCommitsTagsBuildsSignsAndWritesTheItem() throws {
        let result = try makeRelease(environment: ["GIT_COMMITTER_DATE": "2020-01-02T03:04:05+0100"])

        XCTAssertEqual(result.status, 0, result.output)
        // The commit and the tag.
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "Release 1.2.3")
        XCTAssertEqual(try git("rev-parse", "v1.2.3^{commit}"), try git("rev-parse", "HEAD"))
        XCTAssertTrue(try read("CHANGELOG.md").contains("## [1.2.3] - "))
        XCTAssertTrue(try read("CHANGELOG.md").contains("## [Unreleased]"))
        XCTAssertEqual(try git("status", "--porcelain"), "")
        // The app is built with the identity required.
        XCTAssertEqual(try calls("make_app"), ["make_app 1.2.3 REQUIRE_IDENTITY=1"])
        // The archive and its checksum.
        XCTAssertEqual(try Data(contentsOf: repo.appendingPathComponent("ClaudeStats-v1.2.3.zip")), zipBytes)
        XCTAssertTrue(exists("ClaudeStats-v1.2.3.zip.sha256"))
        // The item.
        let text = try read("build/ClaudeStats-v1.2.3-appcast-item.xml")
        XCTAssertTrue(text.contains("<title>Version 1.2.3</title>"), text)
        XCTAssertTrue(text.contains("<pubDate>Thu, 2 Jan 2020 03:04:05 +0100</pubDate>"), text)
        XCTAssertTrue(text.contains("<sparkle:version>1.2.3</sparkle:version>"), text)
        XCTAssertTrue(text.contains("<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>"), text)
        XCTAssertTrue(text.contains("<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>"), text)
        XCTAssertTrue(
            text.contains("url=\"https://github.com/iwan-uschka/claude-stats/releases/download/v1.2.3/ClaudeStats-v1.2.3.zip\""),
            text)
        XCTAssertTrue(text.contains("length=\"8\""), text)
        XCTAssertTrue(text.contains("type=\"application/octet-stream\""), text)
        // CryptoKit signs with fresh randomness, so compare with the signature the fake returned.
        let expected = try String(contentsOf: signature, encoding: .utf8)
        XCTAssertTrue(text.contains("sparkle:edSignature=\"\(expected)\""), text)
        XCTAssertTrue(text.contains("<![CDATA["), text)
        XCTAssertTrue(text.contains("<h3>Changed</h3>"), text)
        XCTAssertTrue(text.contains("<ul>"), text)
        // `&`, `<` and `>` of the changelog entry are escaped, the backtick pair is code.
        XCTAssertTrue(text.contains("<li>Reads <code>a &amp; b</code> and &lt;c&gt; faster. A wrapped line.</li>"), text)
        XCTAssertFalse(text.contains("and <c>"), text)
        // The item is XML once the sparkle prefix is bound.
        XCTAssertTrue(try wellFormed(feed([text.trimmingCharacters(in: .newlines)])), text)
    }

    // breaks-if: make_release.sh takes pubDate from `date` instead of the
    // release commit's committer date.
    func testThePublicationDateIsTheReleaseCommitsCommitterDateNotTheClock() throws {
        let result = try makeRelease(environment: ["GIT_COMMITTER_DATE": "2001-02-03T04:05:06-0700"])

        XCTAssertEqual(result.status, 0, result.output)
        let text = try read("build/ClaudeStats-v1.2.3-appcast-item.xml")
        XCTAssertTrue(text.contains("<pubDate>Sat, 3 Feb 2001 04:05:06 -0700</pubDate>"), text)
    }

    func testTheNextStepsListTheAppcastStepAfterTheReleaseCommand() throws {
        let result = try makeRelease()

        let release = try XCTUnwrap(result.stdout.range(of: "gh release create v1.2.3"))
        let appcast = try XCTUnwrap(result.stdout.range(of: "bash scripts/appcast_add.sh v1.2.3"))
        XCTAssertLessThan(release.upperBound, appcast.lowerBound)
        // The release script commits nothing for the appcast.
        XCTAssertFalse(result.stdout.contains("git add appcast.xml"), result.stdout)
    }

    // breaks-if: the call to `sign_update` drops `--account claude-stats` (and
    // so signs with the shared default entry), gains an argument such as
    // `-s <key>` or `--ed-key-file`, or the key reaches the output or a file
    // in the repo. The fakes log arguments only, so a key handed over through
    // the environment or stdin is outside what this test sees.
    func testThePrivateKeyAppearsInNoToolsArgumentsAndNoOutput() throws {
        let result = try makeRelease()

        XCTAssertEqual(result.status, 0, result.output)
        // The only place a key can enter is sign_update's own keychain read.
        XCTAssertEqual(try calls("sign_update"), ["sign_update --account claude-stats ClaudeStats-v1.2.3.zip"])
        let everyCall = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(everyCall.contains(secret), everyCall)
        XCTAssertFalse(result.output.contains(secret), result.output)
        XCTAssertFalse(try read("build/ClaudeStats-v1.2.3-appcast-item.xml").contains(secret))
        XCTAssertFalse(try read("CHANGELOG.md").contains(secret))
        // No file in the repo holds the key as plain bytes (git compresses
        // its objects, so inside .git this sees the index, refs and logs).
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: repo, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator {
            guard let data = try? Data(contentsOf: url) else { continue }  // directories
            XCTAssertNil(data.range(of: Data(secret.utf8)), url.path)
        }
        // The signature is checked with the public key, by the real verifier.
        let verifier = try calls("swift")
        XCTAssertEqual(verifier.count, 1, "\(verifier)")
        XCTAssertTrue(verifier[0].contains("verify_sparkle_signature.swift \(publicKeyText) "), verifier[0])
    }

    // MARK: - make_release.sh: refusals after the build, each undone

    // breaks-if: the trap in make_release.sh stops undoing the commit, the
    // tag or the stamped changelog when the build fails.
    func testAFailedBuildUndoesTheCommitTheTagAndTheStamp() throws {
        let result = try makeRelease(environment: ["FAKE_MAKE_APP_FAIL": "1"])

        try assertUndone(result)
        XCTAssertEqual(try calls("sign_update"), [])
    }

    // breaks-if: make_release.sh stops checking that ClaudeStats.app exists
    // after make_app.sh, so a build that exited 0 without an app goes on to
    // PlistBuddy and zip.
    func testABuildThatLeavesNoAppIsRefusedAndUndone() throws {
        let result = try makeRelease(environment: ["FAKE_MAKE_APP_NO_APP": "1"])

        try assertUndone(result)
        XCTAssertTrue(result.stdout.contains("ClaudeStats.app not found"), result.stdout)
        XCTAssertEqual(try calls("zip"), [])
        XCTAssertEqual(try calls("sign_update"), [])
    }

    // breaks-if: the trap in make_release.sh only resets the index after a
    // commit that succeeded, so a refused commit leaves the stamp staged.
    func testARefusedCommitLeavesNothingStaged() throws {
        let hooks = repo.appendingPathComponent(".git/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        try writeFake("pre-commit", body: "exit 1", in: hooks)

        let result = try makeRelease()

        try assertUndone(result)
        XCTAssertEqual(try git("diff", "--cached", "--name-only"), "")
        XCTAssertEqual(try calls("make_app"), [])
    }

    // breaks-if: the 88-character check on the signature in make_release.sh
    // is removed or loosened, so a truncated signature ends up in the feed.
    func testASignatureOfTheWrongLengthIsRefusedAndUndone() throws {
        let valid = try privateKey.signature(for: zipBytes).base64EncodedString()
        for bad in [String(valid.dropLast(4)) + "==", valid + "A", "", String(repeating: "A", count: 86) + "=!"] {
            try Data(bad.utf8).write(to: signature)

            let result = try makeRelease()

            try assertUndone(result)
            XCTAssertTrue(result.stdout.contains("88-character"), "\(bad.count): \(result.stdout)")
            XCTAssertEqual(try calls("swift"), [], "\(bad.count)")
            try Data().write(to: log)
        }
    }

    // breaks-if: make_release.sh stops verifying against
    // Resources/SparklePublicKey.txt (for instance trusts `sign_update
    // --verify`), so a signature made with another key ships.
    func testASignatureMadeWithAnotherKeyIsRefusedAndUndone() throws {
        try setSignature(of: zipBytes, with: Curve25519.Signing.PrivateKey())

        let result = try makeRelease()

        try assertUndone(result)
        XCTAssertTrue(result.stdout.contains("does not verify"), result.stdout)
        XCTAssertTrue(result.stderr.contains("does not match"), result.stderr)
    }

    // breaks-if: the verification in make_release.sh checks something other
    // than the bytes of the zip it ships.
    func testASignatureOfOtherBytesThanTheZipIsRefusedAndUndone() throws {
        try setSignature(of: Data("ZIPBYTES, changed".utf8))

        let result = try makeRelease()

        try assertUndone(result)
        XCTAssertTrue(result.stdout.contains("does not verify"), result.stdout)
    }

    // breaks-if: a non-zero exit of `sign_update` stops failing the release.
    func testAFailingSignUpdateIsRefusedAndUndone() throws {
        let result = try makeRelease(environment: ["FAKE_SIGN_FAIL": "1"])

        try assertUndone(result)
        XCTAssertTrue(result.stdout.contains("sign_update failed"), result.stdout)
        XCTAssertEqual(try calls("swift"), [])
    }

    // breaks-if: make_release.sh stops comparing the built app's
    // SUPublicEDKey with the key file, so an app that cannot verify the
    // update (another key, or none) ships.
    func testABuiltAppWithAnotherPublicKeyIsRefusedBeforeSigning() throws {
        for appKey in [Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString(), ""] {
            let result = try makeRelease(environment: ["FAKE_APP_KEY": appKey])

            try assertUndone(result)
            XCTAssertTrue(result.stdout.contains("SUPublicEDKey"), result.stdout)
            XCTAssertEqual(try calls("sign_update"), [])
            try Data().write(to: log)
        }
    }

    // breaks-if: make_release.sh stops checking that CFBundleVersion is
    // numeric, so a build number Sparkle cannot order reaches the feed.
    func testANonNumericBuildNumberIsRefusedAndUndone() throws {
        for build in ["abc", "1.2.3-beta", "1..2", ""] {
            let result = try makeRelease(environment: ["FAKE_BUILD": build])

            try assertUndone(result)
            XCTAssertTrue(result.stdout.contains("not numeric"), "'\(build)': \(result.stdout)")
            XCTAssertEqual(try calls("sign_update"), [], build)
            try Data().write(to: log)
        }
    }

    // breaks-if: the post-build feed check in make_release.sh reads the
    // version argument instead of the built app's CFBundleVersion.
    func testABuiltBuildNumberNotAboveTheFeedIsRefusedAndUndone() throws {
        try writeAppcast(feed([item(version: "1.0.0")]))

        for build in ["1.0.0", "0.9.9"] {
            let result = try makeRelease(environment: ["FAKE_BUILD": build])

            try assertUndone(result)
            XCTAssertTrue(result.stdout.contains("not higher than the newest item"), "\(build): \(result.stdout)")
            XCTAssertEqual(try calls("sign_update"), [], build)
            try Data().write(to: log)
        }
    }

    // breaks-if: make_release.sh stops comparing the app's
    // CFBundleShortVersionString with the version being released.
    func testABuiltAppOfAnotherVersionIsRefusedAndUndone() throws {
        try writeFake("make_app.sh", body: "", in: repo)
        try Data(Self.makeAppStub.replacingOccurrences(
            of: "<string>$1</string>\n  <key>CFBundleVersion", with: "<string>9.9.9</string>\n  <key>CFBundleVersion").utf8)
            .write(to: repo.appendingPathComponent("make_app.sh"))
        try git("commit", "-q", "-am", "Wrong version")
        let start = try git("log", "--format=%s")

        let result = try makeRelease()

        try assertUndone(result)
        XCTAssertTrue(result.stdout.contains("says version 9.9.9"), result.stdout)
        XCTAssertEqual(try git("log", "--format=%s"), start)
    }

    // breaks-if: make_release.sh writes a fixed minimumSystemVersion into the
    // item instead of the built app's LSMinimumSystemVersion.
    func testTheMinimumSystemVersionComesFromTheBuiltApp() throws {
        let result = try makeRelease(environment: ["FAKE_MIN_SYSTEM": "15.1"])

        XCTAssertEqual(result.status, 0, result.output)
        let text = try read("build/ClaudeStats-v1.2.3-appcast-item.xml")
        XCTAssertTrue(text.contains("<sparkle:minimumSystemVersion>15.1</sparkle:minimumSystemVersion>"), text)
    }

    // breaks-if: make_release.sh stops checking LSMinimumSystemVersion, so an
    // item with an empty or bogus minimumSystemVersion reaches the feed.
    func testAMissingOrMalformedMinimumSystemVersionIsRefusedAndUndone() throws {
        for minimum in ["", "fourteen"] {
            let result = try makeRelease(environment: ["FAKE_MIN_SYSTEM": minimum])

            try assertUndone(result)
            XCTAssertTrue(result.stdout.contains("LSMinimumSystemVersion"), "'\(minimum)': \(result.stdout)")
            XCTAssertEqual(try calls("sign_update"), [], minimum)
            try Data().write(to: log)
        }
    }

    // breaks-if: make_release.sh stops running xmllint on the item, so an
    // item with a character XML forbids reaches `appcast_add.sh`.
    func testAnItemThatIsNotWellFormedXMLIsRefusedAndUndone() throws {
        // A form feed is not a legal XML character, even inside CDATA.
        let changelog = Self.changelog.replacingOccurrences(of: "A wrapped line.", with: "A wrapped\u{0C} line.")
        try Data(changelog.utf8).write(to: repo.appendingPathComponent("CHANGELOG.md"))
        try git("commit", "-q", "-am", "Form feed")

        let result = try makeRelease()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stdout.contains("not well-formed XML"), result.stdout)
        XCTAssertEqual(try git("tag"), "")
        XCTAssertEqual(try read("CHANGELOG.md"), changelog)
        XCTAssertFalse(exists("build/ClaudeStats-v1.2.3-appcast-item.xml"))
        XCTAssertFalse(exists("ClaudeStats-v1.2.3.zip"))
        XCTAssertEqual(try git("status", "--porcelain"), "")
    }

    // MARK: - changelog_html.sh

    func testHeadingsEntriesAndCodeBecomeHTML() throws {
        let result = try changelogHTML(
            """
            ## [Unreleased]

            ## [2.0.0] - 2020-01-01

            ### Added
            - One with `code`.
            - Two.

            ### Fixed
            - Three.

            ## [1.0.0] - 2019-01-01

            ### Added
            - Old.
            """, version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            result.stdout,
            """
            <h3>Added</h3>
            <ul>
            <li>One with <code>code</code>.</li>
            <li>Two.</li>
            </ul>
            <h3>Fixed</h3>
            <ul>
            <li>Three.</li>
            </ul>

            """)
    }

    // breaks-if: changelog_html.sh stops escaping `&`, `<` or `>`, or
    // escapes after it makes <code>, so the description breaks the feed or
    // shows tags as markup.
    func testAmpersandsAndAngleBracketsAreEscapedEvenInsideCode() throws {
        let result = try changelogHTML(
            "## [2.0.0] - x\n### Fixed\n- a & b, x < y > z, and `<b> & </b>`.\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.stdout.contains("a &amp; b, x &lt; y &gt; z, and <code>&lt;b&gt; &amp; &lt;/b&gt;</code>."), result.stdout)
        XCTAssertFalse(result.stdout.contains("]]>"))
    }

    // breaks-if: changelog_html.sh turns a lone backtick (or an empty pair)
    // into an unclosed <code> element.
    func testAnUnpairedBacktickStaysLiteral() throws {
        let result = try changelogHTML("## [2.0.0] - x\n- a ` b\n- c `` d\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.stdout.contains("<code>"), result.stdout)
        XCTAssertTrue(result.stdout.contains("<li>a ` b</li>"), result.stdout)
    }

    // breaks-if: changelog_html.sh keeps only the first backtick of an empty
    // pair literal, so the second one opens a span with the next backtick.
    func testAnEmptyBacktickPairLeavesTheNextSpanIntact() throws {
        let result = try changelogHTML("## [2.0.0] - x\n- a `` b `c`\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.stdout, "<ul>\n<li>a `` b <code>c</code></li>\n</ul>\n")
    }

    // breaks-if: the continuation rule in changelog_html.sh is removed or no
    // longer joins with a single space.
    func testAWrappedEntryJoinsIntoOneListItem() throws {
        let result = try changelogHTML("## [2.0.0] - x\n### Fixed\n- first\n    second `c`\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.stdout, "<h3>Fixed</h3>\n<ul>\n<li>first second <code>c</code></li>\n</ul>\n")
    }

    // breaks-if: changelog_html.sh drops a line that is neither a heading nor
    // an entry, or stops escaping it, instead of printing it as a <p>.
    func testAPlainLineBecomesAnEscapedParagraph() throws {
        let result = try changelogHTML("## [2.0.0] - x\nPlain & `text`.\n- one\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.stdout, "<p>Plain &amp; <code>text</code>.</p>\n<ul>\n<li>one</li>\n</ul>\n")
    }

    // breaks-if: changelog_html.sh reads past the next `## [` heading or
    // matches a version that merely starts the same (1.0.1 for 1.0.10).
    func testOnlyTheRequestedVersionsSectionIsUsed() throws {
        let result = try changelogHTML(
            "## [1.0.10] - x\n- ten\n\n## [1.0.1] - x\n- one\n\n## [1.0.0] - x\n- zero\n", version: "1.0.1")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.stdout, "<ul>\n<li>one</li>\n</ul>\n")
    }

    // breaks-if: changelog_html.sh prints nothing and exits 0 for a version
    // with no section or no entries, so the item ships with an empty description.
    func testAMissingOrEmptySectionIsAnError() throws {
        for changelog in [
            "## [1.0.0] - x\n- a\n", "## [2.0.0] - x\n\n## [1.0.0] - x\n- a\n", "",
            // breaks-if: changelog_html.sh counts a `###` heading as an entry,
            // so a section with headings only ships an item without notes.
            "## [2.0.0] - x\n### Added\n\n### Fixed\n## [1.0.0] - x\n- a\n",
        ] {
            let result = try changelogHTML(changelog, version: "2.0.0")

            XCTAssertEqual(result.status, 1, changelog)
            XCTAssertEqual(result.stdout, "", changelog)
            XCTAssertTrue(result.stderr.contains("no entries under '## [2.0.0]'"), result.stderr)
        }
    }

    // breaks-if: changelog_html.sh drops its `${1:?}`/`${2:?}` guards, so a
    // missing argument reads stdin or prints an empty description.
    func testAMissingArgumentIsAUsageError() throws {
        let script = repo.appendingPathComponent("scripts/changelog_html.sh").path
        let file = base.appendingPathComponent("changelog.md")
        try Data("## [2.0.0] - x\n- a\n".utf8).write(to: file)
        for arguments in [[script], [script, file.path], [script, "", "2.0.0"]] {
            let result = try run("/bin/bash", arguments)

            XCTAssertNotEqual(result.status, 0, "\(arguments): \(result.output)")
            XCTAssertEqual(result.stdout, "", "\(arguments)")
            XCTAssertTrue(result.stderr.contains("usage: changelog_html.sh"), result.stderr)
        }
    }

    // breaks-if: the bullet rule in changelog_html.sh stops matching an
    // indented `- `, so a nested entry joins its parent's text instead.
    func testANestedBulletBecomesASiblingListItem() throws {
        let result = try changelogHTML("## [2.0.0] - x\n- parent\n  - child\n- next\n", version: "2.0.0")

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.stdout, "<ul>\n<li>parent</li>\n<li>child</li>\n<li>next</li>\n</ul>\n")
    }

    // MARK: - appcast_add.sh

    private func addedItems(in text: String) -> [String] {
        text.components(separatedBy: "\n").filter { $0.contains("<sparkle:version>") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    func testTheItemGoesFirstAndNothingIsCommittedOrPushed() throws {
        try writeAppcast(feed([item(version: "1.0.0")]))
        try writeItem(item())
        let head = try git("rev-parse", "HEAD")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        let text = try read("appcast.xml")
        XCTAssertEqual(
            addedItems(in: text), ["<sparkle:version>1.2.3</sparkle:version>", "<sparkle:version>1.0.0</sparkle:version>"])
        XCTAssertTrue(try wellFormed(text))
        // The channel title stays ahead of the items.
        XCTAssertLessThan(try XCTUnwrap(text.range(of: "<title>Claude Stats</title>")).lowerBound,
                          try XCTUnwrap(text.range(of: "<item>")).lowerBound)
        // Printed, not run.
        XCTAssertTrue(result.stdout.contains("git commit -m 'Appcast: 1.2.3'"), result.stdout)
        XCTAssertTrue(result.stdout.contains("git push"), result.stdout)
        XCTAssertEqual(try git("rev-parse", "HEAD"), head)
        XCTAssertEqual(try git("status", "--porcelain"), "M appcast.xml")
        // The temporary file next to appcast.xml is gone, and the mode is a plain file's.
        XCTAssertEqual(try git("status", "--porcelain", "--ignored", "--untracked-files=all", "--", "appcast.xml*"), "M appcast.xml")
        let mode = try FileManager.default.attributesOfItem(atPath: repo.appendingPathComponent("appcast.xml").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o644)
    }

    func testTheItemGoesIntoAnEmptyChannel() throws {
        try writeItem(item())

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(addedItems(in: try read("appcast.xml")), ["<sparkle:version>1.2.3</sparkle:version>"])
    }

    // breaks-if: appcast_add.sh drops its branch check, so the feed is
    // changed on a branch that never reaches main.
    func testAWrongBranchIsRefusedAndTheFeedIsUntouched() throws {
        try writeItem(item())
        try git("checkout", "-q", "-b", "feature")
        let before = try read("appcast.xml")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("only updated on main"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), before)
    }

    // breaks-if: appcast_add.sh reads a detached HEAD as a branch name that
    // passes the check.
    func testADetachedCheckoutIsRefused() throws {
        try writeItem(item())
        try git("checkout", "-q", "--detach")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("only updated on main"), result.stderr)
    }

    // breaks-if: appcast_add.sh stops validating the existing appcast.xml,
    // so a broken feed gets an item inserted and is "repaired" by luck.
    func testAMalformedAppcastIsRefusedAndLeftAlone() throws {
        let broken = "<rss><channel><item>"
        try writeAppcast(broken)
        try writeItem(item())

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("not well-formed"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), broken + "\n")
        XCTAssertEqual(try git("status", "--porcelain", "--untracked-files=all", "--", "appcast.xml*"), "")
    }

    // breaks-if: appcast_add.sh stops checking the item file, so a broken
    // item is inserted and the validation of the new feed is the only guard.
    func testAMalformedItemIsRefusedAndTheFeedIsUntouched() throws {
        try writeItem("    <item><sparkle:version>1.2.3</sparkle:version>")
        let before = try read("appcast.xml")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("is not well-formed XML"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), before)
        XCTAssertEqual(try git("status", "--porcelain", "--untracked-files=all", "--", "appcast.xml*"), "")
    }

    // breaks-if: appcast_add.sh stops checking that the build number is numeric.
    func testANonNumericBuildNumberIsRefused() throws {
        let before = try read("appcast.xml")
        for build in ["abc", "1.2.x", "1.2.3-beta", ""] {
            try writeItem(item(build: build))

            let result = try appcastAdd()

            XCTAssertEqual(result.status, 1, "'\(build)': \(result.output)")
            XCTAssertTrue(result.stderr.contains("not numeric"), "'\(build)': \(result.stderr)")
            XCTAssertEqual(try read("appcast.xml"), before)
        }
    }

    // breaks-if: the non-numeric guard in the existing-items loop of appcast_add.sh is removed
    func testANonNumericBuildAlreadyInTheFeedIsRefused() throws {
        try writeAppcast(feed([item(version: "1.0.0", build: "1.2.x")]))
        try writeItem(item(version: "1.2.3"))
        let before = try read("appcast.xml")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("non-numeric build number '1.2.x'"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), before)
    }

    // breaks-if: appcast_builds in appcast_lib.sh drops an item whose
    // sparkle:version element is missing or empty, so a feed of such items
    // looks empty and any build, a downgrade included, passes.
    func testAFeedItemWithoutABuildNumberIsRefused() throws {
        let missing = item(version: "3.0.0").replacingOccurrences(
            of: "<sparkle:version>3.0.0</sparkle:version>", with: "")
        for existing in [item(version: "3.0.0", build: ""), item(version: "3.0.0", build: "  "), missing] {
            try writeAppcast(feed([existing]))
            try writeItem(item(version: "1.2.3"))
            let before = try read("appcast.xml")

            let result = try appcastAdd()

            XCTAssertEqual(result.status, 1, result.output)
            XCTAssertTrue(result.stderr.contains("without a sparkle:version build number"), result.stderr)
            XCTAssertEqual(try read("appcast.xml"), before)
        }
    }

    // breaks-if: appcast_builds in appcast_lib.sh splits a value on
    // whitespace, so "1 2" reads as the two numeric builds 1 and 2.
    func testAFeedBuildNumberWithASpaceIsRefusedAsNonNumeric() throws {
        try writeAppcast(feed([item(version: "1.0.0", build: "1 2")]))
        try writeItem(item(version: "1.2.3"))

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("non-numeric build number '1 2'"), result.stderr)
    }

    // breaks-if: appcast_add.sh stops refusing a build number lower than the
    // newest item, compares the first item rather than the highest one, or
    // stops treating an equal build (2.0 is 2.0.0) as the same build.
    func testABuildNumberNotAboveTheNewestItemIsRefused() throws {
        // Out of order on purpose: the highest item is not the first one.
        try writeAppcast(feed([item(version: "1.0.0"), item(version: "2.0.0")]))
        let before = try read("appcast.xml")
        // A lower build reaches the downgrade check; an equal one is the same
        // build as the 2.0.0 item and is refused as a differing item first.
        let expected = [
            "1.9.9": "never installs a downgrade", "0.0.1": "never installs a downgrade",
            "2.0": "differs", "2.0.0": "differs",
        ]
        for build in ["1.9.9", "2.0", "2.0.0", "0.0.1"] {
            try writeItem(item(build: build))

            let result = try appcastAdd()

            XCTAssertEqual(result.status, 1, "\(build): \(result.output)")
            XCTAssertTrue(result.stderr.contains(expected[build]!), "\(build): \(result.stderr)")
            XCTAssertEqual(try read("appcast.xml"), before, build)
        }
    }

    // breaks-if: appcast_add.sh stops checking that the new feed lists the
    // item, so a feed with no line to insert at is rewritten unchanged and
    // the run still reports success.
    func testAFeedWithNoPlaceForTheItemIsRefusedAndLeftAlone() throws {
        let oneLine = """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel><title>Claude Stats</title></channel>
            </rss>
            """
        // An <item> line inside a multi-line comment takes the item into the comment.
        let commented = feed([]).replacingOccurrences(
            of: "  </channel>", with: "    <!--\n    <item>old</item>\n    -->\n  </channel>")
        for text in [oneLine, commented] {
            try writeAppcast(text)
            try writeItem(item())
            let before = try read("appcast.xml")

            let result = try appcastAdd()

            XCTAssertEqual(result.status, 1, result.output)
            XCTAssertTrue(result.stderr.contains("could not find where to insert"), result.stderr)
            XCTAssertEqual(try read("appcast.xml"), before)
            XCTAssertEqual(try git("status", "--porcelain", "--untracked-files=all", "--", "appcast.xml*"), "")
        }
    }

    // breaks-if: appcast_add.sh compares build numbers as text, so 0.9.10
    // looks lower than 0.9.9 (or 10 lower than 9).
    func testBuildNumbersAreComparedAsNumbers() throws {
        try writeAppcast(feed([item(version: "0.9.9")]))
        try writeItem(item(version: "1.2.3", build: "0.9.10"))

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            addedItems(in: try read("appcast.xml")),
            ["<sparkle:version>0.9.10</sparkle:version>", "<sparkle:version>0.9.9</sparkle:version>"])
    }

    // breaks-if: build_compare in appcast_lib.sh uses bash's 64-bit
    // arithmetic, so 2^64 wraps to 0 and 1.5 looks newer than it.
    func testBuildNumberComponentsBeyond64BitsCompareCorrectly() throws {
        try writeAppcast(feed([item(version: "1.0.0", build: "1.18446744073709551616")]))
        try writeItem(item(version: "1.2.3", build: "1.5"))
        let before = try read("appcast.xml")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("never installs a downgrade"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), before)
    }

    // breaks-if: build_compare in appcast_lib.sh stops stripping leading
    // zeros, so the longer "009" looks higher than "10".
    func testLeadingZerosInABuildNumberComponentAreIgnored() throws {
        try writeAppcast(feed([item(version: "1.0.0", build: "1.009")]))
        try writeItem(item(version: "1.2.3", build: "1.10"))

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            addedItems(in: try read("appcast.xml")),
            ["<sparkle:version>1.10</sparkle:version>", "<sparkle:version>1.009</sparkle:version>"])
    }

    // breaks-if: appcast_add.sh no longer refuses an item of the same build
    // whose text differs, so a wrong item silently stays or a second one is added.
    func testAConflictingRerunIsRefusedAndTheFeedIsUntouched() throws {
        try writeItem(item())
        XCTAssertEqual(try appcastAdd().status, 0)
        let afterFirst = try read("appcast.xml")
        try writeItem(item(signature: String(repeating: "B", count: 86) + "=="))

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("already has an item for build 1.2.3 that differs"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), afterFirst)
    }

    // The same item again: nothing to do, and the file is not even rewritten.
    func testTheIdenticalRerunChangesNothingAndExitsZero() throws {
        try writeItem(item())
        XCTAssertEqual(try appcastAdd().status, 0)
        let afterFirst = try read("appcast.xml")
        let modified = try FileManager.default.attributesOfItem(atPath: repo.appendingPathComponent("appcast.xml").path)[.modificationDate] as? Date

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.stdout.contains("already lists 1.2.3"), result.stdout)
        XCTAssertEqual(try read("appcast.xml"), afterFirst)
        XCTAssertEqual(addedItems(in: afterFirst).count, 1)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: repo.appendingPathComponent("appcast.xml").path)[.modificationDate] as? Date,
            modified)
        XCTAssertEqual(try git("status", "--porcelain", "--untracked-files=all", "--", "appcast.xml*"), "M appcast.xml")
    }

    // breaks-if: appcast_add.sh stops comparing the item's
    // shortVersionString with the tag, so the item of another release is added.
    func testAnItemOfAnotherVersionThanTheTagIsRefused() throws {
        try writeItem(item(version: "1.2.4"), tag: "v1.2.3")
        let before = try read("appcast.xml")

        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("is for version '1.2.4', not 1.2.3"), result.stderr)
        XCTAssertEqual(try read("appcast.xml"), before)
    }

    // breaks-if: appcast_add.sh stops requiring the item file, so a release
    // that make_release.sh never ran for adds an empty item.
    func testAMissingItemFileIsRefused() throws {
        let result = try appcastAdd()

        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.stderr.contains("not found"), result.stderr)
    }

    // breaks-if: the tag pattern in appcast_add.sh loosens, so a bare version,
    // a typo or a path reaches the item path.
    func testAMissingOrMalformedTagIsRefusedWithUsage() throws {
        for tag in [nil, "1.2.3", "v1.2", "v1.2.3/../x", "main"] as [String?] {
            let result = try appcastAdd(tag)

            XCTAssertEqual(result.status, 1, "\(tag ?? "nil"): \(result.output)")
            XCTAssertTrue(result.stderr.contains("usage"), result.stderr)
        }
    }

    // MARK: - verify_sparkle_signature.swift

    private func verify(key: String, signature: String, file: URL) throws -> Result {
        try run(
            "/usr/bin/swift",
            [repo.appendingPathComponent("scripts/verify_sparkle_signature.swift").path, key, signature, file.path])
    }

    func testTheVerifierAcceptsASignatureFromThePairedKey() throws {
        let file = base.appendingPathComponent("payload")
        try zipBytes.write(to: file)
        let valid = try privateKey.signature(for: zipBytes).base64EncodedString()

        let result = try verify(key: publicKeyText, signature: valid, file: file)

        XCTAssertEqual(result.status, 0, result.output)
    }

    // breaks-if: verify_sparkle_signature.swift exits 0 for a signature that
    // does not match, or for input it cannot decode.
    func testTheVerifierRejectsAMismatchAndUnusableInput() throws {
        let file = base.appendingPathComponent("payload")
        try zipBytes.write(to: file)
        let valid = try privateKey.signature(for: zipBytes).base64EncodedString()
        let other = try Curve25519.Signing.PrivateKey().signature(for: zipBytes).base64EncodedString()

        let mismatch = try verify(key: publicKeyText, signature: other, file: file)
        let badKey = try verify(key: "not base64!", signature: valid, file: file)
        let shortSignature = try verify(key: publicKeyText, signature: "AAAA", file: file)
        let missingFile = try verify(key: publicKeyText, signature: valid, file: base.appendingPathComponent("absent"))

        XCTAssertEqual(mismatch.status, 1, mismatch.output)
        XCTAssertEqual(badKey.status, 2, badKey.output)
        XCTAssertEqual(shortSignature.status, 2, shortSignature.output)
        XCTAssertEqual(missingFile.status, 2, missingFile.output)
    }

    // breaks-if: the arguments.count guard in verify_sparkle_signature.swift
    // is removed, so a missing argument traps instead of exiting 2, or the
    // PublicKey(rawRepresentation:) check is removed, so a key of the wrong
    // length passes the base64 check alone.
    func testTheVerifierRejectsBadUsageAndAKeyOfTheWrongLength() throws {
        let file = base.appendingPathComponent("payload")
        try zipBytes.write(to: file)
        let valid = try privateKey.signature(for: zipBytes).base64EncodedString()

        let noArgs = try run(
            "/usr/bin/swift", [repo.appendingPathComponent("scripts/verify_sparkle_signature.swift").path])
        let shortKey = try verify(key: "AAAA", signature: valid, file: file)

        XCTAssertEqual(noArgs.status, 2, noArgs.output)
        XCTAssertTrue(noArgs.stderr.contains("usage"), noArgs.stderr)
        XCTAssertEqual(shortKey.status, 2, shortKey.output)
        XCTAssertTrue(shortKey.stderr.contains("not a base64 Ed25519 key"), shortKey.stderr)
    }
}
