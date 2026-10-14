import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// A minimal local leasing implementation: a ref-count per logical workspace, which is what the
/// portable managers (W5, D4) make of today's busy marks.
private actor CountingLeasing: WorkspaceLeasing {
    private(set) var holds: [String: Int] = [:]
    private var generation: UInt64 = 1

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        let name = spec.logicalName ?? "host"
        holds[name, default: 0] += 1
        let workspaceClass: WorkspaceClass
        switch spec {
        case .host: workspaceClass = .host
        case .container: workspaceClass = .sessionContainer
        case .vm(let vm): workspaceClass = vm.workspaceClass
        }
        return WorkspaceLease(
            workspace: WorkspaceID(name: name, workspaceClass: workspaceClass), physicalName: name,
            generation: generation, owner: owner, ownerGeneration: ownerGeneration, kind: kind,
            acquiredAt: Date(timeIntervalSince1970: 0))
    }

    func release(_ lease: WorkspaceLease) async {
        guard let count = holds[lease.workspace.name] else { return }
        holds[lease.workspace.name] = count > 1 ? count - 1 : nil
    }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        lease.isCurrent(atGeneration: generation) ? WorkspaceRunAttachment(id: lease.id.uuidString) : nil
    }

    func restart() { generation += 1 }
}

@Suite("Workspace leases and exec attribution")
struct WorkspaceLeaseTests {
    private let session = SessionID(rawValue: "11111111-2222-3333-4444-555555555555")

    @Test("a lease round-trips through Codable, so C5 can carry it")
    func leaseCodable() throws {
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: "c", workspaceClass: .controlContainer),
            physicalName: "c-wombat", generation: 7, owner: session, ownerGeneration: 3, kind: .pin,
            acquiredAt: Date(timeIntervalSince1970: 1_700_000_000))
        let decoded = try JSONDecoder().decode(WorkspaceLease.self, from: JSONEncoder().encode(lease))
        #expect(decoded == lease)
    }

    @Test("a newer fence generation for the same owner fences an older lease")
    func fencing() {
        func lease(_ owner: SessionID, _ generation: UInt64?) -> WorkspaceLease {
            WorkspaceLease(
                workspace: WorkspaceID(name: "c", workspaceClass: .sessionContainer), physicalName: "c",
                generation: 1, owner: owner, ownerGeneration: generation, acquiredAt: Date())
        }
        let other = SessionID(rawValue: "other")
        #expect(lease(session, 1).isFenced(by: lease(session, 2)))
        #expect(!lease(session, 2).isFenced(by: lease(session, 1)))
        #expect(!lease(session, 2).isFenced(by: lease(session, 2)))
        #expect(!lease(session, 1).isFenced(by: lease(other, 9)))
        #expect(!lease(session, nil).isFenced(by: lease(session, 9)))
    }

    @Test("run and pin leases count alike; a restart invalidates attachment")
    func leasingRefCount() async throws {
        let leasing = CountingLeasing()
        let vm = VMSpec(name: "v", guestOS: .linux, cpus: 1, memoryGiB: 1, idleTimeout: 1, guestUser: "a")
        let run = try await leasing.acquire(.vm(vm), for: session, ownerGeneration: nil)
        let pin = try await leasing.acquire(.vm(vm), for: session, ownerGeneration: nil, kind: .pin)
        #expect(run.kind == .run && pin.kind == .pin)
        #expect(run.workspace.workspaceClass == .linuxVM)
        #expect(await leasing.holds["v"] == 2)
        #expect(await leasing.attach(run) {} != nil)
        await leasing.release(run)
        #expect(await leasing.holds["v"] == 1)
        await leasing.restart()
        #expect(await leasing.attach(pin) {} == nil)
        await leasing.release(pin)
        #expect(await leasing.holds["v"] == nil)
    }

    @Test("maintenance execs carry no attribution; agent execs do")
    func execAttribution() throws {
        let maintenance = WorkspaceExec.maintenance(argv: ["true"])
        #expect(!maintenance.isAttributed)
        #expect(maintenance.stdin == .closed)
        #expect(maintenance.workdir == "/")

        let attribution = WorkspaceExecAttribution(sessionID: session, spawnAttemptID: "spawn-1")
        let agent = WorkspaceExec(argv: ["claude"], workdir: "/w", attribution: attribution)
        #expect(agent.isAttributed)
        #expect(agent.attribution?.sessionID == session)
        #expect(agent.stdin == .pipe)
        let decoded = try JSONDecoder().decode(
            WorkspaceExecAttribution.self, from: JSONEncoder().encode(attribution))
        #expect(decoded == attribution)
    }

    @Test("the exec reports its phases through the callback")
    func execPhases() {
        let seen = PhaseLog()
        let exec = WorkspaceExec(argv: ["x"], workdir: "/") { seen.append($0) }
        exec.onPhase?(.reserving)
        exec.onPhase?(.dialing)
        exec.onPhase?(.started)
        #expect(seen.phases == [.reserving, .dialing, .started])
    }
}

private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [WorkspaceExecPhase] = []
    func append(_ phase: WorkspaceExecPhase) { lock.withLock { storage.append(phase) } }
    var phases: [WorkspaceExecPhase] { lock.withLock { storage } }
}
