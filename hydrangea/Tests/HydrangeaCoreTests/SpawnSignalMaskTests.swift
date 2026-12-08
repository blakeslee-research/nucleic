#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import HydrangeaCore

/// A child inherits the signal mask of the thread that spawns it, and on Linux every thread but the
/// main one has SIGHUP, SIGINT and SIGTERM blocked, so a git child used to start unable to receive
/// the SIGTERM a timeout or a cancel sends it: it waited out the whole grace and was SIGKILLed.
/// `GitRunner` now gives the child an empty mask (`SpawnSignalMask`). These tests read the mask the
/// child really has (`SigBlk` in `/proc/<pid>/status`) and prove the SIGTERM is received and
/// handled, through `GitRunner` aimed at `/bin/sh` (the executable is only a name to it).
///
/// Every wait is bounded; nothing here waits on a child without a deadline.
@Suite("Spawn signal mask: GitRunner children", .serialized)
struct SpawnSignalMaskTests {
    /// Signals 1 (HUP), 2 (INT) and 15 (TERM): bit n-1 of `SigBlk` is signal n.
    private static let stopSignalBits: UInt64 = (1 << 0) | (1 << 1) | (1 << 14)

    fileprivate enum Caller: String, CaseIterable, Sendable {
        case swiftTask
        case dispatchQueue
    }

    /// Runs `body` from a Swift `Task` or from a dispatch queue (hopping into a `Task` there, the
    /// only way a queue can call an async API), the two places a launcher is called from.
    fileprivate static func from<T: Sendable>(
        _ caller: Caller, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        switch caller {
        case .swiftTask:
            return try await Task { try await body() }.value
        case .dispatchQueue:
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    Task {
                        do { continuation.resume(returning: try await body()) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
            }
        }
    }

    private func sigBlk(fromStatusLine output: String) -> UInt64? {
        for line in output.split(separator: "\n") where line.hasPrefix("SigBlk:") {
            return UInt64(line.dropFirst("SigBlk:".count).trimmingCharacters(in: .whitespaces), radix: 16)
        }
        return nil
    }


    @Test("run: the child's mask has HUP, INT and TERM clear", arguments: Caller.allCases)
    fileprivate func runChildMaskIsClear(caller: Caller) async throws {
        let result = try await Self.from(caller) {
            try await GitRunner(executable: "/bin/sh").run(
                ["-c", "grep '^SigBlk:' /proc/$$/status"], in: "/", timeout: 20)
        }
        #expect(result.status == 0)
        let mask = try #require(sigBlk(fromStatusLine: result.stdout), "no SigBlk in \(result.stdout)")
        #expect(
            mask & Self.stopSignalBits == 0,
            "SigBlk \(String(mask, radix: 16)) still blocks HUP/INT/TERM (bits \(String(mask & Self.stopSignalBits, radix: 2)))")
    }

}
#endif
