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
private actor Losses {
    var attachments: [WorkspaceRunAttachment] = []
    func append(_ loss: WorkspaceRunLoss) { attachments.append(loss.attachment) }
}
@Suite struct WorkspaceLeaseRuntimeTests {
    private func offer() -> WorkspaceLeaseOffer {
        .init(leaseID: UUID(), sessionID: session, ownerGeneration: 4,
              spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased",
                          worktree: .init(sessionID: session, projectUUID: UUID(), guestPath: "/owner/work")))
    }
    // MARK: - C5 P8: the prepared checkout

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
