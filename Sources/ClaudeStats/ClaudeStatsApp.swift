import AppKit
import ClaudeStatsCore
import Foundation

/// Pure-AppKit entry point: a menu bar (accessory) app with no dock icon and no
/// main window. SwiftUI is hosted inside the popover only.
@main
enum ClaudeStatsApp {
    /// `NSApplication.delegate` is unowned — keep a strong reference here.
    private static var delegate: AppDelegate?

    static func main() {
        // Unbuffered so `print()` diagnostics land immediately when stdout is
        // redirected to a file — a killed (not `terminate()`d) process never
        // runs libc's normal flush-on-exit, and buffered output is lost.
        setvbuf(stdout, nil, _IONBF, 0)
        // Before anything reads the settings and before Sparkle starts, so both
        // see the copied values.
        LegacyDefaultsMigration.run()
        LegacyDefaultsMigration.removeLegacySessionCache()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        Self.delegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let quotaProvider: any QuotaProviding
    /// Best-effort reader for Claude Code's own promo notices — see
    /// `PromoNoticeProviding`. Never fails, so there is nothing to fall back to.
    private let promoNoticeProvider: any PromoNoticeProviding
    /// Only read once, at launch, to seed `AppModel`; the scanner's `publish`
    /// closure hands later generations straight to `model.updateUsageStore`
    /// instead of keeping a second copy here. Empty when a readable `~/.claude`
    /// exists, since nothing has been parsed at that point: the first scan
    /// replaces it. Cleared once `AppModel` owns the store.
    private var usageStore: (any UsageStoring)?
    /// Whether `usageStore` started out backed by `MockUsageStore` because no
    /// readable `~/.claude` was found — surfaced through `AppModel` so the
    /// popover can mark the numbers as sample data instead of showing them as real.
    private let usingSampleData: Bool

    private var statusItemController: StatusItemController?
    private var model: AppModel?
    private var watcher: ConfigDirectoryWatcher?
    /// The scanner's batch handler, kept so the watcher can be started again.
    private var watchHandler: LocalHistoryScanner<(LocalLogUsageStore, LocalStatsLoad)>.BatchHandler?
    /// Moves ``watcher`` when the paths to watch change.
    private var watchPaths: WatchPathTracker?
    private var watchCheck: Timer?
    /// Launch order and rebuild loop for the local history. `nil` on sample
    /// data. Created in `applicationDidFinishLaunching`, once the model exists.
    private var scanner: LocalHistoryScanner<(LocalLogUsageStore, LocalStatsLoad)>?

    /// Serial home of `corpusIndex`: every rebuild, the first scan included,
    /// happens here, so the index needs no locking.
    private let rebuildQueue = DispatchQueue(label: "com.creativytool.claude-stats.usage-rebuild", qos: .utility)

    /// Incremental parser state. `nil` when running on sample data. Created on
    /// the main thread in `init`, which reads no session file, then confined to
    /// `rebuildQueue`.
    private let corpusIndex: SessionCorpusIndex?

    override init() {
        // Real local-log index when `~/.claude` (or `$CLAUDE_CONFIG_DIR`) is
        // readable; the mock keeps the UI populated on a machine that has
        // never run Claude Code rather than crashing on first launch. The
        // index reads no session file here: the first scan runs on the rebuild
        // queue once the status item exists, and until it ends the model
        // holds an empty store and says the history is loading.
        let usageStore: any UsageStoring
        let usingSampleData: Bool
        do {
            let calendar = Calendar.current
            let index = try SessionCorpusIndex(
                calendar: calendar,
                cache: Self.sessionCache(timeZone: calendar.timeZone),
                // Read again on every rebuild: the Settings switch can flip
                // and an account can run for the first time while the app runs.
                extraProjectsDirectories: {
                    CswapSessionLogs.projectsDirectories(settings: CswapSettings.load(from: .standard))
                }
            )
            self.corpusIndex = index
            usageStore = LocalLogUsageStore(events: [], calendar: calendar)
            usingSampleData = false
        } catch {
            self.corpusIndex = nil
            usageStore = MockUsageStore()
            usingSampleData = true
        }
        self.usingSampleData = usingSampleData
        self.usageStore = usageStore

        // `cswap` first when it is installed and enabled (Settings, read on
        // every poll), then the statusline hook's disk cache, then Claude
        // Code's own cached `cachedUsageUtilization` blob (no setup required).
        // Still no estimate fallback: when none has a reading,
        // `AppModel.refresh()` surfaces the error rather than a guess. One
        // `ActiveAccountReader` is shared by the `cswap` and statusline
        // sources, so they parse the state file once per change between them.
        // Claude Code's cached-blob reader keeps its own fingerprint and parse.
        let activeAccount = ActiveAccountReader()
        self.quotaProvider = FreshestQuotaProvider(
            cswap: CswapQuotaProvider(
                settings: { CswapSettings.load(from: .standard) },
                activeAccount: activeAccount
            ),
            activeAccount: activeAccount
        )
        self.promoNoticeProvider = RateLimitPromoNoticeReader()

        super.init()
    }

    /// Where the parsed session files are kept between launches, or `nil`
    /// when this Mac has no caches folder, in which case every launch parses.
    static func sessionCache(
        timeZone: TimeZone,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> SessionCorpusCache? {
        SessionCorpusCache.defaultURL(
            // Only a bundle-less dev binary has no identifier. Keep its cache apart
            // from the installed app's.
            bundleIdentifier: bundleIdentifier ?? "com.creativytool.claude-stats.dev"
        ).map {
            SessionCorpusCache(url: $0, appVersion: BuildEnvironment.cacheVersion, timeZone: timeZone)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Always set in `init`; consumed here exactly once.
        guard let usageStore else { return }
        let model = AppModel(
            quotaProvider: quotaProvider,
            usageStore: usageStore,
            promoNoticeProvider: promoNoticeProvider,
            usingSampleData: usingSampleData,
            loadingLocalHistory: corpusIndex != nil,
            updater: Updater()
        )
        self.usageStore = nil
        self.model = model
        statusItemController = StatusItemController(model: model)
        model.refresh(force: true)
        model.startBackgroundPolling()
        model.startUpdater()

        // Watch only the session-log trees, not the whole config root: Claude
        // Code continuously writes `todos/`, `history.jsonl`,
        // `shell-snapshots/`, and `statsig/` under the config root, none of
        // which affect usage stats. `cswap run` sessions keep their logs under
        // `~/.claude-swap-backup/sessions/`, watched whether or not the Settings
        // switch is on, so a flip needs no new watcher: the index reads that
        // directory only while the switch is on.
        if let index = corpusIndex {
            // The index is confined to `rebuildQueue`, where `rebuild` runs.
            nonisolated(unsafe) let confinedIndex = index
            let scanner = LocalHistoryScanner<(LocalLogUsageStore, LocalStatsLoad)>(
                queue: rebuildQueue,
                startWatching: { [weak self] handler in
                    self?.watchHandler = handler
                    try self?.watchPaths?.startWatching()
                },
                rebuild: { @Sendable changes in
                    let fresh = confinedIndex.rebuild(changed: changes)
                    // Read here, beside the store it describes, so the main
                    // actor only assigns the result.
                    return (fresh, LocalStatsLoad.load(from: fresh))
                },
                deliver: { block in DispatchQueue.main.async(execute: block) },
                publish: { [weak self] fresh, localStats in
                    self?.model?.updateUsageStore(fresh, localStats: localStats)
                    // The history is already published; this refresh re-reads
                    // the statusline cache, throttled inside `AppModel`.
                    self?.model?.refresh()
                }
            )
            self.scanner = scanner
            watchPaths = WatchPathTracker(
                paths: Self.watchedPaths,
                start: { [weak self] paths in try self?.startWatcher(on: paths) ?? false },
                onMoved: { [weak scanner] in scanner?.rescan() }
            )
            model.sessionSourcesChanged = { [weak scanner] in scanner?.rescan() }
            scanner.launch()
            watchCheck = Timer.scheduledTimer(withTimeInterval: Self.watchCheckInterval, repeats: true) {
                [weak self] _ in
                self?.watchPaths?.checkForMove()
            }
        }
    }

    /// How often to look for a `cswap` directory that appeared after launch.
    private static let watchCheckInterval: TimeInterval = 30

    /// What to watch now: the session-log tree under the config directory, and
    /// the nearest existing directory above the `cswap run` logs.
    /// FSEvents reports nothing for a path that did not exist when the watch
    /// began, so the second entry moves when `~/.claude-swap-backup`, then
    /// `sessions/`, comes into being.
    private static func watchedPaths() -> [String] {
        var paths = [
            ClaudeConfigDirectory.candidate()
                .appendingPathComponent("projects", isDirectory: true)
                .path
        ]
        if let cswap = CswapSessionLogs.watchedDirectory() { paths.append(cswap.path) }
        return paths
    }

    /// Starts a watcher on `paths` and retires the previous one once the new
    /// one runs. `false` before the scanner handed over its change handler.
    private func startWatcher(on paths: [String]) throws -> Bool {
        guard let handler = watchHandler else { return false }
        let watcher = ConfigDirectoryWatcher(
            configuration: .init(paths: paths, requiresExistingPaths: false),
            onChange: handler
        )
        try watcher.start()
        self.watcher?.stop()
        self.watcher = watcher
        return true
    }
}
