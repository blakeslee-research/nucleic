#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import HydrangeaWorkspacesLinux

/// `HostKernelSpawn` starts the container runtime, the micro-VM VMM and virtiofsd with `posix_spawn`,
/// from whatever thread the engine runs on, and a child takes that thread's signal mask: on a Swift
/// concurrency or dispatch thread SIGHUP, SIGINT and SIGTERM are blocked, so a runtime child used to
/// start unable to receive them. The spawn now carries an empty mask (`SpawnSignalMask`). These tests
/// read the mask the child really has (`SigBlk` in `/proc/<pid>/status`) and signal it.
///
/// Every wait is bounded and every child is SIGKILLed and reaped on the way out.
@Suite("HostKernelSpawn: the child's signal mask", .serialized)
struct HostKernelSpawnSignalMaskTests {
    /// Signals 1 (HUP), 2 (INT) and 15 (TERM): bit n-1 of `SigBlk` is signal n.
    private static let stopSignalBits: UInt64 = (1 << 0) | (1 << 1) | (1 << 14)

    fileprivate enum Caller: String, CaseIterable, Sendable {
        case swiftTask
        case dispatchQueue
    }

    /// Spawns `/bin/sh` with `arguments` (stdio on /dev/null) from a Swift `Task` or from a dispatch
    /// queue thread: both carry the blocked mask.
    private static func spawn(_ arguments: [String], from caller: Caller) async throws -> pid_t {
        let body: @Sendable () throws -> pid_t = {
            let null = open("/dev/null", O_RDWR | O_CLOEXEC)
            defer { close(null) }
            return try HostKernelSpawn.spawn(
                "/bin/sh", ["-c"] + arguments, stdin: null, stdout: null, stderr: null)
        }
        switch caller {
        case .swiftTask:
            return try await Task { try body() }.value
        case .dispatchQueue:
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(with: Result { try body() }) }
            }
        }
    }

    /// The child's exit code, 128 + the signal that ended it, or nil while it still runs. Reaps it.
    private static func pollExit(_ pid: pid_t) -> Int32? {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        // ECHILD: already reaped by an earlier poll, so there is nothing left to wait for.
        if result < 0, errno == ECHILD { return -1 }
        guard result == pid else { return nil }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    private static func waitForExit(_ pid: pid_t, seconds: Double) async -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let status = pollExit(pid) { return status }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return pollExit(pid)
    }

    private static func sigBlk(of pid: pid_t) -> UInt64? {
        let text = (try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") where line.hasPrefix("SigBlk:") {
            return UInt64(line.dropFirst("SigBlk:".count).trimmingCharacters(in: .whitespaces), radix: 16)
        }
        return nil
    }

    private static func waitForFile(_ path: String, seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return FileManager.default.fileExists(atPath: path)
    }

    /// Kills and reaps whatever is left of `pid`, bounded.
    private static func finish(_ pid: pid_t) async {
        kill(pid, SIGKILL)
        _ = await waitForExit(pid, seconds: 5)
    }

    @Test("the child's mask has HUP, INT and TERM clear and SIGTERM ends it", arguments: Caller.allCases)
    fileprivate func sigtermEndsTheChild(caller: Caller) async throws {
        let pid = try await Self.spawn(["exec sleep 60"], from: caller)
        let mask = Self.sigBlk(of: pid)
        kill(pid, SIGTERM)
        let status = await Self.waitForExit(pid, seconds: 3)
        await Self.finish(pid)
        let observed = try #require(mask, "no SigBlk for pid \(pid)")
        #expect(
            observed & Self.stopSignalBits == 0,
            "SigBlk \(String(observed, radix: 16)) blocks HUP/INT/TERM (bits \(String(observed & Self.stopSignalBits, radix: 2)))")
        #expect(status == 128 + SIGTERM, "the child was still running 3 s after SIGTERM (status \(String(describing: status)))")
    }

    @Test("a child's SIGTERM handler runs", arguments: Caller.allCases)
    fileprivate func sigtermHandlerRuns(caller: Caller) async throws {
        let ready = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-kernel-spawn-ready-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: ready) }
        let script = #"trap 'kill $p 2>/dev/null; exit 7' TERM; sleep 60 & p=$!; : > "$1"; wait"#
        let pid = try await Self.spawn([script, "sh", ready], from: caller)
        let installed = await Self.waitForFile(ready, seconds: 10)
        kill(pid, SIGTERM)
        let status = await Self.waitForExit(pid, seconds: 3)
        await Self.finish(pid)
        #expect(installed, "the child never installed its trap")
        #expect(status == 7, "expected the SIGTERM trap's exit 7 within 3 s, got \(String(describing: status))")
    }
}
#endif
