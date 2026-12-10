import XCTest
import Darwin
@testable import ClaudeStatsCore

/// Full-scan cost of ``SessionCorpusIndex`` over a generated corpus, printed on
/// every run so a regression (or a speed-up) shows in the log.
///
/// The default size keeps the suite fast. Set `CLAUDE_STATS_BENCH_FILES` to
/// scale it up for a before/after comparison, for example
/// `CLAUDE_STATS_BENCH_FILES=1500 swift test --filter SessionCorpusScanBenchmarkTests`.
final class SessionCorpusScanBenchmarkTests: XCTestCase {
    private static let blocksPerFile = 40

    /// Current (not peak) resident size, or nil when `task_info` fails.
    private static func residentBytes() -> Int? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.resident_size) : nil
    }

    /// One file: per block a bulky `user` and `attachment` line, one reply
    /// written as three lines (a thinking, a text and a tool-use block share
    /// one `message.id`), and one single-line reply. Every tenth file also
    /// repeats the first ten replies of the file before it, with the original
    /// timestamps, the way a resumed session copies its history. The original
    /// file sorts first, so it keeps each reply and the index skips the copy.
    /// `replies` counts the file's own replies, not the copies, which repeat
    /// replies the file before it already counts.
    private static func fileText(file: Int, now: Date) -> (text: String, replies: Int) {
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 80)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        func line(_ id: String, _ block: Int, _ tick: Int, input: Int, stampFile: Int? = nil) -> String {
            let slot = (stampFile ?? file) * 40 + block
            let stamp = now.addingTimeInterval(-Double(slot) * 20 + Double(tick)).formatted(style)
            return #"{"type":"assistant","entrypoint":"cli","timestamp":"\#(stamp)","requestId":"req_\#(id)","sessionId":"s-\#(file)","message":{"id":"msg_\#(id)","role":"assistant","model":"claude-sonnet-5","usage":{"input_tokens":\#(input),"output_tokens":50,"cache_creation_input_tokens":10,"cache_read_input_tokens":20}}}"#
        }
        var lines: [String] = []
        var replies = 0
        for block in 0..<blocksPerFile {
            lines.append(#"{"type":"user","timestamp":"2026-07-15T10:00:00.000Z","message":{"role":"user","content":"\#(filler)"}}"#)
            lines.append(#"{"type":"attachment","timestamp":"2026-07-15T10:00:01.000Z","content":"\#(filler)"}"#)
            let id = "\(file)-\(block)"
            for tick in 0..<3 { lines.append(line(id, block, tick, input: 100 + block)) }
            lines.append(line("\(id)-b", block, 4, input: 200 + block))
            replies += 2
        }
        if file % 10 == 9, file > 0 {
            for block in 0..<10 {
                lines.append(line("\(file - 1)-\(block)", block, 0, input: 100 + block, stampFile: file - 1))
            }
        }
        return (lines.joined(separator: "\n") + "\n", replies)
    }

    func testFullScanOfGeneratedCorpus() throws {
        let fileCount = Int(ProcessInfo.processInfo.environment["CLAUDE_STATS_BENCH_FILES"] ?? "") ?? 100
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scan-bench-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("projects/-tmp-bench", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        var bytes = 0
        var expectedReplies = 0
        for file in 0..<fileCount {
            let generated = Self.fileText(file: file, now: now)
            expectedReplies += generated.replies
            bytes += generated.text.utf8.count
            try Data(generated.text.utf8).write(to: project.appendingPathComponent(String(format: "f%05d.jsonl", file)))
        }

        let residentBefore = Self.residentBytes()
        let index = SessionCorpusIndex(configDirectory: root, now: { now })
        let start = ContinuousClock.now
        let store = index.rebuild()
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let residentAfter = Self.residentBytes()
        // A signed change in current resident size, not the scan's peak. The
        // allocator can hand pages back between the two samples, so it may be
        // negative.
        let residentDelta = residentBefore.flatMap { before in
            residentAfter.map { String(format: "%+.1f MB", Double($0 - before) / 1_048_576) }
        } ?? "unavailable"
        print(String(
            format: "[bench] %d files, %.1f MB, full scan %.3f s, %d events, resident ",
            fileCount, Double(bytes) / 1_048_576, seconds, store.events.count
        ) + residentDelta)
        // Every event is recent only while the whole corpus fits inside the
        // retention window. A larger CLAUDE_STATS_BENCH_FILES folds the oldest
        // replies into the historical totals, so the event count drops.
        let spanSeconds = Double(fileCount * Self.blocksPerFile) * 20
        if spanSeconds < SessionCorpusIndex.defaultRetention {
            XCTAssertEqual(store.events.count, expectedReplies)
        } else {
            XCTAssertFalse(store.events.isEmpty)
        }
    }
}
