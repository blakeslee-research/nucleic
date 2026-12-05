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

    // MARK: Gate events carry the guest's declared coverage

    @Test("a leased guest's gate events carry the coverage its environment declared, not no facets")
    func gateEventsCarryDeclaredCoverage() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        tap.host(container: "lease-owner-box", as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: "/work/tree"))
        let declared = HydrangeaTraceCoverage([.processExec, .fileWrites, .network])
        tap.ingest(
            environment: HydrangeaTraceEnvironment(
                environment: HydrangeaTraceEnvironmentRef(.container, id: "x"), coverage: declared,
                gate: "gate: observe"),
            forContainer: "lease-owner-box")
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/ls")])
        try await waitFor { recorder.all.count == 2 }
        let events = recorder.all
        guard events.count == 2, case .processExec = events[1].body else {
            Issue.record("expected the environment and an exec: \(events.map(\.body))")
            return
        }
        #expect(events[1].attribution.coverage == declared)
        #expect(events[1].attribution.source == .known(.kernel))
    }

    @Test("gate events of a guest that has declared nothing keep the empty coverage")
    func gateEventsWithoutAnEnvironment() {
        let events = mapped([gate(.exec, "/bin/ls")])
        #expect(events.first?.attribution.coverage == HydrangeaTraceCoverage([]))
    }

    // MARK: Launcher-observed guests

    private func vm(_ cls: WorkspaceClass = .linuxVM, worktree: String? = "/work/tree")
        -> LeaseHostedWorkspace
    {
        LeaseHostedWorkspace(leaseID: leaseID, owner: owner, workspaceClass: cls, guestWorktree: worktree)
    }

    private func observe(_ observations: [LeaseGuestObservation], coverage: HydrangeaTraceCoverage = .shellOnly)
        -> [HydrangeaTraceEvent]
    {
        observations.compactMap {
            LeaseGuestTraceTap.traceEvent(
                $0, named: "vm-1", workspace: vm(), host: "grantor", fallbackMs: 5, coverage: coverage)
        }
    }

    @Test("an exec's exit is a shell command with its code and duration, its start maps to no event")
    func execObservations() {
        let events = observe([
            .execStarted(id: "e1", argv: ["make", "all"], cwd: "/work/tree", atMs: 100),
            .execExited(id: "e1", argv: ["make", "all"], cwd: "/work/tree", exitCode: 2, durationMs: 40, atMs: 140),
        ])
        #expect(events.count == 1)
        guard case .shellCommand(let command)? = events.first?.body else {
            Issue.record("expected a shell command: \(events.map(\.body))")
            return
        }
        #expect(command.argv == ["make", "all"] && command.cwd == "/work/tree")
        #expect(command.exitCode == 2 && command.durationMs == 40)
        #expect(events[0].atMs == 140)
        #expect(events[0].sessionID == owner)
        #expect(events[0].attribution.environment == HydrangeaTraceEnvironmentRef(.linuxVM, id: "vm-1"))
    }

    @Test("a write and a connect map through the gate's scope and address rules, from the shell, never the kernel")
    func writeAndConnectObservations() {
        let events = observe([
            .fileWrite(path: "/work/tree/out.o"), .fileWrite(path: "/tmp/scratch"),
            .connect(target: "tcp4 93.184.216.34:443", port: 443),
            .connect(target: "tcp4 127.0.0.1:8080"),
        ])
        #expect(events.count == 4)
        #expect(events.allSatisfy { $0.attribution.source == .known(.shell) })
        #expect(events.allSatisfy { $0.attribution.coverage == .shellOnly })
        #expect(events.allSatisfy { $0.atMs == 5 }, "an untimed observation takes the tap's clock")
        guard case .fileWrite(let inTree) = events[0].body, case .fileWrite(let local) = events[1].body,
            case .networkConnect(let remote) = events[2].body, case .networkConnect(let loopback) = events[3].body
        else {
            Issue.record("unexpected bodies: \(events.map(\.body))")
            return
        }
        #expect(inTree.scope == .known(.worktree) && inTree.op == .known(.redirect))
        #expect(local.scope == .known(.containerLocal))
        #expect(remote.address == "93.184.216.34" && remote.port == 443)
        #expect(remote.scope == .known(.unknown), "an address the launcher cannot place stays unknown")
        #expect(loopback.scope == .known(.loopback))
    }

    @Test("a VM guest is declared shell-only when hosted; a container waits for its gate")
    func hostGuestDeclaresLauncherEnvironment() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        tap.host(guest: "box", as: LeaseHostedWorkspace(
            leaseID: UUID(), owner: owner, workspaceClass: .scratchContainer))
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.all.isEmpty, "no environment is invented for a container")

        tap.host(guest: "vm-1", as: vm(.macOSVM))
        try await waitFor { recorder.all.count == 1 }
        guard case .environment(let environment)? = recorder.all.first?.body else {
            Issue.record("expected the launcher environment: \(recorder.all.map(\.body))")
            return
        }
        #expect(environment.coverage == .shellOnly && environment.coverage.level == .shellOnly)
        #expect(environment.environment == HydrangeaTraceEnvironmentRef(.macVM, id: "vm-1"))
        #expect(environment.roots == [.init(path: "/work/tree", scope: .known(.worktree))])
        #expect(!tap.isHosting(container: "nobody"))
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

    @Test("a guest-agent environment replaces the launcher's, and its coverage rides the events after it")
    func declaredEnvironmentWins() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        tap.host(guest: "vm-1", as: vm())
        let declared = HydrangeaTraceCoverage([.shellCommands, .processExec, .fileWrites])
        let agent = HydrangeaTraceEnvironment(
            environment: vm().environment(named: "vm-1"), coverage: declared, gate: "agent: active")
        #expect(tap.ingest(observations: [.environment(agent), .fileWrite(path: "/work/tree/a", atMs: 1)],
                           forGuest: "vm-1"))
        try await waitFor { recorder.all.contains { if case .fileWrite = $0.body { return true }; return false } }
        let write = recorder.all.last
        #expect(write?.attribution.coverage == declared)
        #expect(write?.attribution.source == .known(.shell))
    }

    private func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: An environment that changes while the feed is taking the previous one

    /// Runs its action on the first call only. The sink of the race tests calls it from inside its
    /// own first delivery, so the change lands exactly while the sink call is in flight.
    private final class FirstCall: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var action: (@Sendable () -> Void)?
        func set(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
        func run() {
            let first: (@Sendable () -> Void)? = lock.withLock {
                defer { done = true }
                return done ? nil : action
            }
            first?()
        }
    }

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

    @Test("an environment that replaces the one being delivered goes out in a later delivery, once")
    func environmentChangedWhileDelivering() async throws {
        let recorder = Recorder()
        let hook = FirstCall()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in
            let accepted = recorder.record(id, events)
            hook.run()
            return accepted
        })
        tap.host(container: "lease-owner-box", as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: "/work/tree"))
        let newer = declared("gate: second")
        // Inside the first delivery, after it has read "gate: first" and before the feed accepts it.
        hook.set { [unowned tap] in
            #expect(tap.ingest(environment: newer, forContainer: "lease-owner-box"))
        }
        #expect(tap.ingest(environment: declared("gate: first"), forContainer: "lease-owner-box"))
        try await waitFor { recorder.count >= 2 }
        #expect(words(recorder.all) == ["environment:gate: first", "environment:gate: second"],
                "the newer environment must not be taken for announced: \(words(recorder.all))")

        // Nothing is repeated afterwards: the follow-up batch carries only its own event, and its
        // arrival (the tap delivers in order) shows the earlier reports have all been dealt with.
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/ls")])
        try await waitFor { recorder.count >= 3 }
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/true", seq: 2)])
        try await waitFor { recorder.count >= 4 }
        #expect(words(recorder.all) == [
            "environment:gate: first", "environment:gate: second", "processExec", "processExec",
        ], "each environment goes out once: \(words(recorder.all))")
        #expect(recorder.count == 4)
    }

    @Test("with nothing changing during the delivery, the environment is announced once and not re-sent")
    func environmentAnnouncedOnce() async throws {
        let recorder = Recorder()
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in recorder.record(id, events) })
        tap.host(container: "lease-owner-box", as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .scratchContainer, guestWorktree: "/work/tree"))
        #expect(tap.ingest(environment: declared("gate: only"), forContainer: "lease-owner-box"))
        try await waitFor { recorder.count >= 1 }
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/ls")])
        try await waitFor { recorder.count >= 2 }
        _ = tap.ingest(gateEvents: [gate(.exec, "/bin/true", seq: 2)])
        try await waitFor { recorder.count >= 3 }
        #expect(words(recorder.all) == ["environment:gate: only", "processExec", "processExec"],
                "the accepted environment is announced once: \(words(recorder.all))")
        #expect(recorder.count == 3)
    }
}
