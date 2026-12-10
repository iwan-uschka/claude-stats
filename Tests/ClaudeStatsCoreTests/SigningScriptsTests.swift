import XCTest

/// Runs the real `scripts/signing_identity.sh`, `scripts/sign_app.sh`,
/// `scripts/sparkle_public_key.sh` and the key check at the top of
/// `make_app.sh` against fake `security`, `codesign` and `swift` binaries on
/// `$PATH`. Nothing here reads a keychain, builds or signs anything.
final class SigningScriptsTests: XCTestCase {
    private var directory: URL!
    private var fakeBin: URL!
    private var log: URL!
    private var securityOutput: URL!

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // ClaudeStatsCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root

    private static func script(_ name: String) -> String {
        repoRoot.appendingPathComponent("scripts/\(name)").path
    }

    private let hashA = String(repeating: "A", count: 40)
    private let hashB = String(repeating: "B", count: 40)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SigningScriptsTests-\(UUID().uuidString)", isDirectory: true)
        fakeBin = directory.appendingPathComponent("bin", isDirectory: true)
        log = directory.appendingPathComponent("calls.log")
        securityOutput = directory.appendingPathComponent("security-output.txt")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        // The fakes append one line per call: the tool name, then its
        // arguments joined by spaces.
        try writeFake("security", body: """
            echo "security $*" >> "$FAKE_LOG"
            [ -n "${FAKE_SECURITY_FAIL:-}" ] && exit 44
            cat "$FAKE_SECURITY_OUTPUT"
            """)
        try writeFake("codesign", body: """
            echo "codesign $*" >> "$FAKE_LOG"
            case "$*" in
              *"$FAKE_CODESIGN_FAIL_ON"*) [ -n "${FAKE_CODESIGN_FAIL_ON:-}" ] && exit 1 ;;
            esac
            exit 0
            """)
        try Data().write(to: log)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func writeFake(_ name: String, body: String) throws {
        let url = fakeBin.appendingPathComponent(name)
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private struct Result {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    private func run(_ script: String, _ arguments: [String] = [], environment: [String: String] = [:]) throws -> Result {
        try run(path: Self.script(script), arguments, environment: environment)
    }

    private func run(path: String, _ arguments: [String] = [], environment: [String: String] = [:]) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [path] + arguments
        var env = [
            "HOME": directory.path,
            "PATH": "\(fakeBin.path):/usr/bin:/bin",
            "FAKE_LOG": log.path,
            "FAKE_SECURITY_OUTPUT": securityOutput.path,
        ]
        env.merge(environment) { _, new in new }
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self))
    }

    private func calls() throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func codesignCalls() throws -> [String] {
        try calls().filter { $0.hasPrefix("codesign ") }
    }

    /// What `security find-identity -p codesigning` prints, for these rows.
    private func listing(_ rows: [(hash: String, name: String, status: String?)]) throws {
        var text = "Policy: Code Signing\n  Matching identities\n"
        for (index, row) in rows.enumerated() {
            let status = row.status.map { " (\($0))" } ?? ""
            text += "  \(index + 1)) \(row.hash) \"\(row.name)\"\(status)\n"
        }
        text += "     \(rows.count) identities found\n"
        try Data(text.utf8).write(to: securityOutput)
    }

    // MARK: - signing_identity.sh

    func testAnUntrustedSelfSignedCertificateIsAccepted() throws {
        // What a self-signed certificate lists as: found, but not trusted.
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run("signing_identity.sh")

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "\(hashA)\n")
    }

    func testACertificateWithNoStatusIsAccepted() throws {
        try listing([(hashA, "Claude Stats Signing", nil)])

        let result = try run("signing_identity.sh")

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "\(hashA)\n")
    }

    // breaks-if: `signing_identity.sh` adds -v to `security find-identity`, which
    // hides a self-signed certificate, or drops `-p codesigning`.
    func testTheLookupAsksForCodeSigningIdentitiesWithoutTheValidOnlyFlag() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        _ = try run("signing_identity.sh")

        let security = try XCTUnwrap(try calls().first { $0.hasPrefix("security ") })
        XCTAssertTrue(security.contains("find-identity"), security)
        XCTAssertTrue(security.contains("-p codesigning"), security)
        XCTAssertFalse(security.split(separator: " ").contains("-v"), security)
        XCTAssertTrue(security.hasSuffix("login.keychain-db"), security)
    }

    // breaks-if: `signing_identity.sh` drops or renames the
    // CLAUDE_STATS_KEYCHAIN override, so a custom keychain is ignored and the
    // login keychain is searched instead.
    func testTheKeychainCanBeChosenByEnvironment() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])
        let keychain = directory.appendingPathComponent("custom.keychain-db").path

        let result = try run("signing_identity.sh", environment: ["CLAUDE_STATS_KEYCHAIN": keychain])

        XCTAssertEqual(result.status, 0)
        let security = try XCTUnwrap(try calls().first { $0.hasPrefix("security ") })
        XCTAssertTrue(security.hasSuffix(" \(keychain)"), security)
    }

    // breaks-if: the status filter in `signing_identity.sh` accepts anything
    // but CSSMERR_TP_NOT_TRUSTED, so a CSSMERR_TP_CERT_EXPIRED certificate
    // is used and codesign refuses it later.
    func testAnExpiredCertificateCountsAsMissing() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_CERT_EXPIRED")])

        let result = try run("signing_identity.sh")

        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.stdout, "")
    }

    // breaks-if: `signing_identity.sh` returns the first row of that name
    // instead of the first usable one, so an old expired certificate hides
    // the new one.
    func testAnExpiredCertificateDoesNotHideAUsableOneOfTheSameName() throws {
        try listing([
            (hashA, "Claude Stats Signing", "CSSMERR_TP_CERT_EXPIRED"),
            (hashB, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED"),
        ])

        let result = try run("signing_identity.sh")

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "\(hashB)\n")
    }

    // breaks-if: `signing_identity.sh` matches the name as a substring or
    // pattern, so "Claude Stats Signing 2" or a regex stand-in is used.
    func testOnlyAnExactNameMatches() throws {
        try listing([
            (hashA, "Claude Stats Signing 2", "CSSMERR_TP_NOT_TRUSTED"),
            (hashB, "Apple Development: someone", nil),
        ])

        let result = try run("signing_identity.sh")

        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.stdout, "")
    }

    func testTheIdentityNameCanBeChosenByEnvironment() throws {
        try listing([
            (hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED"),
            (hashB, "Other Identity", "CSSMERR_TP_NOT_TRUSTED"),
        ])

        let result = try run("signing_identity.sh", environment: ["CLAUDE_STATS_SIGN_IDENTITY": "Other Identity"])

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "\(hashB)\n")
    }

    // breaks-if: `signing_identity.sh` ignores a non-zero exit of `security`
    // and treats its (empty or stale) output as a listing.
    func testAFailingSecurityCommandCountsAsMissing() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run("signing_identity.sh", environment: ["FAKE_SECURITY_FAIL": "1"])

        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("security"), result.stderr)
    }

    // breaks-if: `signing_identity.sh` falls through to exit 0 (or prints a
    // hash) when the listing holds no identity rows.
    func testAnEmptyKeychainCountsAsMissing() throws {
        try listing([])

        XCTAssertEqual(try run("signing_identity.sh").status, 1)
    }

    // MARK: - sign_app.sh

    /// A bundle with the parts `make_app.sh` leaves: the framework under
    /// `Contents/Frameworks`, `Versions/Current` pointing at `B`.
    private func makeFakeApp(withFramework: Bool = true) throws -> URL {
        let app = directory.appendingPathComponent("ClaudeStats.app", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        guard withFramework else { return app }
        let framework = app.appendingPathComponent("Contents/Frameworks/Sparkle.framework", isDirectory: true)
        let version = framework.appendingPathComponent("Versions/B", isDirectory: true)
        for part in ["XPCServices/Installer.xpc", "XPCServices/Downloader.xpc", "Updater.app"] {
            try fm.createDirectory(at: version.appendingPathComponent(part), withIntermediateDirectories: true)
        }
        try Data().write(to: version.appendingPathComponent("Autoupdate"))
        // A relative target, as in the real framework: `URL(fileURLWithPath:)`
        // would turn "B" into an absolute path under the working directory.
        try fm.createSymbolicLink(
            atPath: framework.appendingPathComponent("Versions/Current").path,
            withDestinationPath: "B")
        return app
    }

    /// The path a codesign call signs (its last argument), from the app's
    /// name down. The script resolves `Versions/Current` with `pwd -P`, which
    /// turns a `/var/...` temp path into `/private/var/...`, so the part
    /// before the app is not comparable.
    private func signedPaths(_ calls: [String]) -> [String] {
        calls.compactMap { call -> String? in
            guard let path = call.split(separator: " ").last.map(String.init),
                let range = path.range(of: "ClaudeStats.app")
            else { return nil }
            return String(path[range.lowerBound...])
        }
    }

    // breaks-if: `sign_app.sh` reorders its `sign` calls, so a container is
    // signed before the parts it seals, or it signs with something other than
    // the identity `signing_identity.sh` found.
    func testThePartsAreSignedInsideOutWithTheFoundIdentity() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])
        let app = try makeFakeApp()

        let result = try run("sign_app.sh", [app.path])

        XCTAssertEqual(result.status, 0, result.stdout + result.stderr)
        let codesign = try codesignCalls()
        XCTAssertEqual(codesign.count, 7)
        for call in codesign.dropLast() {
            XCTAssertTrue(call.hasPrefix("codesign --force --sign \(hashA) "), call)
        }
        XCTAssertEqual(signedPaths(Array(codesign.dropLast())), [
            "ClaudeStats.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc",
            "ClaudeStats.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc",
            "ClaudeStats.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate",
            "ClaudeStats.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app",
            "ClaudeStats.app/Contents/Frameworks/Sparkle.framework",
            "ClaudeStats.app",
        ])
        XCTAssertEqual(codesign.last, "codesign --verify --deep --strict \(app.path)")
    }

    // breaks-if: `sign_app.sh` adds `-o runtime` or an entitlements option,
    // switching on the hardened runtime this change does not use.
    func testNothingIsSignedWithTheHardenedRuntime() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        _ = try run("sign_app.sh", [try makeFakeApp().path])

        for call in try codesignCalls() {
            XCTAssertFalse(call.contains("runtime"), call)
            XCTAssertFalse(call.contains("entitlements"), call)
        }
    }

    // breaks-if: `sign_app.sh` stops falling back to `--sign -` when
    // `signing_identity.sh` finds nothing, or drops the warning.
    func testAMissingIdentitySignsAdHocWithAWarning() throws {
        try listing([(hashB, "Someone Else", nil)])
        let app = try makeFakeApp()

        let result = try run("sign_app.sh", [app.path])

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.stdout.contains("warning"), result.stdout)
        XCTAssertTrue(result.stdout.contains("no stable identity"), result.stdout)
        let codesign = try codesignCalls()
        XCTAssertEqual(codesign.count, 7)
        for call in codesign.dropLast() {
            XCTAssertTrue(call.hasPrefix("codesign --force --sign - "), call)
        }
        XCTAssertEqual(codesign.last, "codesign --verify --deep --strict \(app.path)")
    }

    // breaks-if: `sign_app.sh` counts an expired certificate as an identity
    // instead of falling back, so signing runs with a certificate codesign rejects.
    func testAnExpiredCertificateSignsAdHocWithAWarning() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_CERT_EXPIRED")])

        let result = try run("sign_app.sh", [try makeFakeApp().path])

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.stdout.contains("warning"), result.stdout)
        XCTAssertFalse(try codesignCalls().contains { $0.contains(hashA) })
        XCTAssertTrue(try codesignCalls().first?.contains("--sign - ") ?? false)
    }

    // breaks-if: `sign_app.sh` ignores CLAUDE_STATS_REQUIRE_IDENTITY, so a
    // release is signed ad hoc without anyone noticing.
    func testARequiredButMissingIdentityStopsTheBuildBeforeSigningAnything() throws {
        try listing([])

        let result = try run("sign_app.sh", [try makeFakeApp().path], environment: ["CLAUDE_STATS_REQUIRE_IDENTITY": "1"])

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.stdout.contains("error"), result.stdout)
        XCTAssertTrue(result.stdout.contains("CLAUDE_STATS_REQUIRE_IDENTITY"), result.stdout)
        XCTAssertTrue(try codesignCalls().isEmpty)
    }

    // breaks-if: the REQUIRE guard in `sign_app.sh` reads an expired
    // certificate as present.
    func testARequiredIdentityThatExpiredStopsTheBuild() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_CERT_EXPIRED")])

        let result = try run("sign_app.sh", [try makeFakeApp().path], environment: ["CLAUDE_STATS_REQUIRE_IDENTITY": "1"])

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(try codesignCalls().isEmpty)
    }

    func testARequiredIdentityThatExistsSignsNormally() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run("sign_app.sh", [try makeFakeApp().path], environment: ["CLAUDE_STATS_REQUIRE_IDENTITY": "1"])

        XCTAssertEqual(result.status, 0, result.stdout)
        XCTAssertEqual(try codesignCalls().count, 7)
    }

    // breaks-if: the `${1:?}` usage guard in `sign_app.sh` is removed
    func testAMissingAppArgumentFailsWithUsageBeforeSigningAnything() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run("sign_app.sh", [])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("usage"), result.stderr)
        XCTAssertTrue(try codesignCalls().isEmpty)
    }

    // breaks-if: `sign_app.sh` stops checking for the framework, so a bundle
    // without Sparkle is signed and ships.
    func testAMissingFrameworkStopsBeforeSigning() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run("sign_app.sh", [try makeFakeApp(withFramework: false).path])

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.stdout.contains("Sparkle.framework"), result.stdout)
        XCTAssertTrue(try codesignCalls().isEmpty)
    }

    // breaks-if: `sign_app.sh` ignores the exit status of `codesign` (a
    // dropped `set -e`), so a failed signature still reports success.
    func testAFailedCodesignFailsTheScript() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run(
            "sign_app.sh", [try makeFakeApp().path],
            environment: ["FAKE_CODESIGN_FAIL_ON": "Autoupdate"])

        XCTAssertNotEqual(result.status, 0)
        // Stopped at the failing part: the framework and the app are unsigned.
        XCTAssertEqual(try codesignCalls().count, 3)
    }

    // breaks-if: `sign_app.sh` drops the final `codesign --verify --deep --strict`,
    // or does not let its failure end the script.
    func testAFailedVerificationFailsTheScript() throws {
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])

        let result = try run(
            "sign_app.sh", [try makeFakeApp().path],
            environment: ["FAKE_CODESIGN_FAIL_ON": "--verify"])

        XCTAssertNotEqual(result.status, 0)
    }

    // breaks-if: `sign_app.sh` drops `--force` from a `codesign` call, so a
    // second run fails on the signature the first one left.
    func testSigningTwiceRepeatsTheSameCalls() throws {
        // Idempotent: every call carries --force, so the second run replaces
        // the first signature instead of failing on it.
        try listing([(hashA, "Claude Stats Signing", "CSSMERR_TP_NOT_TRUSTED")])
        let app = try makeFakeApp()

        _ = try run("sign_app.sh", [app.path])
        let first = try codesignCalls()
        try Data().write(to: log)
        let second = try run("sign_app.sh", [app.path])

        XCTAssertEqual(second.status, 0)
        XCTAssertEqual(try codesignCalls(), first)
    }

    // MARK: - sparkle_public_key.sh

    /// 43 base64 characters and the "=" that pads a 32-byte key.
    private let validKey = "bgYy5eNuB3JEYfWdvH8RRPjnwm0cI2KQCPc4b+Phgfc="

    private func keyFile(_ content: String?) throws -> String {
        let url = directory.appendingPathComponent("SparklePublicKey.txt")
        if let content { try Data(content.utf8).write(to: url) }
        return url.path
    }

    func testAValidKeyIsPrintedWithExitZero() throws {
        XCTAssertEqual(validKey.count, 44)

        let result = try run("sparkle_public_key.sh", [try keyFile(validKey)])

        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, validKey + "\n")
    }

    func testSurroundingWhitespaceAndLineEndingsAreIgnored() throws {
        for content in ["\(validKey)\n", "  \(validKey)  \n\n", "\(validKey)\r\n", "\n\(validKey)\n"] {
            let result = try run("sparkle_public_key.sh", [try keyFile(content)])

            XCTAssertEqual(result.status, 0, content.debugDescription)
            XCTAssertEqual(result.stdout, validKey + "\n", content.debugDescription)
        }
    }

    // breaks-if: `sparkle_public_key.sh` stops exiting 2 for a missing file,
    // so make_app.sh cannot tell "no key yet" from "bad key".
    func testAMissingFileIsReportedAsAbsentNotInvalid() throws {
        let result = try run("sparkle_public_key.sh", [try keyFile(nil)])

        XCTAssertEqual(result.status, 2)
        XCTAssertEqual(result.stdout, "")
    }

    // breaks-if: `sparkle_public_key.sh` treats an empty or whitespace-only
    // file as a malformed key (exit 1) instead of an absent one (exit 2).
    func testAnEmptyFileIsReportedAsAbsent() throws {
        for content in ["", "\n", "  \r\n \n"] {
            let result = try run("sparkle_public_key.sh", [try keyFile(content)])

            XCTAssertEqual(result.status, 2, content.debugDescription)
            XCTAssertEqual(result.stdout, "", content.debugDescription)
        }
    }

    // breaks-if: the `${1:?}` usage guard in `sparkle_public_key.sh` is
    // removed, so a call without a path reads "" as a missing file (exit 2)
    // and make_app.sh only warns.
    func testAMissingKeyFileArgumentFailsWithUsage() throws {
        let result = try run("sparkle_public_key.sh", [])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertNotEqual(result.status, 2)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("usage"), result.stderr)
    }

    // breaks-if: `sparkle_public_key.sh` treats any non-regular path as
    // missing again, so a key-file setting that points at a directory only
    // warns and the build ships without SUPublicEDKey.
    func testADirectoryInsteadOfAKeyFileIsAnError() throws {
        let path = directory.appendingPathComponent("SparklePublicKey.txt", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)

        let result = try run("sparkle_public_key.sh", [path.path])

        XCTAssertEqual(result.status, 1, result.stderr)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("not a regular file"), result.stderr)
    }

    // breaks-if: `sparkle_public_key.sh` drops its readability check, so an
    // unreadable key file reads as empty (exit 2) and make_app.sh ships an
    // app without SUPublicEDKey after a mere warning.
    func testAnUnreadableFileIsAnErrorNotAbsent() throws {
        // root reads a mode-000 file anyway, so the case cannot occur there.
        try XCTSkipIf(getuid() == 0, "root can read any file")
        let path = try keyFile(validKey + "\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        let result = try run("sparkle_public_key.sh", [path])

        XCTAssertEqual(result.status, 1, result.stderr)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("not readable"), result.stderr)
    }

    // breaks-if: the length check in `sparkle_public_key.sh` loosens, so a
    // truncated or padded key reaches Info.plist.
    func testAKeyOffByOneInLengthIsRejected() throws {
        let tooShort = String(validKey.dropLast(2)) + "="  // 43 characters
        let tooLong = String(validKey.dropLast()) + "A="  // 45 characters
        for content in [tooShort, tooLong] {
            let result = try run("sparkle_public_key.sh", [try keyFile(content + "\n")])

            XCTAssertEqual(result.status, 1, "\(content.count) characters")
            XCTAssertEqual(result.stdout, "")
            XCTAssertTrue(result.stderr.contains("not a Sparkle public key"), result.stderr)
        }
    }

    // breaks-if: `sparkle_public_key.sh` stops checking the base64 alphabet or
    // the single trailing "=", so a 44-character string of anything passes.
    func testAKeyThatIsNotBase64IsRejected() throws {
        let notBase64 = [
            String(validKey.dropLast(2)) + "!=",  // a character outside the alphabet
            String(repeating: "A", count: 44),  // right length, no padding
            "=" + String(validKey.dropFirst()),  // padding in front
            "bgYy5eNuB3JEYfWdvH8RRPjnwm0cI2KQCPc4b Phgfc=",  // a space inside
            "-----BEGIN PUBLIC KEY-----",
        ]
        for content in notBase64 {
            let result = try run("sparkle_public_key.sh", [try keyFile(content + "\n")])

            XCTAssertEqual(result.status, 1, content)
            XCTAssertEqual(result.stdout, "", content)
            XCTAssertTrue(result.stderr.contains("not a Sparkle public key"), "\(content): \(result.stderr)")
        }
    }

    // breaks-if: `sparkle_public_key.sh` stops insisting on one line, so a
    // file with a second line (a pasted comment) yields a multi-line plist value.
    func testMoreThanOneLineIsRejected() throws {
        let result = try run("sparkle_public_key.sh", [try keyFile("\(validKey)\n\(validKey)\n")])

        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("exactly one line"), result.stderr)
    }

    // MARK: - make_app.sh key check

    /// Runs `make_app.sh` with a fake `swift` that logs its call and exits 97,
    /// so the script never gets past the build step: it cannot touch the
    /// repo's `ClaudeStats.app` or `.build`. The key check runs before the
    /// build, which is all these tests reach.
    private func runMakeAppUpToTheBuild(keyFile: String) throws -> Result {
        try writeFake("swift", body: """
            echo "swift $*" >> "$FAKE_LOG"
            exit 97
            """)
        return try run(
            path: Self.repoRoot.appendingPathComponent("make_app.sh").path, ["1.2.3"],
            environment: ["CLAUDE_STATS_SPARKLE_KEY_FILE": keyFile])
    }

    private func swiftCalls() throws -> [String] {
        try calls().filter { $0.hasPrefix("swift ") }
    }

    // breaks-if: the `*) exit 1` arm of the key-status case in make_app.sh is
    // removed or falls through, or the key check moves back after
    // `swift build`, so a malformed key no longer stops the build up front.
    func testAMalformedKeyFileStopsMakeAppBeforeTheBuild() throws {
        let result = try runMakeAppUpToTheBuild(keyFile: try keyFile("not a key\n"))

        XCTAssertEqual(result.status, 1, result.stdout + result.stderr)
        XCTAssertTrue(result.stderr.contains("not a Sparkle public key"), result.stderr)
        XCTAssertTrue(try swiftCalls().isEmpty)
    }

    // breaks-if: the exit-2 arm in make_app.sh stops the build or drops the
    // warning, so a checkout without a key file either cannot build at all or
    // ships an app that installs nothing without saying so.
    func testAMissingKeyFileWarnsAndGoesOnToTheBuild() throws {
        let result = try runMakeAppUpToTheBuild(keyFile: try keyFile(nil))

        XCTAssertEqual(result.status, 97, result.stdout + result.stderr)
        XCTAssertTrue(result.stdout.contains("warning"), result.stdout)
        XCTAssertTrue(result.stdout.contains("SUPublicEDKey left out"), result.stdout)
        XCTAssertEqual(try swiftCalls(), ["swift build -c release"])
    }

    func testAValidKeyFileGoesOnToTheBuildWithoutAWarning() throws {
        let result = try runMakeAppUpToTheBuild(keyFile: try keyFile(validKey + "\n"))

        XCTAssertEqual(result.status, 97, result.stdout + result.stderr)
        XCTAssertFalse(result.stdout.contains("warning"), result.stdout)
        XCTAssertEqual(try swiftCalls(), ["swift build -c release"])
    }
}
