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

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spawn-signal-mask-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sigBlk(fromStatusLine output: String) -> UInt64? {
        for line in output.split(separator: "\n") where line.hasPrefix("SigBlk:") {
            return UInt64(line.dropFirst("SigBlk:".count).trimmingCharacters(in: .whitespaces), radix: 16)
        }
        return nil
    }

    /// Polls for `url` to exist, for at most `seconds`.
    private func waitForFile(_ url: URL, seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The script a child runs: leave `$1` once the SIGTERM trap is installed and the child is
    /// parked, and on SIGTERM write `term` to `$2` and exit 7. The background `sleep` is the long
    /// task; the trap ends it so no descendant keeps the output pipes open.
    private static let trapScript =
        #"trap 'echo term > "$2"; kill $p 2>/dev/null; exit 7' TERM; sleep 60 & p=$!; : > "$1"; wait"#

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

    @Test("runRedirected: the child's mask has HUP, INT and TERM clear", arguments: Caller.allCases)
    fileprivate func runRedirectedChildMaskIsClear(caller: Caller) async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("out.txt")
        let result = try await Self.from(caller) {
            try await GitRunner(executable: "/bin/sh").runRedirected(
                ["-c", "grep '^SigBlk:' /proc/$$/status"], in: "/", stdoutFile: output, timeout: 20)
        }
        #expect(result.status == 0)
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        let mask = try #require(sigBlk(fromStatusLine: text), "no SigBlk in \(text)")
        #expect(
            mask & Self.stopSignalBits == 0,
            "SigBlk \(String(mask, radix: 16)) still blocks HUP/INT/TERM (bits \(String(mask & Self.stopSignalBits, radix: 2)))")
    }

    @Test("a timeout's SIGTERM reaches the child's handler well inside the SIGKILL grace")
    func timeoutSigtermIsHandled() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("ready")
        let termed = directory.appendingPathComponent("termed")
        let started = Date()
        do {
            _ = try await GitRunner(executable: "/bin/sh").run(
                ["-c", Self.trapScript, "sh", ready.path, termed.path], in: "/", timeout: 1.0)
            Issue.record("the run was expected to time out")
        } catch let error as GitError {
            guard case .timedOut = error else { throw error }
        }
        let elapsed = Date().timeIntervalSince(started)
        let text = (try? String(contentsOf: termed, encoding: .utf8)) ?? ""
        #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == "term", "the child never ran its SIGTERM handler")
        // The SIGKILL follows 3 s after the SIGTERM; a child that handled the SIGTERM ends at once.
        #expect(elapsed < 3.0, "the timeout took \(elapsed) s: the SIGTERM grace was waited out")
    }

    @Test("a cancel's SIGTERM reaches the child's handler")
    func cancelSigtermIsHandled() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("ready")
        let termed = directory.appendingPathComponent("termed")
        let task = Task {
            try await GitRunner(executable: "/bin/sh").run(
                ["-c", Self.trapScript, "sh", ready.path, termed.path], in: "/", timeout: 60)
        }
        let isReady = await waitForFile(ready, seconds: 10)
        #expect(isReady, "the child never became ready")
        task.cancel()
        // A cancelled run throws once the child is gone; the cancel grace is only 250 ms, so the
        // handler must have run before the SIGKILL for the marker to exist.
        _ = await task.result
        let termedSeen = await waitForFile(termed, seconds: 3)
        #expect(termedSeen, "the child never ran its SIGTERM handler before the SIGKILL")
    }
}
#endif
