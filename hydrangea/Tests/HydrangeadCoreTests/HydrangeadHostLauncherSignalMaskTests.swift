#if os(Linux)
import Foundation
import Glibc
import HydrangeadCore
import HydrangeaRuntime
import HydrangeaWorkspaces
import Testing

/// `HydrangeadHostLauncher`'s Linux children are `posix_spawn`ed from whatever thread launches them,
/// and a child takes that thread's signal mask: on a Swift concurrency or dispatch thread SIGHUP,
/// SIGINT and SIGTERM are blocked, so an agent or host-run child used to start unable to receive them.
/// The spawn now carries an empty mask (`SpawnSignalMask`). These tests read the mask the child really
/// has (`SigBlk` in `/proc/<pid>/status`) and signal it.
///
/// Every wait is bounded and every child is SIGKILLed on the way out.
@Suite("HydrangeadHostLauncher: the child's signal mask", .serialized)
struct HydrangeadHostLauncherSignalMaskTests {
    /// Signals 1 (HUP), 2 (INT) and 15 (TERM): bit n-1 of `SigBlk` is signal n.
    private static let stopSignalBits: UInt64 = (1 << 0) | (1 << 1) | (1 << 14)

    fileprivate enum Caller: String, CaseIterable, Sendable {
        case swiftTask
        case dispatchQueue
    }

    /// Launches from a Swift `Task` or from a dispatch queue thread: both carry the blocked mask.
    private static func launch(_ spec: ProcessSpec, from caller: Caller) async throws -> any ProcessHandle {
        switch caller {
        case .swiftTask:
            return try await Task { try await HydrangeadHostLauncher().launch(spec) }.value
        case .dispatchQueue:
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    Task {
                        do { continuation.resume(returning: try await HydrangeadHostLauncher().launch(spec)) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
            }
        }
    }

    /// The exit status a handle reports, delivered to a lock so a test can poll it under a bound
    /// (`wait()` itself has none).
    private final class ExitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int32?
        func set(_ value: Int32) { lock.withLock { status = value } }
        var value: Int32? { lock.withLock { status } }
    }

    private static func watchExit(of handle: any ProcessHandle) -> ExitBox {
        let box = ExitBox()
        Task { box.set(await handle.wait()) }
        return box
    }

    private static func waitFor(_ box: ExitBox, seconds: Double) async -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let status = box.value { return status }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return box.value
    }

    private static func sigBlk(of pid: Int32) -> UInt64? {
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

    private static func spec(_ arguments: [String]) -> ProcessSpec {
        ProcessSpec(
            executable: "/bin/sh", args: arguments,
            cwd: FileManager.default.temporaryDirectory.path, stdinMode: .closed)
    }

    @Test("the child's mask has HUP, INT and TERM clear and SIGTERM ends it", arguments: Caller.allCases)
    fileprivate func sigtermEndsTheChild(caller: Caller) async throws {
        let handle = try await Self.launch(Self.spec(["-c", "exec sleep 60"]), from: caller)
        let exit = Self.watchExit(of: handle)
        defer { handle.sendSignal(SIGKILL) }
        let mask = try #require(Self.sigBlk(of: handle.processID), "no SigBlk for pid \(handle.processID)")
        #expect(
            mask & Self.stopSignalBits == 0,
            "SigBlk \(String(mask, radix: 16)) blocks HUP/INT/TERM (bits \(String(mask & Self.stopSignalBits, radix: 2)))")
        handle.sendSignal(SIGTERM)
        let status = await Self.waitFor(exit, seconds: 3)
        #expect(status == SIGTERM, "the child was still running 3 s after SIGTERM (status \(String(describing: status)))")
    }

    @Test("a child's SIGTERM handler runs", arguments: Caller.allCases)
    fileprivate func sigtermHandlerRuns(caller: Caller) async throws {
        let ready = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-launcher-ready-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: ready) }
        let script = #"trap 'kill $p 2>/dev/null; exit 7' TERM; sleep 60 & p=$!; : > "$1"; wait"#
        let handle = try await Self.launch(Self.spec(["-c", script, "sh", ready]), from: caller)
        let exit = Self.watchExit(of: handle)
        defer { handle.sendSignal(SIGKILL) }
        #expect(await Self.waitForFile(ready, seconds: 10), "the child never installed its trap")
        handle.sendSignal(SIGTERM)
        let status = await Self.waitFor(exit, seconds: 3)
        #expect(status == 7, "expected the SIGTERM trap's exit 7 within 3 s, got \(String(describing: status))")
    }
}
#endif
