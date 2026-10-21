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

    private func mapped(_ events: [HydrangeaGateEvent], worktree: String? = "/work/tree")
        -> [HydrangeaTraceEvent]
    {
        LeaseGuestTraceTap.traceEvents(
            events, named: "lease-owner-box",
            workspace: LeaseHostedWorkspace(
                leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: worktree),
            host: "grantor", fallbackMs: 5)
    }

    @Test("a write is the worktree's under the checkout, the guest's own disk elsewhere, unknown if relative")
    func fileScopes() {
        let rows: [(String, String?, HydrangeaTraceFileWrite.Scope)] = [
            ("/work/tree/a.txt", "/work/tree", .worktree),
            ("/work/tree", "/work/tree", .worktree),
            ("/work/tree-other/a.txt", "/work/tree", .containerLocal),
            ("/work/treeish", "/work/tree", .containerLocal),
            ("/tmp/x", "/work/tree", .containerLocal),
            ("/tmp/x", nil, .containerLocal),
            ("relative/path", "/work/tree", .unknown),
        ]
        for (path, worktree, expected) in rows {
            #expect(LeaseGuestTraceTap.fileScope(path: path, worktree: worktree) == expected, "\(path)")
        }
    }

    @Test("the events keep the gate's order, the guest's name and kind, the owner and the grantor as observer")
    func shape() {
        let events = mapped([
            gate(.exec, "/bin/ls", seq: 1), gate(.mount, "/work", seq: 2),
            gate(.unknown, "?", seq: 3), gate(.credentialRead, "/root/.netrc", seq: 4),
        ])
        #expect(events.count == 2, "a mount and an unknown kind are left out")
        for event in events {
            #expect(event.sessionID == owner)
            #expect(event.attribution.host == "grantor")
            #expect(event.attribution.environment == HydrangeaTraceEnvironmentRef(.container, id: "lease-owner-box"))
            #expect(event.attribution.turn == nil, "the owner places it by its time")
            #expect(event.atMs == 1_800_000_000_000)
        }
        #expect(events.map { $0.attribution.sourceSeq } == [1, 4])

        let vm = LeaseHostedWorkspace(leaseID: leaseID, owner: owner, workspaceClass: .macOSVM)
        #expect(vm.environment(named: "vm") == HydrangeaTraceEnvironmentRef(.macVM, id: "vm"))
        #expect(LeaseHostedWorkspace(leaseID: leaseID, owner: owner, workspaceClass: .linuxVM)
            .environment(named: "vm") == HydrangeaTraceEnvironmentRef(.linuxVM, id: "vm"))
    }

    @Test("a connect names its address and port, and loopback and unix are decided while the rest stays unknown")
    func connects() {
        let rows: [(String, UInt32?, HydrangeaTraceNetworkConnect.Family, String?, Int?, HydrangeaTraceNetworkConnect.Scope)] = [
            ("tcp4 93.184.216.34:443", 443, .tcp4, "93.184.216.34", 443, .unknown),
            ("tcp4 127.0.0.1:8080", nil, .tcp4, "127.0.0.1", 8080, .loopback),
            ("tcp6 [::1]:3000", 3000, .tcp6, "::1", 3000, .loopback),
            ("tcp6 [2001:db8::1]:443", 443, .tcp6, "2001:db8::1", 443, .unknown),
            ("unix /var/run/x.sock", nil, .unix, "/var/run/x.sock", nil, .unix),
            ("af=40", nil, .other, "af=40", nil, .unknown),
        ]
        for (target, port, family, address, parsedPort, scope) in rows {
            let events = mapped([gate(.connect, target, port: port)])
            guard case .networkConnect(let connect)? = events.first?.body else {
                Issue.record("\(target) did not map to a connect")
                continue
            }
            #expect(connect.family == .known(family), "\(target)")
            #expect(connect.address == address && connect.port == parsedPort, "\(target)")
            #expect(connect.scope == .known(scope), "\(target)")
        }
    }

    @Test("events of an unhosted container come back, and a hosted lease's are not returned")
    func routing() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        let own = gate(.exec, "/bin/ls")
        #expect(tap.ingest(gateEvents: [own]) == [own])
        tap.host(container: "lease-owner-box", as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: "/work/tree"))
        #expect(tap.ingest(gateEvents: [own, gate(.exec, "/bin/ls", seq: 2)]).isEmpty,
                "the hosted container's events leave the host's trace")
        try await waitFor { recorder.all.count == 2 }
        #expect(recorder.all.count == 2)
    }

    @Test("an environment the sink refused (no live lease yet) is sent ahead of the next events; one accepted is not repeated")
    func environmentRetry() async throws {
        let recorder = Recorder()
        recorder.accept(false)
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        tap.host(container: "lease-owner-box", as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: "/work/tree"))
        let environment = HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.container, id: "x"),
            coverage: HydrangeaTraceCoverage([.processExec, .fileWrites]), gate: "gate: observe")
        #expect(tap.ingest(environment: environment, forContainer: "lease-owner-box"))
        try await waitFor { recorder.count == 1 }
        recorder.accept(true)
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/ls")])
        try await waitFor { recorder.count == 2 }
        let second = recorder.all.suffix(2)
        guard case .environment = second.first?.body, case .processExec = second.last?.body else {
            Issue.record("the refused environment must lead the next batch: \(second.map(\.body))")
            return
        }
        let before = recorder.count
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/true", seq: 2)])
        try await waitFor { recorder.count == before + 1 }
        guard case .processExec? = recorder.all.last?.body, recorder.all.count == 4 else {
            Issue.record("an accepted environment is not sent again: \(recorder.all.map(\.body))")
            return
        }
    }

    private func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
