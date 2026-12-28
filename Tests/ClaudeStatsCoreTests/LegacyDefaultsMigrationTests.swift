import XCTest
@testable import ClaudeStatsCore

/// Both domains are throwaway suites. The real old and new domains are never
/// read or written.
final class LegacyDefaultsMigrationTests: XCTestCase {
    private struct Domains {
        let defaults: UserDefaults
        let name: String
        let legacyName: String

        func setLegacy(_ values: [String: Any]) {
            UserDefaults.standard.setPersistentDomain(values, forName: legacyName)
        }

        var legacy: [String: Any]? { UserDefaults.standard.persistentDomain(forName: legacyName) }
        /// What the new domain itself holds, without global or registered values.
        var stored: [String: Any] { UserDefaults.standard.persistentDomain(forName: name) ?? [:] }

        func migrate(bundleIdentifier: String? = LegacyDefaultsMigration.bundleIdentifier) {
            LegacyDefaultsMigration.run(
                bundleIdentifier: bundleIdentifier, defaults: defaults, legacyDomain: legacyName)
        }
    }

    private func makeDomains(_ test: String = #function) throws -> Domains {
        let name = "com.creativytool.claude-stats.tests.migration.new.\(test)"
        let legacyName = "com.creativytool.claude-stats.tests.migration.old.\(test)"
        let clear = {
            UserDefaults.standard.removePersistentDomain(forName: name)
            UserDefaults.standard.removePersistentDomain(forName: legacyName)
        }
        clear()
        addTeardownBlock(clear)
        return Domains(
            defaults: try XCTUnwrap(UserDefaults(suiteName: name)), name: name, legacyName: legacyName)
    }

    private func legacyKey(_ suffix: String) -> String { "de.bitgrip.claude-stats.\(suffix)" }
    private func newKey(_ suffix: String) -> String { "com.creativytool.claude-stats.\(suffix)" }

    func testCopiesOwnKeysUnderTheNewPrefixAndSparkleKeysAsTheyAre() throws {
        let domains = try makeDomains()
        let lastCheck = Date(timeIntervalSince1970: 1_700_000_000)
        domains.setLegacy([
            legacyKey("cswapEnabled"): false,
            legacyKey("cswapPath"): "/opt/tools/cswap",
            legacyKey("updatesAutomaticallyCheck"): false,
            legacyKey("updatesAutomaticallyDownload"): true,
            legacyKey("quotaPollInterval"): 300.0,
            legacyKey("defaultDisplayRange"): "latestDay",
            "SUEnableAutomaticChecks": false,
            "SUAutomaticallyUpdate": true,
            "SUHasLaunchedBefore": true,
            "SULastCheckTime": lastCheck,
        ])

        domains.migrate()

        XCTAssertEqual(
            CswapSettings.load(from: domains.defaults),
            CswapSettings(enabled: false, customPath: "/opt/tools/cswap"))
        XCTAssertEqual(
            UpdateSettings.load(from: domains.defaults),
            UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true))
        XCTAssertEqual(domains.defaults.double(forKey: newKey("quotaPollInterval")), 300)
        XCTAssertEqual(domains.defaults.string(forKey: newKey("defaultDisplayRange")), "latestDay")
        XCTAssertEqual(domains.stored["SUEnableAutomaticChecks"] as? Bool, false)
        XCTAssertEqual(domains.stored["SUAutomaticallyUpdate"] as? Bool, true)
        XCTAssertEqual(domains.stored["SUHasLaunchedBefore"] as? Bool, true)
        XCTAssertEqual(domains.stored["SULastCheckTime"] as? Date, lastCheck)
    }

    // breaks-if: `migratedKey` copies every key, or keeps the old prefix on the app's own keys.
    func testLeavesOtherKeysAndTheOldPrefixBehind() throws {
        let domains = try makeDomains()
        domains.setLegacy([
            legacyKey("cswapEnabled"): false,
            "NSWindow Frame SUUpdateAlert2": "0 0 10 10",
            "de.bitgrip.claude-stats-other": 1,
        ])

        domains.migrate()

        XCTAssertEqual(
            Set(domains.stored.keys),
            [newKey("cswapEnabled"), LegacyDefaultsMigration.completedDefaultsKey])
    }

    // breaks-if: a missing old domain is treated as an empty one, so a fresh install gets the completed marker written.
    func testWithoutAnOldDomainNothingIsWritten() throws {
        let domains = try makeDomains()

        domains.migrate()

        XCTAssertTrue(domains.stored.isEmpty)
    }

    // breaks-if: the "already present" check before `defaults.set` is removed.
    func testAPartlyMigratedDomainKeepsItsValuesAndGetsOnlyTheMissingOnes() throws {
        let domains = try makeDomains()
        domains.setLegacy([
            legacyKey("cswapEnabled"): false,
            legacyKey("cswapPath"): "/old/cswap",
            "SUEnableAutomaticChecks": false,
        ])
        domains.defaults.set("/new/cswap", forKey: newKey("cswapPath"))
        domains.defaults.set(true, forKey: "SUEnableAutomaticChecks")

        domains.migrate()

        XCTAssertEqual(domains.stored[newKey("cswapPath")] as? String, "/new/cswap")
        XCTAssertEqual(domains.stored["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(domains.stored[newKey("cswapEnabled")] as? Bool, false)
    }

    // breaks-if: the completed marker is not written or not checked, so a second launch copies the old domain again.
    func testASecondLaunchDoesNotBringBackARemovedSetting() throws {
        let domains = try makeDomains()
        domains.setLegacy([legacyKey("cswapPath"): "/old/cswap", legacyKey("cswapEnabled"): true])
        domains.migrate()
        XCTAssertEqual(CswapSettings.load(from: domains.defaults).customPath, "/old/cswap")

        CswapSettings(enabled: false, customPath: nil).save(to: domains.defaults)
        domains.migrate()

        XCTAssertEqual(
            CswapSettings.load(from: domains.defaults), CswapSettings(enabled: false, customPath: nil))
    }

    // breaks-if: the migration converts or force-casts values, instead of leaving a bad one to the loader's fallback.
    func testValuesOfTheWrongTypeStillFallBackAfterTheCopy() throws {
        let domains = try makeDomains()
        domains.setLegacy([
            legacyKey("updatesAutomaticallyCheck"): "no",
            legacyKey("updatesAutomaticallyDownload"): ["true"],
            legacyKey("cswapEnabled"): Data([0]),
            legacyKey("cswapPath"): ["nested": 1],
        ])

        domains.migrate()

        XCTAssertEqual(domains.stored[newKey("updatesAutomaticallyCheck")] as? String, "no")
        XCTAssertEqual(UpdateSettings.load(from: domains.defaults), UpdateSettings())
        XCTAssertEqual(
            CswapSettings.load(from: domains.defaults), CswapSettings(enabled: true, customPath: nil))
    }

    // breaks-if: the bundle identifier guard is removed, so a `swift run` binary (no identifier) or another host copies the settings into its own domain.
    func testOnlyThePackagedAppMigrates() throws {
        let domains = try makeDomains()
        domains.setLegacy([legacyKey("cswapEnabled"): false])

        for identifier in [nil, "", "com.creativytool.claude-stats.dev", "de.bitgrip.claude-stats"] {
            domains.migrate(bundleIdentifier: identifier)
            XCTAssertTrue(domains.stored.isEmpty, identifier ?? "nil")
        }
    }

    // breaks-if: the migration removes or rewrites the old domain, which an older version of the app still reads.
    func testTheOldDomainIsLeftUnchanged() throws {
        let domains = try makeDomains()
        let before: [String: Any] = [legacyKey("cswapEnabled"): false, "SUHasLaunchedBefore": true]
        domains.setLegacy(before)

        domains.migrate()

        XCTAssertEqual(domains.legacy as NSDictionary?, before as NSDictionary)
    }
}
