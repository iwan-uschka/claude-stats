import XCTest
@testable import ClaudeStatsCore

/// Runs real subprocesses (`/bin/sh`, `/bin/echo`), never `cswap` itself.
final class ProcessCswapRunnerTests: XCTestCase {
    private let runner = ProcessCswapRunner()
    private let sh = URL(fileURLWithPath: "/bin/sh")

    func testCapturesStdoutAndExitStatus() async throws {
        let output = try await runner.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["status", "--json"], timeout: 5)
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertEqual(String(decoding: output.standardOutput, as: UTF8.self), "status --json\n")
    }

    func testReportsANonZeroExitAndDropsStderr() async throws {
        let output = try await runner.run(executable: sh, arguments: ["-c", "echo out; echo err >&2; exit 3"], timeout: 5)
        XCTAssertEqual(output.exitStatus, 3)
        XCTAssertEqual(String(decoding: output.standardOutput, as: UTF8.self), "out\n")
    }

    /// More than a pipe buffer (64 KB): reading only after exit would deadlock.
    func testReadsOutputLargerThanThePipeBuffer() async throws {
        let output = try await runner.run(executable: sh, arguments: ["-c", "head -c 300000 /dev/zero"], timeout: 5)
        XCTAssertEqual(output.standardOutput.count, 300_000)
    }

    // breaks-if: the deadline is not enforced, or the process is not killed.
    func testKillsAProcessThatOutlivesTheTimeout() async {
        let started = Date()
        do {
            _ = try await runner.run(executable: sh, arguments: ["-c", "exec sleep 30"], timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .timedOut(0.3))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// A grandchild holding stdout open keeps the pipe from reaching EOF after
    /// the child dies; the caller must still get its answer on time.
    func testTimesOutOnScheduleWhenAGrandchildHoldsThePipe() async {
        let started = Date()
        do {
            _ = try await runner.run(executable: sh, arguments: ["-c", "sleep 4; echo late"], timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .timedOut(0.3))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testAMissingExecutableIsALaunchFailure() async {
        do {
            _ = try await runner.run(executable: URL(fileURLWithPath: "/nonexistent/cswap"), arguments: [], timeout: 5)
            XCTFail("expected a launch failure")
        } catch CswapProcessError.launchFailed {
        } catch {
            XCTFail("expected launchFailed, got \(error)")
        }
    }
}
