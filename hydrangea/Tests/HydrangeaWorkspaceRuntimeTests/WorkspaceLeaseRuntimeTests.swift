import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

private let session = SessionID(rawValue: "c5-runtime")
private let vm = VMSpec(name: "leased", guestOS: .linux, cpus: 2, memoryGiB: 2,
                        workdir: "/owner/work", idleTimeout: 60, guestUser: "agent")

private actor Provider: WorkspaceExecProvider {
    let refuse: Bool
    init(refuse: Bool = false) { self.refuse = refuse }
    var specs: [WorkspaceSpec] = []
    var released: [UUID] = []
    var execLeases: [UUID] = []
    var observedFile: String?
    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
                 kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
        if refuse { throw WorkspaceLeaseRefusalError(.capacity) }
        specs.append(spec)
        return .init(workspace: .init(name: "guest", workspaceClass: spec.workspaceClass),
                     physicalName: "physical", generation: 9, owner: owner,
                     ownerGeneration: ownerGeneration, acquiredAt: Date())
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        execLeases.append(lease.id)
        if case .vm(let guest) = specs.last,
            let mount = guest.mounts.first(where: { $0.guestPath == exec.workdir }) {
            observedFile = try String(contentsOfFile: mount.host + "/visible.txt", encoding: .utf8)
        }
        return FakeProcessHandle()
    }
    func release(_ lease: WorkspaceLease) async { released.append(lease.id) }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment? { .init(id: "test", leaseID: lease.id) }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}
private struct Resolver: WorkspaceLeaseSpecResolver {
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution { .init(spec: .vm(vm), architecture: "arm64") }
}
private actor Client: WorkspaceLeaseClient {
    nonisolated let stream: AsyncStream<WorkspaceLeaseClientEvent>
    nonisolated let continuation: AsyncStream<WorkspaceLeaseClientEvent>.Continuation
    var offers: [String] = []
    var commands: [LeaseExecRequest] = []
    var released: [UUID] = []
    init() { (stream, continuation) = AsyncStream.makeStream() }
    func offer(_ offer: WorkspaceLeaseOffer, to grantorDeviceID: String) async throws -> MeshWorkspaceLease {
        offers.append(grantorDeviceID)
        if grantorDeviceID == "full" { throw WorkspaceLeaseRefusalError(.capacity) }
        return .init(local: .init(id: offer.leaseID,
            workspace: .init(name: "leased", workspaceClass: .linuxVM), physicalName: "remote",
            generation: 1, owner: offer.sessionID, ownerGeneration: offer.ownerGeneration,
            acquiredAt: Date()), grantorDeviceID: grantorDeviceID, borrowerDeviceID: "owner",
            grantorEpoch: "boot", architecture: "arm64", grantedAt: Date())
    }
    func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle {
        commands.append(request)
        return FakeProcessHandle()
    }
    func release(_ leaseID: UUID) async { released.append(leaseID) }
    nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { stream }
}
private struct Launcher: WorkspaceProcessLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { FakeProcessHandle() }
}
private actor Losses {
    var attachments: [WorkspaceRunAttachment] = []
    func append(_ loss: WorkspaceRunLoss) { attachments.append(loss.attachment) }
}
@Suite struct WorkspaceLeaseRuntimeTests {
    @Test func localCompletionHasNoNote() async {
        #expect(await WorkspaceCommandCompletion.wait(for: FakeProcessHandle()) ==
            WorkspaceCommandCompletion(exitCode: 0))
    }
    private func offer() -> WorkspaceLeaseOffer {
        .init(leaseID: UUID(), sessionID: session, ownerGeneration: 4,
              spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased",
                          worktree: .init(sessionID: session, projectUUID: UUID(), guestPath: "/owner/work")))
    }
    @Test func guestMountAndProviderHold() async throws {
        let provider = Provider()
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        try "grantor checkout".write(to: tree.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        let server = WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { [calls = CheckoutCalls(tree)] _ in await calls.next() })
        let (lease, resolution) = try await server.acquire(offer(), adopting: nil)
        #expect(await provider.specs.isEmpty)
        #expect(resolution.guestWorktreePath == "/owner/work")
        _ = try await server.exec(.init(argv: ["pwd"], workdir: "/owner/work"), in: lease)
        let specs = await provider.specs
        guard case .vm(let guest) = try #require(specs.first) else { Issue.record("expected VM"); return }
        #expect(guest.mounts == [.init(host: tree.path, name: "lease-checkout", readOnly: false,
                                     recreateHostPath: false, guestPath: "/owner/work")])
        #expect(await provider.observedFile == "grantor checkout")
        #expect(await provider.execLeases.first != lease.id)
        await server.release(lease)
        await server.release(lease)
        #expect(await provider.released.count == 1)
    }
    @Test func missingCheckoutRefusesExec() async throws {
        let provider = Provider()
        let server = WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in nil })
        let (lease, _) = try await server.acquire(offer(), adopting: nil)
        await #expect(throws: WorkspaceLeaseRuntimeError.checkoutUnavailable(session)) {
            _ = try await server.exec(.init(argv: ["pwd"], workdir: "/owner/work"), in: lease)
        }
        #expect(await provider.specs.isEmpty)
        #expect(await provider.execLeases.isEmpty)
        await server.release(lease)
    }
    @Test(arguments: [false, true]) func adapterFallbackAndExactCursor(fullLocal: Bool) async throws {
        let client = Client()
        let remote = MeshWorkspaceExecProvider(client: client, offer: { _, owner, generation in
            .init(leaseID: UUID(), sessionID: owner, ownerGeneration: generation,
                  spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased"))
        }, candidates: { _ in ["full", "grantor"] }, laneCursor: { _ in 73 })
        let adapter = WorkspaceExecAdapter(launcher: Launcher(), providers: .init(
            vms: fullLocal ? Provider(refuse: true) : nil, remote: remote),
                                           ownerGeneration: { _ in 12 })
        let prepared = try await adapter.prepare(.vm(vm), session: session, endpoint: nil)
        let lease = try #require(adapter.lease(for: prepared))
        #expect(lease.id == prepared.leaseID)
        #expect(lease.ownerGeneration == 12)
        _ = try await adapter.launch(.init(executable: "make", args: [], cwd: "/owner/work"), in: prepared, as: nil)
        #expect(await client.offers == ["full", "grantor"])
        #expect(await client.commands.map(\.laneOpSeq) == [73])
        await adapter.release(prepared, attachment: nil)
        await adapter.release(prepared, attachment: nil)
        #expect(await client.released == [lease.id])
    }

    @Test func revokeDeliversOneAttachmentLoss() async throws {
        let client = Client()
        let remote = MeshWorkspaceExecProvider(client: client, offer: { _, owner, generation in
            .init(leaseID: UUID(), sessionID: owner, ownerGeneration: generation,
                  spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased"))
        }, candidates: { _ in ["grantor"] }, laneCursor: { _ in 3 })
        let lease = try await remote.acquire(.vm(vm), for: session, ownerGeneration: 4, kind: .run)
        let losses = Losses()
        let attached = try #require(await remote.attach(lease) { await losses.append($0) })
        let mesh = MeshWorkspaceLease(local: lease, grantorDeviceID: "grantor", borrowerDeviceID: "owner",
                                     grantorEpoch: "boot", architecture: "arm64", grantedAt: Date())
        client.continuation.yield(.lost(mesh, .revoked(.fenced)))
        client.continuation.yield(.lost(mesh, .revoked(.fenced)))
        for _ in 0..<100 {
            if await losses.attachments.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await losses.attachments == [attached])
        #expect(await remote.attach(lease, onLost: {}) == nil)
        await remote.release(lease)
        #expect(await client.released.isEmpty)
    }

    // MARK: - C5 P8: the prepared checkout

    @Test func stagedCheckoutIsAcquiredAtTheGrant() async throws {
        let provider = Provider()
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        try "staged".write(to: tree.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        let server = WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in tree })
        let (lease, resolution) = try await server.acquire(offer(), adopting: nil)
        // No deferral and no logical hold: the grant carries the provider's own.
        #expect(lease.physicalName == "physical")
        #expect(lease.generation == 9)
        #expect(resolution.guestWorktreePath == "/owner/work")
        let specs = await provider.specs
        guard case .vm(let guest) = try #require(specs.first) else { Issue.record("expected VM"); return }
        #expect(guest.mounts == [.init(host: tree.path, name: "lease-checkout", readOnly: false,
                                     recreateHostPath: false, guestPath: "/owner/work")])
        await server.prepare(lease)
        _ = try await server.exec(.init(argv: ["pwd"], workdir: "/owner/work"), in: lease)
        #expect(await provider.specs.count == 1, "acquired once")
        #expect(await provider.execLeases == [lease.id])
        #expect(await provider.observedFile == "staged")
        await server.release(lease)
        #expect(await provider.released == [lease.id])
    }

    @Test func prepareAcquiresADeferredLeaseBeforeTheFirstCommand() async throws {
        let provider = Provider()
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        try "after reset".write(to: tree.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        let calls = CheckoutCalls(tree)
        let server = WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in await calls.next() })
        let (lease, _) = try await server.acquire(offer(), adopting: nil)
        #expect(await provider.specs.isEmpty, "deferred: the checkout was not there yet")
        #expect(lease.generation == 0)
        // The lane reports the checkout: the guest is acquired now, not at the first command.
        await server.prepare(lease)
        #expect(await provider.specs.count == 1)
        await server.prepare(lease)
        _ = try await server.exec(.init(argv: ["pwd"], workdir: "/owner/work"), in: lease)
        #expect(await provider.specs.count == 1, "the command found it held")
        #expect(await provider.observedFile == "after reset")
        #expect(await provider.execLeases.first != lease.id, "the provider's hold, not the logical one")
        await server.release(lease)
        await server.release(lease)
        #expect(await provider.released.count == 1)
    }

    @Test func aFailedPrepareLeavesTheFirstCommandToReport() async throws {
        let provider = Provider()
        let server = WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in nil })
        let (lease, _) = try await server.acquire(offer(), adopting: nil)
        await server.prepare(lease)
        #expect(await provider.specs.isEmpty)
        await #expect(throws: WorkspaceLeaseRuntimeError.checkoutUnavailable(session)) {
            _ = try await server.exec(.init(argv: ["pwd"], workdir: "/owner/work"), in: lease)
        }
        await server.release(lease)
        #expect(await provider.released.isEmpty)
    }
}

/// A grantor checkout that is not there at the first ask (the lane's first reset is running) and
/// is from then on.
private actor CheckoutCalls {
    let tree: URL
    private var asked = 0
    init(_ tree: URL) { self.tree = tree }
    func next() -> URL? {
        asked += 1
        return asked == 1 ? nil : tree
    }
}
