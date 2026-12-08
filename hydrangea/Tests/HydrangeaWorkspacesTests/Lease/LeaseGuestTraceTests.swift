import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// C5 §8.20: how the grantor's tap words a leased guest's gate events for the lease's owner.
@Suite("C5 lease guest trace tap: mapping", .serialized)
struct LeaseGuestTraceTests {
    private let owner = SessionID(rawValue: "owner-chat")
    private let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [(UUID, [HydrangeaTraceEvent])] = []
        private var accepting = true
        func accept(_ value: Bool) { lock.withLock { accepting = value } }
        var all: [HydrangeaTraceEvent] { lock.withLock { batches.flatMap(\.1) } }
        var count: Int { lock.withLock { batches.count } }
        func record(_ id: UUID, _ events: [HydrangeaTraceEvent]) -> Bool {
            lock.withLock {
                batches.append((id, events))
                return accepting
            }
        }
    }

    private func gate(
        _ kind: HydrangeaGateEvent.Kind, _ target: String, seq: UInt64 = 1, port: UInt32? = nil
    ) -> HydrangeaGateEvent {
        HydrangeaGateEvent(
            containerID: "lease-owner-box", sessionID: owner, kind: kind, target: target,
            verdict: .observed, timestamp: Date(timeIntervalSince1970: 1_800_000_000), seq: seq,
            pid: 7, command: "sh", port: port)
    }

    // MARK: Gate events carry the guest's declared coverage

    // MARK: Launcher-observed guests

    private func vm(_ cls: WorkspaceClass = .linuxVM, worktree: String? = "/work/tree")
        -> LeaseHostedWorkspace
    {
        LeaseHostedWorkspace(leaseID: leaseID, owner: owner, workspaceClass: cls, guestWorktree: worktree)
    }

    @Test("observations: the environment leads, the events follow in order, an unhosted guest contributes nothing")
    func ingestObservations() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        #expect(!tap.ingest(observations: [.fileWrite(path: "/x")], forGuest: "vm-1"), "not hosted")
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.count == 0)

        tap.host(guest: "vm-1", as: vm())
        #expect(tap.ingest(observations: [
            .execExited(id: "e", argv: ["ls"], cwd: "/work/tree", exitCode: 0, atMs: 10),
            .fileWrite(path: "/work/tree/a", atMs: 11),
            .connect(target: "tcp4 1.2.3.4:443", atMs: 12),
        ], forGuest: "vm-1"))
        try await waitFor { recorder.all.count == 4 }
        let kinds = recorder.all.map { event -> String in
            switch event.body {
            case .environment: return "environment"
            case .shellCommand: return "shellCommand"
            case .fileWrite: return "fileWrite"
            case .networkConnect: return "connect"
            default: return "other"
            }
        }
        #expect(kinds == ["environment", "shellCommand", "fileWrite", "connect"])
        #expect(recorder.all.dropFirst().allSatisfy { $0.attribution.coverage == .shellOnly })
    }

    private func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: An environment that changes while the feed is taking the previous one

    private func declared(_ gate: String) -> HydrangeaTraceEnvironment {
        HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.container, id: "x"),
            coverage: HydrangeaTraceCoverage([.processExec, .fileWrites]), gate: gate)
    }

    /// Each event as one word: `environment:<gate text>` or its body's case name.
    private func words(_ events: [HydrangeaTraceEvent]) -> [String] {
        events.map { event in
            switch event.body {
            case .environment(let environment): return "environment:\(environment.gate)"
            case .processExec: return "processExec"
            default: return "other"
            }
        }
    }

}
