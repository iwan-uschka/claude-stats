import XCTest
@testable import ClaudeStatsCore

final class UpdateSettingsTests: XCTestCase {
    private func makeDefaults(_ name: String = #function) throws -> UserDefaults {
        let suite = "com.creativytool.claude-stats.tests.\(name)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testNothingStoredMeansChecksOnAndDownloadsOff() throws {
        let settings = UpdateSettings.load(from: try makeDefaults())

        XCTAssertTrue(settings.automaticallyChecks)
        XCTAssertFalse(settings.automaticallyDownloads)
        XCTAssertEqual(settings, UpdateSettings())
    }

    func testSettingsSurviveARoundTripThroughDefaults() throws {
        let defaults = try makeDefaults()

        UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true).save(to: defaults)
        XCTAssertEqual(
            UpdateSettings.load(from: defaults),
            UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true)
        )

        UpdateSettings(automaticallyChecks: true, automaticallyDownloads: false).save(to: defaults)
        XCTAssertEqual(
            UpdateSettings.load(from: defaults),
            UpdateSettings(automaticallyChecks: true, automaticallyDownloads: false)
        )
    }

    // breaks-if: `load` stops falling back to the defaults for a non-Bool stored
    // value, for example by switching to `defaults.bool(forKey:)`, which would
    // turn automatic checks off.
    func testAStoredValueOfTheWrongTypeFallsBackToTheDefaults() throws {
        let defaults = try makeDefaults()
        defaults.set("yes", forKey: UpdateSettings.automaticallyChecksDefaultsKey)
        defaults.set("no", forKey: UpdateSettings.automaticallyDownloadsDefaultsKey)

        XCTAssertEqual(UpdateSettings.load(from: defaults), UpdateSettings())
    }

    // breaks-if: `load` reads the checks key with `defaults.bool(forKey:)`, so a
    // domain holding only the downloads key turns automatic checks off.
    func testOnlyTheDownloadsKeyStoredKeepsChecksOn() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UpdateSettings.automaticallyDownloadsDefaultsKey)

        XCTAssertEqual(
            UpdateSettings.load(from: defaults),
            UpdateSettings(automaticallyChecks: true, automaticallyDownloads: true)
        )
    }

    // breaks-if: `load` reads Sparkle's own stored keys instead of the app's,
    // so a value Sparkle wrote itself overrides the Settings switch.
    func testSparklesOwnStoredCopyIsNeverRead() throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        defaults.set(true, forKey: "SUAutomaticallyUpdate")

        XCTAssertEqual(UpdateSettings.load(from: defaults), UpdateSettings())
    }

    // breaks-if: `canChooseAutomaticDownload` stops following
    // `automaticallyChecks`, so the download switch stays usable with checks off.
    func testTheDownloadSwitchIsDisabledWhileChecksAreOff() {
        XCTAssertTrue(UpdateSettings(automaticallyChecks: true).canChooseAutomaticDownload)
        XCTAssertFalse(UpdateSettings(automaticallyChecks: false).canChooseAutomaticDownload)
    }

    // breaks-if: `effectiveAutomaticallyDownloads` ignores `automaticallyChecks`,
    // so Sparkle is told to download while checks are off.
    func testNothingDownloadsWhileChecksAreOffButTheChoiceIsKept() {
        let off = UpdateSettings(automaticallyChecks: false, automaticallyDownloads: true)
        XCTAssertFalse(off.effectiveAutomaticallyDownloads)
        XCTAssertTrue(off.automaticallyDownloads)

        XCTAssertTrue(UpdateSettings(automaticallyChecks: true, automaticallyDownloads: true).effectiveAutomaticallyDownloads)
        XCTAssertFalse(UpdateSettings(automaticallyChecks: true, automaticallyDownloads: false).effectiveAutomaticallyDownloads)
    }
}
