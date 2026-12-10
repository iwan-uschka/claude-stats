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

    // breaks-if: a non-zero exit is turned into a thrown error, or stderr starts
    // being captured into standardOutput.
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
    func testKillsAProcessThatOutlivesTheTimeout() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()
        do {
            _ = try await runner.run(
                executable: sh, arguments: ["-c", "echo $$ > \"$0\"; exec sleep 30", pidFile.path], timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .timedOut(0.3))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let childPid = try await pid(in: pidFile)
        await assertGone(childPid)
    }

    // breaks-if: the SIGKILL escalation after the one-second grace period is removed.
    func testKillsAProcessThatIgnoresSigterm() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }
        do {
            _ = try await runner.run(
                executable: sh,
                arguments: ["-c", "trap '' TERM; echo $$ > \"$0\"; while :; do sleep 1; done", pidFile.path],
                timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .timedOut(0.3))
        }
        let childPid = try await pid(in: pidFile)
        await assertGone(childPid)
    }

    /// The child's grandchild (`sleep`) shares its stdout, so the pipe reaches
    /// EOF only once both are gone. The caller must still get its answer on
    /// time.
    // breaks-if: the pipe read moves back onto the calling thread, or the
    // deadline no longer covers a pipe held open past the child's death.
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

    // breaks-if: the launch catch in `runBlocking` stops mapping a `run()` error to `launchFailed`.
    func testAMissingExecutableIsALaunchFailure() async {
        do {
            _ = try await runner.run(executable: URL(fileURLWithPath: "/nonexistent/cswap"), arguments: [], timeout: 5)
            XCTFail("expected a launch failure")
        } catch CswapProcessError.launchFailed {
        } catch {
            XCTFail("expected launchFailed, got \(error)")
        }
    }

    // breaks-if: the timeout signals only the child, not its process group, so a
    // background descendant keeps running and keeps the pipe open.
    func testATimeoutAlsoKillsDescendantsHoldingThePipe() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }
        do {
            _ = try await runner.run(
                executable: sh, arguments: ["-c", "sleep 30 & echo $! > \"$0\"; wait", pidFile.path], timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .timedOut(0.3))
        }
        let childPid = try await pid(in: pidFile)
        await assertGone(childPid)
    }

    /// The child prints and exits 0, but a background process it started still
    /// holds stdout, so the pipe never reaches EOF on its own.
    // breaks-if: a child that already exited is reported as timedOut because a
    // descendant still holds its stdout, or its complete output is dropped.
    func testReturnsTheOutputOfAChildThatExitedWhileADescendantHoldsThePipe() async throws {
        let started = Date()
        let output = try await runner.run(executable: sh, arguments: ["-c", "echo done; sleep 30 &"], timeout: 0.5)
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertEqual(String(decoding: output.standardOutput, as: UTF8.self), "done\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    /// A child that writes nothing and exits 0 returns empty output, not an
    /// error. The provider then reports the empty data as unparseable.
    func testAChildThatPrintsNothingReturnsEmptyOutput() async throws {
        let output = try await runner.run(executable: sh, arguments: ["-c", "exit 0"], timeout: 5)
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.standardOutput.isEmpty)
    }

    // breaks-if: the `terminationReason` check is dropped, so a signal death
    // reads as exit status 9.
    func testASignalDeathIsNotReportedAsAnExitStatus() async {
        do {
            _ = try await runner.run(executable: sh, arguments: ["-c", "kill -KILL $$"], timeout: 5)
            XCTFail("expected killedBySignal")
        } catch {
            XCTAssertEqual(error as? CswapProcessError, .killedBySignal(SIGKILL))
        }
    }

    // breaks-if: cancelling the task no longer signals the running child, so
    // the call waits out the full timeout.
    func testCancellingTheTaskStopsTheChild() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()
        let task = Task { [runner, sh] in
            try await runner.run(
                executable: sh, arguments: ["-c", "echo $$ > \"$0\"; exec sleep 30", pidFile.path], timeout: 10)
        }
        let childPid = try await pid(in: pidFile)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        await assertGone(childPid)
    }

    // breaks-if: a cancel that arrives before the launch is lost, and the child
    // runs anyway.
    func testACancelBeforeTheLaunchRunsNothing() async throws {
        let marker = temporaryFile()
        defer { try? FileManager.default.removeItem(at: marker) }
        let task = Task { [runner, sh] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run(executable: sh, arguments: ["-c", "touch \"$0\"", marker.path], timeout: 5)
        }
        do {
            _ = try await task.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the child ran")
    }

    // MARK: - Helpers

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    /// The pid a child wrote to `file`, polling until the write has landed.
    private func pid(in file: URL) async throws -> pid_t {
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            if let text = try? String(contentsOf: file, encoding: .utf8),
                let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(
            domain: "ProcessCswapRunnerTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "the child never wrote its pid to \(file.path)"])
    }

    /// Polls until `pid` is gone, then fails if it isn't. A killed child stays
    /// a zombie until it is reaped, and `kill(pid, 0)` still succeeds for a
    /// zombie, so a single check right away could fail even when the kill
    /// worked. A survivor's whole group is killed so no test leaves an orphan
    /// behind.
    private func assertGone(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            if kill(pid, 0) == -1, errno == ESRCH { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        killpg(pid, SIGKILL)
        kill(pid, SIGKILL)
        XCTFail("process \(pid) is still running", file: file, line: line)
    }
}
