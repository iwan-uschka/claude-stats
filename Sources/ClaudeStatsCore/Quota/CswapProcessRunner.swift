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
    /// The process was still running when the timeout ran out, and was killed.
    case timedOut(TimeInterval)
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
/// the main actor. A process still running at the timeout gets `SIGTERM`, then
/// `SIGKILL` one second later if it ignored that, and the caller gets
/// ``CswapProcessError/timedOut(_:)`` either way.
public struct ProcessCswapRunner: CswapProcessRunning {
    public init() {}

    public func run(
        executable: URL, arguments: [String], timeout: TimeInterval
    ) async throws -> CswapProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try Self.runBlocking(executable: executable, arguments: arguments, timeout: timeout)
                })
            }
        }
    }

    private static func runBlocking(
        executable: URL, arguments: [String], timeout: TimeInterval
    ) throws -> CswapProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw CswapProcessError.launchFailed(error.localizedDescription)
        }

        // Read to EOF before waiting for exit: a child that fills the pipe
        // buffer would otherwise block on write while we block on exit. Both
        // happen on their own thread so the deadline below holds even when
        // something keeps the pipe open past the process's own death (a
        // grandchild that inherited stdout): that thread is then abandoned
        // until the pipe closes, and the caller gets its answer on time.
        let collected = Collected()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            collected.data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            finished.signal()
        }

        guard finished.wait(timeout: .now() + timeout) == .timedOut else {
            return CswapProcessOutput(exitStatus: process.terminationStatus, standardOutput: collected.data)
        }
        let pid = process.processIdentifier
        process.terminate()
        if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
            kill(pid, SIGKILL)
        }
        throw CswapProcessError.timedOut(timeout)
    }

    /// Written by the reading thread, read by the waiting one only after the
    /// semaphore says the writer is done.
    private final class Collected: @unchecked Sendable {
        var data = Data()
    }
}
