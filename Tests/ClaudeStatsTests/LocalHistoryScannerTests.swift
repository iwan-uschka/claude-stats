import XCTest
@testable import ClaudeStats
@testable import ClaudeStatsCore

/// Drives the launch sequence `AppDelegate` uses, with a fake watcher and a
/// fake index, so the order of events is asserted without AppKit or disk.
final class LocalHistoryScannerTests: XCTestCase {
    private struct WatcherFailure: Error {}

    /// Thread-safe event log shared by the fakes.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        private(set) var rebuildBatches: [FileChangeBatch?] = []
        var handler: LocalHistoryScanner<Int>.BatchHandler?

        func record(_ event: String, batch: FileChangeBatch? = nil) {
            lock.lock(); defer { lock.unlock() }
            items.append(event)
            if event == "rebuild" { rebuildBatches.append(batch) }
        }
        var events: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func makeScanner(
        log: Log,
        queue: DispatchQueue = DispatchQueue(label: "test.rebuild"),
        watcherFails: Bool = false,
        published: XCTestExpectation? = nil,
        publishedValues: PublishedValues = PublishedValues()
    ) -> LocalHistoryScanner<Int> {
        LocalHistoryScanner<Int>(
            queue: queue,
            startWatching: { handler in
                log.record("watch")
                log.handler = handler
                if watcherFails { throw WatcherFailure() }
            },
            rebuild: { batch in
                log.record("rebuild", batch: batch)
                return log.events.filter { $0 == "rebuild" }.count
            },
            deliver: { $0() },
            publish: { value in
                publishedValues.append(value)
                published?.fulfill()
            }
        )
    }

    private final class PublishedValues: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int] = []
        func append(_ v: Int) { lock.lock(); items.append(v); lock.unlock() }
        var values: [Int] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func jsonlBatch(_ path: String = "/p/a.jsonl") -> FileChangeBatch {
        FileChangeBatch(changes: [FileChange(path: path, flags: .modified)])
    }

    func testConstructingTheScannerStartsNothing() {
        let log = Log()
        _ = makeScanner(log: log)

        XCTAssertEqual(log.events, [], "nothing may be watched or read before launch()")
    }

    func testLaunchStartsTheWatcherBeforeTheFirstScan() {
        let log = Log()
        let published = expectation(description: "first scan published")

        makeScanner(log: log, published: published).launch()
        wait(for: [published], timeout: 5)

        XCTAssertEqual(log.events, ["watch", "rebuild"])
        XCTAssertTrue(log.rebuildBatches[0]?.requiresFullRescan == true, "the first scan covers the whole corpus")
    }

    // breaks-if: launch() queues the first scan only when startWatching succeeded, so a watcher that cannot start leaves the history empty.
    func testFirstScanRunsWhenTheWatcherFailsToStart() {
        let log = Log()
        let published = expectation(description: "scan published despite watcher failure")

        makeScanner(log: log, watcherFails: true, published: published).launch()
        wait(for: [published], timeout: 5)

        XCTAssertEqual(log.events, ["watch", "rebuild"])
    }

    func testScanOutputIsPublished() {
        let log = Log()
        let published = expectation(description: "published")
        let values = PublishedValues()

        makeScanner(log: log, published: published, publishedValues: values).launch()
        wait(for: [published], timeout: 5)

        XCTAssertEqual(values.values, [1])
    }

    func testWatcherBatchAfterLaunchTriggersAFollowUpRebuild() {
        let log = Log()
        let published = expectation(description: "published")
        published.expectedFulfillmentCount = 2
        let first = expectation(description: "first scan published")
        let values = PublishedValues()
        let scanner = LocalHistoryScanner<Int>(
            queue: DispatchQueue(label: "test.followup"),
            startWatching: { log.handler = $0 },
            rebuild: { batch in log.record("rebuild", batch: batch); return 0 },
            deliver: { $0() },
            publish: { _ in
                values.append(0)
                if values.values.count == 1 { first.fulfill() }
                published.fulfill()
            }
        )
        scanner.launch()
        wait(for: [first], timeout: 5)
        // Delivered through the handler the scanner gave the watcher, after
        // the first scan finished, so it cannot merge into it.
        log.handler?(jsonlBatch("/p/new.jsonl"))
        wait(for: [published], timeout: 5)

        XCTAssertEqual(log.events.filter { $0 == "rebuild" }.count, 2)
        XCTAssertEqual(log.rebuildBatches[1]?.paths, ["/p/new.jsonl"])
    }

    // breaks-if: handle() drops the jsonl-extension filter, so todos/history noise under the watched tree triggers a rebuild.
    func testNonJsonlBatchDoesNotRebuild() {
        let log = Log()
        let queue = DispatchQueue(label: "test.noise")
        let scanner = makeScanner(log: log, queue: queue)

        scanner.handle(FileChangeBatch(changes: [FileChange(path: "/p/todos.json", flags: .modified)]))
        // Flush the scanner's serial queue: anything queued would have run before this.
        queue.sync {}

        XCTAssertEqual(log.events, [])
    }

    // breaks-if: handle() ignores requiresRescan, so a dropped-events batch leaves stale history.
    func testRescanBatchRebuildsEvenWithoutJsonlPaths() {
        let log = Log()
        let published = expectation(description: "published")
        let scanner = makeScanner(log: log, published: published)

        scanner.handle(FileChangeBatch(changes: [FileChange(path: "/p", flags: [.requiresRescan])]))
        wait(for: [published], timeout: 5)

        XCTAssertEqual(log.events, ["rebuild"])
    }

    // breaks-if: handle() lets a batch through while a rebuild is queued without merging, so a burst queues one rebuild per batch.
    func testBurstWhileQueuedMergesIntoOneFollowUp() {
        let log = Log()
        let gate = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "test.burst")
        let done = expectation(description: "both rebuilds done")
        done.expectedFulfillmentCount = 2
        let scanner = LocalHistoryScanner<Int>(
            queue: queue,
            startWatching: { _ in },
            rebuild: { batch in
                log.record("rebuild", batch: batch)
                if log.events.count == 1 { gate.wait() }
                return 0
            },
            deliver: { $0() },
            publish: { _ in done.fulfill() }
        )

        scanner.handle(jsonlBatch("/p/a.jsonl"))
        // Wait until the first rebuild is running and has drained its batch.
        while log.events.isEmpty { usleep(1000) }
        scanner.handle(jsonlBatch("/p/b.jsonl"))
        scanner.handle(jsonlBatch("/p/c.jsonl"))
        gate.signal()
        wait(for: [done], timeout: 5)

        XCTAssertEqual(log.events.count, 2)
        XCTAssertEqual(log.rebuildBatches[1]?.paths, ["/p/b.jsonl", "/p/c.jsonl"])
    }
}
