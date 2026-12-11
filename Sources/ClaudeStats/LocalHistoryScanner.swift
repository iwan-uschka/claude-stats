import ClaudeStatsCore
import Foundation

/// The launch sequence and the rebuild loop for the local session history,
/// split out of `AppDelegate` so a test can drive the order of events without
/// AppKit, a real file watcher or a real index.
///
/// Launch order, which `launch()` guarantees:
/// 1. The watcher starts. It reports only events from its start on, so a write
///    made while the first scan runs is reported instead of lost.
/// 2. The first scan is queued as a synthetic full-rescan batch, whether or not
///    the watcher started: the scan is the only source of the history.
///
/// Nothing is read before `launch()`, so the caller can create the status item
/// first. Every `rebuild` call runs on `queue`, which keeps a non-thread-safe
/// index confined to one thread.
final class LocalHistoryScanner<Output>: @unchecked Sendable {
    typealias BatchHandler = @Sendable (FileChangeBatch) -> Void

    private let queue: DispatchQueue
    private let coalescer: RebuildCoalescer
    private let startWatching: (@escaping BatchHandler) throws -> Void
    private let rebuild: @Sendable (FileChangeBatch?) -> Output
    private let deliver: (@escaping () -> Void) -> Void
    private let publish: (Output) -> Void

    /// - Parameters:
    ///   - startWatching: Starts the file watcher and routes its batches to the
    ///     handler it is given. May throw.
    ///   - rebuild: Rebuilds the history from a batch. Runs on `queue`.
    ///   - deliver: Hands a block to the thread that owns the UI (the main queue).
    ///   - publish: Receives each rebuild's output, inside `deliver`.
    init(
        queue: DispatchQueue,
        coalescer: RebuildCoalescer = RebuildCoalescer(),
        startWatching: @escaping (@escaping BatchHandler) throws -> Void,
        rebuild: @escaping @Sendable (FileChangeBatch?) -> Output,
        deliver: @escaping (@escaping () -> Void) -> Void,
        publish: @escaping (Output) -> Void
    ) {
        self.queue = queue
        self.coalescer = coalescer
        self.startWatching = startWatching
        self.rebuild = rebuild
        self.deliver = deliver
        self.publish = publish
    }

    /// Starts the watcher, then queues the first scan. A watcher that fails to
    /// start is logged and does not stop the scan.
    func launch() {
        do {
            try startWatching { [weak self] batch in self?.handle(batch) }
        } catch {
            print("[ClaudeStats] Failed to start config-directory watcher: \(error)")
        }
        rescan()
    }

    /// Queues a scan of the whole corpus, the way the first one runs. For a
    /// change the watcher cannot report, such as a setting that adds or removes
    /// a directory of logs.
    func rescan() {
        handle(FileChangeBatch(changes: [FileChange(path: "", flags: [.requiresRescan])]))
    }

    /// The batch decides both whether to rebuild and what to reparse. Only
    /// `.jsonl` content changes matter, plus the two signals that say the batch
    /// is an incomplete account of what happened: a dropped-events rescan, and a
    /// removed or renamed directory, for which FSEvents names no children.
    /// Anything else is `todos/`-style noise and is dropped here.
    ///
    /// Bursts collapse via the coalescer: at most one rebuild runs and one
    /// waits, and the waiting one's changes accumulate for it to drain.
    func handle(_ batch: FileChangeBatch) {
        guard batch.requiresFullRescan
                || batch.containsRemovedOrRenamedDirectory
                || !batch.contentChanges(withExtension: "jsonl").isEmpty
        else { return }

        guard coalescer.enqueue(batch) else { return }

        queue.async { [self] in
            // Drain before the rebuild: changes that land mid-rebuild must
            // queue a follow-up carrying their own paths.
            let changes = coalescer.drain()
            let output = rebuild(changes)
            deliver { [self] in publish(output) }
        }
    }
}
