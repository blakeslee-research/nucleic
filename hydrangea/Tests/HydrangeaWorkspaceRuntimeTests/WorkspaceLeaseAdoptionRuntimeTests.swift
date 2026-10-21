import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

// C5 P9: the grantor's `WorkspaceLeaseServer` accepts `adopting` for a fenced lease (the P2 state
// machine's `adopt`): the new owner's lease takes the warm guest the fenced lease held.

private let session = SessionID(rawValue: "c5-adopt")
private let vm = VMSpec(name: "warm", guestOS: .linux, cpus: 2, memoryGiB: 2,
                        workdir: "/owner/work", idleTimeout: 60, guestUser: "agent")

/// A provider whose guests are shared by name, as a real engine's are: acquiring a name that is
/// already running hands back another hold on the same guest (same physical name and generation).
private actor SharedGuestProvider: WorkspaceExecProvider {
    var holds: [UUID: WorkspaceLease] = [:]
    var released: [UUID] = []
    var acquisitions: [WorkspaceSpec] = []
    var execLeases: [UUID] = []

    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
                 kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
        acquisitions.append(spec)
        let hold = WorkspaceLease(
            workspace: .init(name: "warm", workspaceClass: spec.workspaceClass),
            physicalName: "guest-1", generation: 7, owner: owner,
            ownerGeneration: ownerGeneration, acquiredAt: Date())
        holds[hold.id] = hold
        return hold
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        execLeases.append(lease.id)
        return FakeProcessHandle()
    }
    func release(_ lease: WorkspaceLease) async {
        released.append(lease.id)
        holds[lease.id] = nil
    }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment? { .init(id: "test", leaseID: lease.id) }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}

private struct Resolver: WorkspaceLeaseSpecResolver {
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution { .init(spec: .vm(vm), architecture: "arm64") }
}

/// A borrower client whose first grantors cannot be reached (the channel will not open, or the
/// peer predates the lease namespace) and whose last one grants.
private actor FlakyClient: WorkspaceLeaseClient {
    struct Unreachable: Error {}
    nonisolated let stream: AsyncStream<WorkspaceLeaseClientEvent>
    private let continuation: AsyncStream<WorkspaceLeaseClientEvent>.Continuation
    var asked: [String] = []
    init() { (stream, continuation) = AsyncStream.makeStream() }
    func offer(_ offer: WorkspaceLeaseOffer, to grantorDeviceID: String) async throws -> MeshWorkspaceLease {
        asked.append(grantorDeviceID)
        if grantorDeviceID == "unreachable" { throw Unreachable() }
        if grantorDeviceID == "full" { throw WorkspaceLeaseRefusalError(.capacity) }
        return .init(local: .init(id: offer.leaseID,
            workspace: .init(name: "leased", workspaceClass: .linuxVM), physicalName: "remote",
            generation: 1, owner: offer.sessionID, ownerGeneration: offer.ownerGeneration,
            acquiredAt: Date()), grantorDeviceID: grantorDeviceID, borrowerDeviceID: "owner",
            grantorEpoch: "boot", architecture: "arm64", grantedAt: Date())
    }
    func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle { FakeProcessHandle() }
    func release(_ leaseID: UUID) async {}
    nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { stream }
}

@Suite struct WorkspaceLeaseCandidateFallthroughTests {
    private func provider(_ candidates: [String], client: FlakyClient) -> MeshWorkspaceExecProvider {
        MeshWorkspaceExecProvider(client: client, offer: { _, owner, generation in
            .init(leaseID: UUID(), sessionID: owner, ownerGeneration: generation,
                  spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased"))
        }, candidates: { _ in candidates }, laneCursor: { _ in nil })
    }

    @Test func anUnreachableGrantorIsAskedPastNotFailedOn() async throws {
        let client = FlakyClient()
        let remote = provider(["unreachable", "full", "grantor"], client: client)
        let lease = try await remote.acquire(.vm(vm), for: session, ownerGeneration: 4, kind: .run)
        #expect(lease.physicalName == "remote")
        #expect(await client.asked == ["unreachable", "full", "grantor"])
    }

    @Test func whenEveryCandidateSaysNoTheLastAnswerIsWhatTheToolReports() async throws {
        let client = FlakyClient()
        let remote = provider(["full", "unreachable"], client: client)
        do {
            _ = try await remote.acquire(.vm(vm), for: session, ownerGeneration: 4, kind: .run)
            Issue.record("expected a refusal")
        } catch let refusal as WorkspaceLeaseRefusalError {
            #expect(refusal.reason == .workspaceFailed)
            #expect(refusal.detail?.contains("Unreachable") == true)
        }
        // With no candidates at all it is a capacity refusal, as before.
        let none = provider([], client: client)
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await none.acquire(.vm(vm), for: session, ownerGeneration: 4, kind: .run)
        }
    }
}

@Suite struct WorkspaceLeaseAdoptionRuntimeTests {
    private func offer(
        name: String = "warm", generation: UInt64 = 4, session: SessionID = session
    ) -> WorkspaceLeaseOffer {
        .init(leaseID: UUID(), sessionID: session, ownerGeneration: generation,
              spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: name,
                          worktree: .init(sessionID: session, projectUUID: UUID(), guestPath: "/owner/work")))
    }

    private func server(_ provider: SharedGuestProvider, tree: URL?) -> WorkspaceLeaseServer {
        WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in tree })
    }

    private func checkout() throws -> URL {
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        return tree
    }

    @Test func theNewOwnersLeaseTakesTheWarmGuestAndTheFencedHoldIsRetired() async throws {
        let provider = SharedGuestProvider()
        let tree = try checkout()
        defer { try? FileManager.default.removeItem(at: tree) }
        let server = server(provider, tree: tree)
        let (first, _) = try await server.acquire(offer(), adopting: nil)

        // The owner moved (generation 5): its offer adopts the fenced lease's hold.
        let (second, resolution) = try await server.acquire(offer(generation: 5), adopting: first)
        #expect(second.id != first.id, "a new hold on the same guest")
        #expect(second.physicalName == first.physicalName)
        #expect(second.generation == first.generation)
        #expect(second.ownerGeneration == 5)
        #expect(resolution.guestWorktreePath == "/owner/work")

        // The same checkout is mounted at the same guest path: the guest's mount stays valid.
        let specs = await provider.acquisitions
        #expect(specs.count == 2)
        for spec in specs {
            guard case .vm(let guest) = spec else { Issue.record("expected VM"); return }
            #expect(guest.mounts == [.init(host: tree.path, name: "lease-checkout", readOnly: false,
                                         recreateHostPath: false, guestPath: "/owner/work")])
        }

        // The grantor retires the fenced hold after the adopting lease holds: the guest stays up
        // on the new hold, which execs and releases on its own.
        await server.release(first)
        #expect(await provider.released == [first.id])
        _ = try await server.exec(.init(argv: ["make"], workdir: "/owner/work"), in: second)
        #expect(await provider.execLeases == [second.id])
        await server.release(second)
        #expect(await provider.released == [first.id, second.id])
    }

    @Test func aDeferredFencedLeaseCanBeAdoptedToo() async throws {
        let provider = SharedGuestProvider()
        // The first lease was granted before its lane checkout existed (a logical hold).
        let server = server(provider, tree: nil)
        let (first, _) = try await server.acquire(offer(), adopting: nil)
        #expect(first.generation == 0)
        let (second, _) = try await server.acquire(offer(generation: 5), adopting: first)
        #expect(second.generation == 0, "still logical: the checkout is not there yet")
        #expect(second.id != first.id)
        await server.release(first)
        await server.release(second)
        #expect(await provider.acquisitions.isEmpty, "nothing was ever acquired")
    }

    @Test func anAdoptionOfALeaseThisServerDoesNotHoldIsExpired() async throws {
        let provider = SharedGuestProvider()
        let tree = try checkout()
        defer { try? FileManager.default.removeItem(at: tree) }
        let server = server(provider, tree: tree)
        let stranger = WorkspaceLease(
            workspace: .init(name: "warm", workspaceClass: .linuxVM), physicalName: "elsewhere",
            generation: 1, owner: session, ownerGeneration: 3, acquiredAt: Date())
        await #expect(throws: WorkspaceLeaseRefusalError(.adoptionExpired)) {
            _ = try await server.acquire(offer(generation: 5), adopting: stranger)
        }
        #expect(await provider.acquisitions.isEmpty)
    }

    @Test func anAdoptionOfAnotherWorkspaceOrSessionIsExpired() async throws {
        let provider = SharedGuestProvider()
        let tree = try checkout()
        defer { try? FileManager.default.removeItem(at: tree) }
        let server = server(provider, tree: tree)
        let (first, _) = try await server.acquire(offer(name: "warm"), adopting: nil)
        await #expect(throws: WorkspaceLeaseRefusalError(.adoptionExpired)) {
            _ = try await server.acquire(offer(name: "other", generation: 5), adopting: first)
        }
        await #expect(throws: WorkspaceLeaseRefusalError(.adoptionExpired)) {
            _ = try await server.acquire(
                offer(generation: 5, session: SessionID(rawValue: "someone-else")), adopting: first)
        }
        #expect(await provider.acquisitions.count == 1, "the refused adoptions acquired nothing")
        await server.release(first)
    }
}
