import Foundation

/// What one finished subprocess left behind. stderr is not kept: `cswap`
/// writes its human-readable warnings there, and `--json` output is the whole
/// contract.
public struct CswapProcessOutput: Sendable, Equatable {
    public let exitStatus: Int32
    public let standardOutput: Data

    public init(exitStatus: Int32, standardOutput: Data) {
        self.exitStatus = exitStatus
        self.standardOutput = standardOutput
    }
}

/// Why a subprocess produced no ``CswapProcessOutput`` at all.
public enum CswapProcessError: Error, Sendable, Equatable {
    /// `Process.run()` threw: the file vanished between the probe and the
    /// launch, it is not a valid executable, or its interpreter is missing.
    case launchFailed(String)
    /// The process was still running when the timeout ran out, or something
    /// it started still held its stdout open, and was killed.
    case timedOut(TimeInterval)
    /// The process launched but died from a signal it didn't handle (a crash,
    /// or a kill from outside), carrying the signal number.
    case killedBySignal(Int32)
}

/// Runs one subprocess to completion. The seam ``CswapQuotaProvider``'s tests
/// replace, so the suite never needs `cswap` installed.
public protocol CswapProcessRunning: Sendable {
    func run(
        executable: URL, arguments: [String], timeout: TimeInterval
    ) async throws -> CswapProcessOutput
}

/// The real runner, on `Foundation.Process`.
///
/// The wait happens on a global dispatch queue, never on the caller's thread,
/// so a slow `cswap` (a cache miss that has to go to the network) cannot stall
/// the main actor. A process still running at the timeout gets `SIGTERM`, with
/// its whole process group, then `SIGKILL` one second later if it ignored
/// that, and the caller gets ``CswapProcessError/timedOut(_:)`` either way.
///
/// Cancelling the calling task sends `SIGTERM` to a running child, and the
/// caller gets `CancellationError`. A cancel that arrives before the launch
/// stops it from launching at all. A child that ignores `SIGTERM` is still
/// bounded by the timeout.
public struct ProcessCswapRunner: CswapProcessRunning {
    public init() {}

    public func run(
        executable: URL, arguments: [String], timeout: TimeInterval
    ) async throws -> CswapProcessOutput {
        let launch = Launch()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try Self.runBlocking(
                            executable: executable, arguments: arguments, timeout: timeout, launch: launch)
                    })
                }
            }
        } onCancel: {
            launch.cancel()
        }
    }

    private static func runBlocking(
        executable: URL, arguments: [String], timeout: TimeInterval, launch: Launch
    ) throws -> CswapProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            launch.markExited()
            exited.signal()
        }

        do {
            try launch.start(process)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw CswapProcessError.launchFailed(error.localizedDescription)
        }

        // Read to EOF on its own thread: a child that fills the pipe buffer
        // would otherwise block on write while we block on exit, and the
        // deadline below has to hold even while something keeps the pipe
        // open.
        let collected = Collected()
        let reachedEOF = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            collected.data = stdout.fileHandleForReading.readDataToEndOfFile()
            reachedEOF.signal()
        }

        let deadline = DispatchTime.now() + timeout
        let group = process.processIdentifier
        guard exited.wait(timeout: deadline) == .success else {
            stop(group: group, process: process, reachedEOF: reachedEOF)
            throw CswapProcessError.timedOut(timeout)
        }
        // The child has exited, so everything it wrote is in the pipe. A
        // descendant that inherited stdout (a background cache refresher) can
        // still hold the pipe open. It gets until the deadline, then is
        // stopped so the read reaches EOF. Only output read to EOF is
        // returned, never a partial read.
        if reachedEOF.wait(timeout: deadline) == .timedOut,
            !stop(group: group, process: process, reachedEOF: reachedEOF) {
            throw CswapProcessError.timedOut(timeout)
        }
        // Checked before the signal: a cancel's own `SIGTERM` is not a crash.
        if launch.isCancelled { throw CancellationError() }
        // A signal death leaves the signal number in `terminationStatus`,
        // which would read as an exit code (SIGKILL as `exit(9)`).
        if process.terminationReason == .uncaughtSignal {
            throw CswapProcessError.killedBySignal(process.terminationStatus)
        }
        return CswapProcessOutput(exitStatus: process.terminationStatus, standardOutput: collected.data)
    }

    /// Sends `SIGTERM` to the child's whole process group, then `SIGKILL` one
    /// second later to anything still running or still holding the pipe.
    /// `Foundation.Process` starts the child as the leader of its own group
    /// (its pid is the group id), so this also reaches descendants that
    /// inherited stdout, and the reading thread gets its EOF instead of
    /// outliving the timeout. A descendant that left the group (`setsid`) is
    /// out of reach. Returns whether the pipe reached EOF.
    @discardableResult
    private static func stop(group: pid_t, process: Process, reachedEOF: DispatchSemaphore) -> Bool {
        killpg(group, SIGTERM)
        var eof = reachedEOF.wait(timeout: .now() + 1) == .success
        if !eof || process.isRunning {
            killpg(group, SIGKILL)
            if !eof { eof = reachedEOF.wait(timeout: .now() + 1) == .success }
        }
        return eof
    }

    /// Written by the reading thread, read by the waiting one only after the
    /// semaphore says the writer is done.
    private final class Collected: @unchecked Sendable {
        var data = Data()
    }

    /// Shared by the waiting thread and the task's cancellation handler,
    /// which can run before, during or after the launch, on any thread.
    private final class Launch: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var runningGroup: pid_t?

        /// Launches `process` unless the task was cancelled first. The lock is
        /// held across `run()`, so a cancel lands either before it (nothing
        /// launches) or after it (the cancel sees the pid).
        func start(_ process: Process) throws {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { throw CancellationError() }
            try process.run()
            runningGroup = process.processIdentifier
        }

        /// Called once the child has exited, so a later cancel signals nothing.
        func markExited() {
            lock.lock()
            defer { lock.unlock() }
            runningGroup = nil
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            if let runningGroup { killpg(runningGroup, SIGTERM) }
        }
    }
}
