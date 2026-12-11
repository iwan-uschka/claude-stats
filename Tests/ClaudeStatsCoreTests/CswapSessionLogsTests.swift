import XCTest
@testable import ClaudeStatsCore

/// The session logs of `cswap run`: finding the `projects` directories under
/// `~/.claude-swap-backup/sessions/`, and counting what is in them next to the
/// logs under `~/.claude`.
///
/// Hermetic: a temp home directory holds both the config directory and the
/// `sessions/` tree, a frozen clock, and a parse seam that records every file
/// the index opens.
final class CswapSessionLogsTests: XCTestCase {

    static let referenceNow = SessionLogParser.parseTimestamp("2026-07-15T12:00:00.000Z")!

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// Records every file the index opens, by full path.
    private final class ParseRecorder {
        private(set) var parsed: [String] = []
        func reset() { parsed = [] }
        func parse(_ url: URL) -> SessionLogParser.ParseResult {
            parsed.append(url.path)
            return SessionLogParser().parse(fileAt: url)
        }
    }

    /// The list of extra directories, changeable between rebuilds.
    private final class Roots: @unchecked Sendable {
        var directories: [URL] = []
    }

    /// Counts the directory listings it is asked for.
    private final class CountingFileManager: FileManager {
        var listings = 0
        override func contentsOfDirectory(atPath path: String) throws -> [String] {
            listings += 1
            return try super.contentsOfDirectory(atPath: path)
        }
    }

    // MARK: - Fixtures

    private var home: URL!
    private var configDirectory: URL!
    private var sessions: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cswap-sessions-tests-\(UUID().uuidString)", isDirectory: true)
        configDirectory = home.appendingPathComponent(".claude", isDirectory: true)
        sessions = CswapSessionLogs.sessionsDirectory(homeDirectory: home)
        try FileManager.default.createDirectory(
            at: configDirectory.appendingPathComponent("projects", isDirectory: true),
            withIntermediateDirectories: true
        )
        addTeardownBlock { [home] in
            // A test may have taken a directory's permissions away.
            if let home { Self.restorePermissions(under: home) }
            if let home { try? FileManager.default.removeItem(at: home) }
        }
    }

    private static func restorePermissions(under directory: URL) {
        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return }
        for case let relative as String in enumerator {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: directory.appendingPathComponent(relative).path
            )
        }
    }

    private func line(
        messageID: String = "msg_1",
        hoursAgo: Double = 1,
        entrypoint: String = "cli",
        model: String = "claude-sonnet-5",
        inputTokens: Int = 100,
        outputTokens: Int = 50
    ) -> String {
        let timestamp = Self.referenceNow.addingTimeInterval(-hoursAgo * 3600)
        let iso = timestamp.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return #"{"type":"assistant","entrypoint":"\#(entrypoint)","timestamp":"\#(iso)","isSidechain":false,"sessionId":"s1","requestId":"req_\#(messageID)","message":{"id":"\#(messageID)","role":"assistant","model":"\#(model)","usage":{"input_tokens":\#(inputTokens),"output_tokens":\#(outputTokens),"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
    }

    /// `sessions/<account>/projects`, created.
    @discardableResult
    private func makeAccount(_ account: String) throws -> URL {
        let projects = sessions
            .appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        return projects
    }

    @discardableResult
    private func write(_ lines: [String], to directory: URL, project: String = "-tmp-proj", name: String) throws -> URL {
        let folder = directory.appendingPathComponent(project, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(name).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    private var mainProjects: URL { configDirectory.appendingPathComponent("projects", isDirectory: true) }

    private func makeIndex(
        clock: Clock = Clock(referenceNow),
        roots: Roots,
        recorder: ParseRecorder = ParseRecorder()
    ) -> SessionCorpusIndex {
        SessionCorpusIndex(
            configDirectory: configDirectory,
            calendar: Self.utcCalendar,
            now: { clock.now },
            extraProjectsDirectories: { roots.directories },
            parseFile: { recorder.parse($0) }
        )
    }

    /// An index wired like the app: the extra directories come from `sessions/`
    /// through the `cswap` setting.
    private func makeAppIndex(
        settings: @escaping @Sendable () -> CswapSettings = { CswapSettings(enabled: true) },
        recorder: ParseRecorder = ParseRecorder()
    ) -> SessionCorpusIndex {
        let sessions = self.sessions!
        let clock = Clock(Self.referenceNow)
        return SessionCorpusIndex(
            configDirectory: configDirectory,
            calendar: Self.utcCalendar,
            now: { clock.now },
            extraProjectsDirectories: {
                CswapSessionLogs.projectsDirectories(settings: settings(), sessionsDirectory: sessions)
            },
            parseFile: { recorder.parse($0) }
        )
    }

    private func tokens(_ store: LocalLogUsageStore) -> Int {
        store.events.reduce(0) { $0 + $1.usage.totalTokens }
            + store.historicalDailyCells.values.reduce(0) { $0 + $1.usage.totalTokens }
    }

    private func fullRescan() -> FileChangeBatch {
        FileChangeBatch(changes: [FileChange(path: "", flags: [.requiresRescan])])
    }

    private func change(_ url: URL, _ flags: FileChange.Flags) -> FileChange {
        // The path FSEvents would report: symlinks resolved.
        FileChange(path: ConfigDirectoryWatcher.resolvedPath(url.path), flags: flags)
    }

    // MARK: - Finding the directories

    func testSessionsDirectoryIsUnderTheCswapBackupFolder() {
        XCTAssertEqual(
            CswapSessionLogs.sessionsDirectory(homeDirectory: URL(fileURLWithPath: "/Users/someone")).path,
            "/Users/someone/.claude-swap-backup/sessions"
        )
    }

    // breaks-if: watchedDirectory returns a path that does not exist yet, which FSEvents would never report on
    func testTheWatchedDirectoryIsTheNearestOneThatExists() throws {
        XCTAssertNil(CswapSessionLogs.watchedDirectory(homeDirectory: home), "no cswap on this machine")

        let backup = sessions.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        XCTAssertEqual(CswapSessionLogs.watchedDirectory(homeDirectory: home)?.path, backup.path)

        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        XCTAssertEqual(CswapSessionLogs.watchedDirectory(homeDirectory: home)?.path, sessions.path)
    }

    // breaks-if: watchedDirectory returns a path that exists but is a file, because it ignores isDirectory
    func testAFileWhereTheBackupDirectoryShouldBeIsNotWatched() throws {
        let backup = sessions.deletingLastPathComponent()
        try Data("x".utf8).write(to: backup)

        XCTAssertNil(CswapSessionLogs.watchedDirectory(homeDirectory: home))
    }

    func testEachSessionDirectoryGivesItsProjectsDirectorySorted() throws {
        let second = try makeAccount("2-b@example.com")
        let first = try makeAccount("1-a@example.com")

        let found = CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions)

        XCTAssertEqual(found.map(\.path), [first.path, second.path])
    }

    // breaks-if: projectsDirectories follows a symbolic link to `projects`, so a `--share-history` account's logs are read a second time through its link
    func testASymbolicLinkedProjectsDirectoryIsSkipped() throws {
        let account = sessions.appendingPathComponent("1-a@example.com", isDirectory: true)
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: account.appendingPathComponent("projects"),
            withDestinationURL: mainProjects
        )
        let real = try makeAccount("2-b@example.com")

        XCTAssertEqual(
            CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions).map(\.path),
            [real.path]
        )
    }

    // breaks-if: projectsDirectories accepts anything it finds in `sessions/` instead of plain directories that hold a plain `projects` directory
    func testEntriesThatAreNotAccountDirectoriesArePassedOver() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: sessions, withIntermediateDirectories: true)
        // A file, a hidden directory with logs, a link standing in for an account.
        try Data("note".utf8).write(to: sessions.appendingPathComponent("README"))
        try Data().write(to: sessions.appendingPathComponent(".DS_Store"))
        try makeAccount(".hidden")
        let elsewhere = home.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(
            at: elsewhere.appendingPathComponent("projects"), withIntermediateDirectories: true
        )
        try fileManager.createSymbolicLink(
            at: sessions.appendingPathComponent("3-linked"), withDestinationURL: elsewhere
        )
        // An account with no `projects`, and one where `projects` is a file.
        try fileManager.createDirectory(
            at: sessions.appendingPathComponent("4-empty"), withIntermediateDirectories: true
        )
        let fileAccount = sessions.appendingPathComponent("5-odd", isDirectory: true)
        try fileManager.createDirectory(at: fileAccount, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fileAccount.appendingPathComponent("projects"))
        let good = try makeAccount("1-a@example.com")

        XCTAssertEqual(
            CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions).map(\.path),
            [good.path]
        )
    }

    // breaks-if: projectsDirectories raises or invents an entry when `sessions/` is missing or empty
    func testAMissingOrEmptySessionsDirectoryGivesNothing() throws {
        XCTAssertEqual(CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions), [])

        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        XCTAssertEqual(CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions), [])
    }

    // breaks-if: projectsDirectories lists a `sessions` path that is a file instead of checking that it is a directory
    func testASessionsPathThatIsAFileGivesNothing() throws {
        try FileManager.default.createDirectory(
            at: sessions.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: sessions)

        XCTAssertEqual(CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions), [])
    }

    // breaks-if: projectsDirectories(settings:) lists `sessions/` without checking `enabled`
    func testTurnedOffNothingIsListed() throws {
        try makeAccount("1-a@example.com")
        let fileManager = CountingFileManager()

        let off = CswapSessionLogs.projectsDirectories(
            settings: CswapSettings(enabled: false), sessionsDirectory: sessions, fileManager: fileManager
        )
        XCTAssertEqual(off, [])
        XCTAssertEqual(fileManager.listings, 0, "a turned off source must not look at the disk")

        let on = CswapSessionLogs.projectsDirectories(
            settings: CswapSettings(enabled: true), sessionsDirectory: sessions, fileManager: fileManager
        )
        XCTAssertEqual(on.count, 1)
        XCTAssertEqual(fileManager.listings, 1)
    }

    // breaks-if: one unreadable session directory makes projectsDirectories give up on the rest
    func testASessionDirectoryThatCannotBeReadIsSkippedAndTheOthersStay() throws {
        let locked = try makeAccount("1-locked@example.com")
        let readable = try makeAccount("2-ok@example.com")
        let lockedAccount = locked.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedAccount.path)
        try XCTSkipIf(
            FileManager.default.isReadableFile(atPath: lockedAccount.path),
            "permissions are not enforced for this user"
        )

        XCTAssertEqual(
            CswapSessionLogs.projectsDirectories(inSessionsDirectory: sessions).map(\.path),
            [readable.path]
        )
    }

    // MARK: - Counting the logs

    func testSessionsLoggedUnderACswapDirectoryAreCounted() throws {
        try write([line(messageID: "m1", entrypoint: "cli", model: "claude-sonnet-5")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        try write(
            [line(messageID: "m2", entrypoint: "sdk-cli", model: "claude-opus-5", inputTokens: 1000, outputTokens: 0)],
            to: account, name: "run"
        )

        let store = makeAppIndex().rebuild()

        XCTAssertEqual(store.events.count, 2)
        XCTAssertEqual(Set(store.events.compactMap(\.modelID)), ["claude-sonnet-5", "claude-opus-5"])
        XCTAssertEqual(Set(store.events.compactMap(\.entrypoint)), [.cli, .sdkAgent])
        XCTAssertEqual(tokens(store), 150 + 1000)
    }

    // breaks-if: the reply registry keys replies per root, so a reply copied into a session directory is counted once per copy
    func testTheSameReplyInTheConfigDirectoryAndASessionDirectoryCountsOnce() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        try write([line(messageID: "m1")], to: account, name: "copy")

        XCTAssertEqual(tokens(makeAppIndex().rebuild()), 150)
    }

    // breaks-if: projectsDirectories follows a `--share-history` account's symbolic link to `projects`, so the config directory's logs are reached through a second root
    func testALinkedProjectsDirectoryCountsItsLogsOnceThroughTheConfigDirectory() throws {
        try write(
            [line(messageID: "m1"), line(messageID: "m2", hoursAgo: 2)],
            to: mainProjects, name: "main"
        )
        let account = sessions.appendingPathComponent("1-a@example.com", isDirectory: true)
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: account.appendingPathComponent("projects"), withDestinationURL: mainProjects
        )
        let recorder = ParseRecorder()

        let store = makeAppIndex(recorder: recorder).rebuild()

        XCTAssertEqual(tokens(store), 300)
        XCTAssertEqual(recorder.parsed.count, 1, "the file is opened once, not once per path to it")
        XCTAssertFalse(recorder.parsed.contains { $0.contains(".claude-swap-backup") })
    }

    // breaks-if: the list of roots is read once at the first scan, so an account that runs for the first time needs a restart
    func testASessionDirectoryCreatedWhileRunningIsPickedUp() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let index = makeAppIndex()
        XCTAssertEqual(tokens(index.rebuild()), 150)

        // The watcher reports the first file the new account writes.
        let account = try makeAccount("1-a@example.com")
        let file = try write([line(messageID: "m2")], to: account, name: "run")
        let store = index.rebuild(changed: FileChangeBatch(changes: [change(file, .created)]))

        XCTAssertEqual(tokens(store), 300)
    }

    // breaks-if: a change in the set of roots no longer forces a full scan, so a `projects` created with files already in it is missed
    func testANewRootIsReadInWholeEvenWhenTheBatchNamesOnlyOneOfItsFiles() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let index = makeAppIndex()
        _ = index.rebuild()

        let account = try makeAccount("1-a@example.com")
        let older = try write([line(messageID: "m2")], to: account, name: "older")
        let newer = try write([line(messageID: "m3")], to: account, name: "newer")
        _ = older
        let store = index.rebuild(changed: FileChangeBatch(changes: [change(newer, .created)]))

        XCTAssertEqual(tokens(store), 450)
    }

    // breaks-if: a missing `sessions/` changes what the config directory alone counts
    func testNoSessionsDirectoryLeavesTheTotalsAsTheyWere() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")

        let withSource = makeAppIndex().rebuild()
        let withoutRoots = makeIndex(roots: Roots()).rebuild()

        XCTAssertEqual(tokens(withSource), 150)
        XCTAssertEqual(withSource.events.count, withoutRoots.events.count)
    }

    // breaks-if: the extra directories are read while the cswap setting is off, or a flip is not picked up by the next full scan
    func testTheSettingTurnsTheSessionLogsOnAndOffWithoutARestart() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        try write([line(messageID: "m2")], to: account, name: "run")
        let enabled = EnabledFlag(false)
        let recorder = ParseRecorder()
        let index = makeAppIndex(settings: { CswapSettings(enabled: enabled.value) }, recorder: recorder)

        XCTAssertEqual(tokens(index.rebuild()), 150, "off: today's totals")
        XCTAssertFalse(recorder.parsed.contains { $0.contains(".claude-swap-backup") })

        enabled.value = true
        XCTAssertEqual(tokens(index.rebuild(changed: fullRescan())), 300)

        enabled.value = false
        XCTAssertEqual(tokens(index.rebuild(changed: fullRescan())), 150)
    }

    private final class EnabledFlag: @unchecked Sendable {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    // breaks-if: the index keeps counting files of a root that left the list, so a removed account's logs stay in the totals
    func testRemovingASessionDirectoryTakesItsLogsOutOfTheTotals() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        let file = try write([line(messageID: "m2")], to: account, name: "run")
        let index = makeAppIndex()
        XCTAssertEqual(tokens(index.rebuild()), 300)

        try FileManager.default.removeItem(at: account.deletingLastPathComponent())
        // FSEvents reports the files and the directory that went.
        let batch = FileChangeBatch(changes: [
            change(file, .removed),
            FileChange(
                path: ConfigDirectoryWatcher.resolvedPath(sessions.path) + "/1-a@example.com",
                flags: [.removed, .isDirectory]
            ),
        ])

        XCTAssertEqual(tokens(index.rebuild(changed: batch)), 150)
        XCTAssertEqual(tokens(index.rebuild()), 150, "a fresh scan agrees")
    }

    // breaks-if: a reply that two files carry is counted by both for as long as the move is under way, or dropped when its first file goes
    func testMovingLogsFromASessionDirectoryIntoTheConfigDirectoryKeepsTheTotals() throws {
        let account = try makeAccount("1-a@example.com")
        let source = try write(
            [line(messageID: "m1"), line(messageID: "m2", hoursAgo: 30 * 24)],
            to: account, name: "run"
        )
        try write([line(messageID: "m3")], to: mainProjects, name: "main")
        let index = makeAppIndex()
        let before = tokens(index.rebuild())
        XCTAssertEqual(before, 450)

        // `cswap run --share-history` moves the profile's logs into `~/.claude`.
        let target = mainProjects.appendingPathComponent("-tmp-proj/run.jsonl")
        try FileManager.default.moveItem(at: source, to: target)
        let moved = index.rebuild(changed: FileChangeBatch(changes: [
            change(source, .removed), change(target, .created),
        ]))
        XCTAssertEqual(tokens(moved), before)

        // A full scan of the same disk, and a fresh index, agree.
        XCTAssertEqual(tokens(index.rebuild()), before)
        XCTAssertEqual(tokens(makeAppIndex().rebuild()), before)
    }

    // breaks-if: the new copy is registered before the old one is released and the reply is counted twice in between
    func testACopyThatExistsInBothPlacesForAWhileCountsOnce() throws {
        let account = try makeAccount("1-a@example.com")
        let source = try write([line(messageID: "m1")], to: account, name: "run")
        let index = makeAppIndex()
        XCTAssertEqual(tokens(index.rebuild()), 150)

        let target = mainProjects.appendingPathComponent("-tmp-proj/run.jsonl")
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: source, to: target)
        XCTAssertEqual(
            tokens(index.rebuild(changed: FileChangeBatch(changes: [change(target, .created)]))),
            150
        )

        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(
            tokens(index.rebuild(changed: FileChangeBatch(changes: [change(source, .removed)]))),
            150
        )
    }

    // breaks-if: a renamed session directory drops its logs, or counts them under both the old and the new name
    func testRenamingASessionDirectoryKeepsTheTotals() throws {
        let account = try makeAccount("1-a@example.com")
        try write([line(messageID: "m1"), line(messageID: "m2", hoursAgo: 30 * 24)], to: account, name: "run")
        let index = makeAppIndex()
        let before = tokens(index.rebuild())
        XCTAssertEqual(before, 300)

        // A slot number changes: cswap renames the directory.
        let renamed = sessions.appendingPathComponent("2-a@example.com", isDirectory: true)
        try FileManager.default.moveItem(at: account.deletingLastPathComponent(), to: renamed)
        let batch = FileChangeBatch(changes: [
            FileChange(
                path: ConfigDirectoryWatcher.resolvedPath(renamed.path),
                flags: [.renamed, .isDirectory]
            ),
        ])

        XCTAssertEqual(tokens(index.rebuild(changed: batch)), before)
    }

    // breaks-if: the index lists or enumerates a session directory itself instead of only its `projects`
    func testNothingOutsideProjectsInASessionDirectoryIsOpened() throws {
        let account = try makeAccount("1-a@example.com")
        let accountDirectory = account.deletingLastPathComponent()
        let inside = try write([line(messageID: "m1")], to: account, name: "run")
        // Files that look like logs, beside `projects` and beside the account.
        let history = accountDirectory.appendingPathComponent("history.jsonl")
        try Data((line(messageID: "h1") + "\n").utf8).write(to: history)
        try Data("{\"token\":\"secret\"}".utf8).write(to: accountDirectory.appendingPathComponent(".credentials.json"))
        let stray = sessions.appendingPathComponent("stray.jsonl")
        try Data((line(messageID: "h2") + "\n").utf8).write(to: stray)
        let recorder = ParseRecorder()
        let index = makeAppIndex(recorder: recorder)

        let store = index.rebuild()
        XCTAssertEqual(tokens(store), 150)
        // A batch naming them, as a watcher on `sessions/` delivers, changes nothing either.
        let batch = FileChangeBatch(changes: [change(history, .modified), change(stray, .modified)])
        XCTAssertEqual(tokens(index.rebuild(changed: batch)), 150)

        XCTAssertEqual(recorder.parsed.map { ConfigDirectoryWatcher.resolvedPath($0) },
                       [ConfigDirectoryWatcher.resolvedPath(inside.path)])
    }

    // breaks-if: an unreadable session directory raises or empties the scan instead of counting for nothing
    func testASessionDirectoryThatCannotBeReadDoesNotStopTheOthers() throws {
        let locked = try makeAccount("1-locked@example.com")
        try write([line(messageID: "m1")], to: locked, name: "run")
        let readable = try makeAccount("2-ok@example.com")
        try write([line(messageID: "m2")], to: readable, name: "run")
        try write([line(messageID: "m3")], to: mainProjects, name: "main")
        let lockedAccount = locked.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedAccount.path)
        try XCTSkipIf(
            FileManager.default.isReadableFile(atPath: lockedAccount.path),
            "permissions are not enforced for this user"
        )

        XCTAssertEqual(tokens(makeAppIndex().rebuild()), 300)
    }

    // breaks-if: a `projects` directory the enumerator cannot open raises or hides the other roots
    func testAProjectsDirectoryThatCannotBeReadCountsForNothing() throws {
        let locked = try makeAccount("1-locked@example.com")
        try write([line(messageID: "m1")], to: locked, name: "run")
        let readable = try makeAccount("2-ok@example.com")
        try write([line(messageID: "m2")], to: readable, name: "run")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        try XCTSkipIf(
            FileManager.default.isReadableFile(atPath: locked.path),
            "permissions are not enforced for this user"
        )

        XCTAssertEqual(tokens(makeAppIndex().rebuild()), 150)
    }

    // MARK: - The index with explicit roots

    // breaks-if: a directory handed in that does not exist stops the scan or is counted as a root with files
    func testAnExtraDirectoryThatDoesNotExistCountsForNothing() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let roots = Roots()
        roots.directories = [home.appendingPathComponent("nowhere/projects", isDirectory: true)]

        XCTAssertEqual(tokens(makeIndex(roots: roots).rebuild()), 150)
    }

    // breaks-if: the same directory handed in twice, or the config directory's own `projects`, is enumerated once per mention
    func testADirectoryListedTwiceOrAsTheConfigDirectoryCountsOnce() throws {
        try write([line(messageID: "m1", inputTokens: 100, outputTokens: 0), line(messageID: "m1b", inputTokens: 10, outputTokens: 0)],
                  to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        try write([line(messageID: "m2", inputTokens: 1000, outputTokens: 0)], to: account, name: "run")
        let roots = Roots()
        roots.directories = [mainProjects, account, account]
        let recorder = ParseRecorder()

        let store = makeIndex(roots: roots, recorder: recorder).rebuild()

        XCTAssertEqual(tokens(store), 1110)
        XCTAssertEqual(recorder.parsed.count, 2, "each file is opened once")
    }

    // breaks-if: a scoped rebuild over an unchanged set of roots falls back to a full scan
    func testAnUnchangedSetOfRootsKeepsTheScopedRebuildScoped() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        let run = try write([line(messageID: "m2")], to: account, name: "run")
        let recorder = ParseRecorder()
        let roots = Roots()
        roots.directories = [account]
        let index = makeIndex(roots: roots, recorder: recorder)
        _ = index.rebuild()
        recorder.reset()

        try Data((line(messageID: "m2") + "\n" + line(messageID: "m3") + "\n").utf8).write(to: run)
        let store = index.rebuild(changed: FileChangeBatch(changes: [change(run, .modified)]))

        XCTAssertEqual(tokens(store), 450)
        XCTAssertEqual(recorder.parsed.map { ($0 as NSString).lastPathComponent }, ["run.jsonl"])
    }

    // breaks-if: a path that is under no root is keyed anyway, so a stray file is parsed
    func testAChangeOutsideEveryRootIsIgnored() throws {
        try write([line(messageID: "m1")], to: mainProjects, name: "main")
        let account = try makeAccount("1-a@example.com")
        let roots = Roots()
        roots.directories = [account]
        let recorder = ParseRecorder()
        let index = makeIndex(roots: roots, recorder: recorder)
        _ = index.rebuild()
        recorder.reset()

        let stray = home.appendingPathComponent("elsewhere.jsonl")
        try Data((line(messageID: "x") + "\n").utf8).write(to: stray)
        let store = index.rebuild(changed: FileChangeBatch(changes: [change(stray, .created)]))

        XCTAssertEqual(tokens(store), 150)
        XCTAssertEqual(recorder.parsed, [])
    }

    // breaks-if: sessionFileURLs(inProjectsDirectories:) keeps one directory's order instead of sorting all of them together
    func testFileURLsFromSeveralDirectoriesAreOneSortedList() throws {
        let b = try makeAccount("2-b@example.com")
        let a = try makeAccount("1-a@example.com")
        try write([line()], to: b, name: "two")
        try write([line()], to: a, name: "one")
        try write([line()], to: mainProjects, name: "zero")

        let urls = SessionLogParser.sessionFileURLs(inProjectsDirectories: [b, a, mainProjects])

        XCTAssertEqual(urls.map(\.path), urls.map(\.path).sorted())
        XCTAssertEqual(urls.count, 3)
        XCTAssertEqual(SessionLogParser.sessionFileURLs(inProjectsDirectories: []), [])
    }

    // breaks-if: sessionFileURLs stops dropping a path that two roots both reach, so nested roots or a root handed in twice list a file twice
    func testAFileReachedByTwoRootsIsListedOnce() throws {
        let account = try makeAccount("1-a@example.com")
        try write([line()], to: account, name: "run")

        let urls = SessionLogParser.sessionFileURLs(
            inProjectsDirectories: [account, account, account.deletingLastPathComponent()]
        )

        XCTAssertEqual(urls.count, 1)
    }
}
