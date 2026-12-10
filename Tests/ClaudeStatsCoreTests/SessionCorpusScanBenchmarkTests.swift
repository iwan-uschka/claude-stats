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

    private static func residentBytes() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.resident_size) : 0
    }

    /// One file: per block a bulky `user` and `attachment` line, one reply
    /// written as three lines (a thinking, a text and a tool-use block share
    /// one `message.id`), and one single-line reply. Every tenth file also
    /// repeats the first ten replies of the file before it, the way a resumed
    /// session copies its history.
    private static func fileText(file: Int, now: Date) -> (text: String, replies: Int) {
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 80)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        func line(_ id: String, _ block: Int, _ tick: Int, input: Int) -> String {
            let stamp = now.addingTimeInterval(-Double(file * 40 + block) * 20 + Double(tick)).formatted(style)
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
                lines.append(line("\(file - 1)-\(block)", block, 0, input: 100 + block))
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
        for file in 0..<fileCount {
            let text = Self.fileText(file: file, now: now).text
            bytes += text.utf8.count
            try Data(text.utf8).write(to: project.appendingPathComponent(String(format: "f%05d.jsonl", file)))
        }

        let residentBefore = Self.residentBytes()
        let index = SessionCorpusIndex(configDirectory: root, now: { now })
        let start = ContinuousClock.now
        let store = index.rebuild()
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let residentAfter = Self.residentBytes()
        print(String(
            format: "[bench] %d files, %.1f MB, full scan %.3f s, %d events, resident +%.1f MB",
            fileCount, Double(bytes) / 1_048_576, seconds, store.events.count,
            Double(residentAfter - residentBefore) / 1_048_576
        ))
        XCTAssertFalse(store.events.isEmpty)
    }
}
