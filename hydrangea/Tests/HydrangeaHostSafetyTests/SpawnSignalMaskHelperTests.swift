#if os(Linux)
import Foundation
import Glibc
import Testing

@_spi(HostSafety) import HydrangeaHostSafety

/// `SpawnSignalMask` is what gives a spawned child an empty signal mask on Linux. A child takes the
/// mask of the thread that spawns it, and every thread but the main one blocks SIGHUP, SIGINT and
/// SIGTERM, so without it a child started from a Swift `Task` or a dispatch queue can never receive
/// them. These tests spawn real children from both places, read the mask they really have
/// (`SigBlk` in `/proc/<pid>/status`) and send them SIGTERM.
///
/// Every wait is bounded and every child is killed and reaped on every path.
@Suite("SpawnSignalMask", .serialized)
struct SpawnSignalMaskHelperTests {
    /// Signals 1 (HUP), 2 (INT) and 15 (TERM): bit n-1 of `SigBlk` is signal n.
    private static let stopSignalBits: UInt64 = (1 << 0) | (1 << 1) | (1 << 14)

    fileprivate enum Caller: String, CaseIterable, Sendable {
        case swiftTask
        case dispatchQueue
    }

    fileprivate enum Launch: String, CaseIterable, Sendable {
        /// `posix_spawn` with the helper's attributes.
        case posixSpawnAttributes
        /// Foundation's `Process`, with the calling thread's mask emptied around `run()`.
        case processRun
    }

    /// Runs `body` on a Swift concurrency thread or on a dispatch queue thread: both carry the
    /// blocked mask the helper exists for.
    fileprivate static func from<T: Sendable>(
        _ caller: Caller, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        switch caller {
        case .swiftTask:
            return try await Task { try body() }.value
        case .dispatchQueue:
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result { try body() })
                }
            }
        }
    }

    /// A child under test: always killed and reaped by `finish()`.
    private final class Child: @unchecked Sendable {
        let pid: pid_t
        private let process: Process?
        private var exitStatus: Int32?

        init(pid: pid_t, process: Process?) {
            self.pid = pid
            self.process = process
        }

        /// The child's `SigBlk`, or nil when `/proc` has no such line.
        var sigBlk: UInt64? {
            let text = (try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)) ?? ""
            for line in text.split(separator: "\n") where line.hasPrefix("SigBlk:") {
                return UInt64(
                    line.dropFirst("SigBlk:".count).trimmingCharacters(in: .whitespaces), radix: 16)
            }
            return nil
        }

        /// Waits for the child to end, at most `seconds`; the exit status, or nil on timeout.
        func waitForExit(seconds: Double) -> Int32? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let status = pollExit() { return status }
                usleep(10_000)
            }
            return pollExit()
        }

        /// The child's exit code, 128 + the signal that ended it, or nil while it still runs.
        private func pollExit() -> Int32? {
            if let process {
                guard !process.isRunning else { return nil }
                return process.terminationReason == .exit
                    ? process.terminationStatus : 128 + process.terminationStatus
            }
            if let exitStatus { return exitStatus }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            guard result == pid else { return nil }
            let signal = status & 0x7f
            let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
            exitStatus = code
            return code
        }

        func finish() {
            kill(pid, SIGKILL)
            _ = waitForExit(seconds: 5)
        }
    }

    private static func spawn(_ launch: Launch, arguments: [String]) throws -> Child {
        switch launch {
        case .posixSpawnAttributes:
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] =
                (["/bin/sh"] + arguments).map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            let result = SpawnSignalMask.withEmptyMaskAttributes { attributes in
                posix_spawn(&pid, "/bin/sh", nil, attributes, argv, environ)
            }
            guard result == 0 else { throw SpawnFailure(code: result) }
            return Child(pid: pid, process: nil)
        case .processRun:
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = arguments
            try SpawnSignalMask.withEmptyMaskForSpawn { try process.run() }
            return Child(pid: process.processIdentifier, process: process)
        }
    }

    private struct SpawnFailure: Error { let code: Int32 }

    /// Leaves `$1` once the SIGTERM trap is installed, then parks; on SIGTERM exits 7.
    private static let trapScript =
        #"trap 'kill $p 2>/dev/null; exit 7' TERM; sleep 60 & p=$!; : > "$1"; wait"#

    @Test(
        "the child has HUP, INT and TERM unblocked and ends on SIGTERM",
        arguments: Caller.allCases, Launch.allCases)
    fileprivate func childMaskIsClearAndSigtermEndsIt(caller: Caller, launch: Launch) async throws {
        // A plain `sleep`: default SIGTERM action, so a blocked TERM means it never ends.
        let child = try await Self.from(caller) { try Self.spawn(launch, arguments: ["-c", "exec sleep 60"]) }
        defer { child.finish() }
        // `exec` may not have run yet when /proc is read, but the mask is set before it either way.
        let mask = try #require(child.sigBlk, "no SigBlk line for pid \(child.pid)")
        #expect(
            mask & Self.stopSignalBits == 0,
            "SigBlk \(String(mask, radix: 16)) blocks HUP/INT/TERM (bits \(String(mask & Self.stopSignalBits, radix: 2)))")
        kill(child.pid, SIGTERM)
        let status = child.waitForExit(seconds: 3)
        #expect(status == 128 + SIGTERM, "the child was still running 3 s after SIGTERM (status \(String(describing: status)))")
    }

}
#endif
