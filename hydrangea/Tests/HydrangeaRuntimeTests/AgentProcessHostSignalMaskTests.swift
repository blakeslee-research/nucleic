#if os(Linux)
import Foundation
import Glibc
import HydrangeaRuntime
import Testing

/// `AgentProcessHost` starts its child with Foundation's `Process`, which spawns on the calling
/// thread, and a child takes that thread's signal mask. On Linux every thread but the main one blocks
/// SIGHUP, SIGINT and SIGTERM, so an agent used to start unable to receive the SIGTERM that stops it
/// or the SIGINT that interrupts it (the host then waited out its grace and SIGKILLed it). The launch
/// now opens the mask for the spawn only (`SpawnSignalMask.withEmptyMaskForSpawn`). These tests read
/// the mask the agent really has (`SigBlk` in `/proc/<pid>/status`) and signal it.
///
/// Every wait is bounded and every child is SIGKILLed on the way out.
@Suite("AgentProcessHost: the child's signal mask", .serialized)
struct AgentProcessHostSignalMaskTests {
    /// Signals 1 (HUP), 2 (INT) and 15 (TERM): bit n-1 of `SigBlk` is signal n.
    private static let stopSignalBits: UInt64 = (1 << 0) | (1 << 1) | (1 << 14)

    fileprivate enum Caller: String, CaseIterable, Sendable {
        case swiftTask
        case dispatchQueue
    }

    /// Launches from a Swift `Task` or from a dispatch queue thread (`AgentProcessHost` is an actor,
    /// so the spawn itself runs on its executor, a concurrency pool thread, either way: both carry
    /// the blocked mask).
    private static func launch(_ spec: ProcessSpec, from caller: Caller) async throws -> any ProcessHandle {
        switch caller {
        case .swiftTask:
            return try await Task { try await AgentProcessHost().launch(spec) }.value
        case .dispatchQueue:
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    Task {
                        do { continuation.resume(returning: try await AgentProcessHost().launch(spec)) }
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

    @Test("the agent's mask has HUP, INT and TERM clear and SIGTERM ends it", arguments: Caller.allCases)
    fileprivate func sigtermEndsTheAgent(caller: Caller) async throws {
        let handle = try await Self.launch(Self.spec(["-c", "exec sleep 60"]), from: caller)
        let exit = Self.watchExit(of: handle)
        defer { handle.sendSignal(SIGKILL) }
        let mask = try #require(Self.sigBlk(of: handle.processID), "no SigBlk for pid \(handle.processID)")
        #expect(
            mask & Self.stopSignalBits == 0,
            "SigBlk \(String(mask, radix: 16)) blocks HUP/INT/TERM (bits \(String(mask & Self.stopSignalBits, radix: 2)))")
        handle.sendSignal(SIGTERM)
        let status = await Self.waitFor(exit, seconds: 3)
        #expect(status == SIGTERM, "the agent was still running 3 s after SIGTERM (status \(String(describing: status)))")
    }

    @Test("SIGINT interrupts the agent's handler instead of waiting to be killed", arguments: Caller.allCases)
    fileprivate func sigintReachesTheHandler(caller: Caller) async throws {
        let ready = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-sigint-ready-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: ready) }
        let script = #"trap 'kill $p 2>/dev/null; exit 7' INT; sleep 60 & p=$!; : > "$1"; wait"#
        let handle = try await Self.launch(Self.spec(["-c", script, "sh", ready]), from: caller)
        let exit = Self.watchExit(of: handle)
        defer { handle.sendSignal(SIGKILL) }
        #expect(await Self.waitForFile(ready, seconds: 10), "the agent never installed its trap")
        handle.sendSignal(SIGINT)
        let status = await Self.waitFor(exit, seconds: 3)
        #expect(status == 7, "expected the SIGINT trap's exit 7 within 3 s, got \(String(describing: status))")
    }
}
#endif
