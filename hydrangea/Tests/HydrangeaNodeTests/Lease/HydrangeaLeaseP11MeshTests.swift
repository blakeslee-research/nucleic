import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaPluginKit
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

@Suite("P11 run leases on the fake mesh", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseP11MeshTests {
    typealias F = LeaseNodeFixtures
    struct Running {
        let mesh: LeaseTestMesh
        let box: LeaseClientBox
        let borrower: HydrangeaLeaseBorrower
        let local: P11Provider
        let provider: MeshWorkspaceExecProvider
        let lease: WorkspaceLease
        let run: WorkspaceRunLease
        let events: P11Events
        let broker: InMemoryApprovalBroker
        let endpoint: ToolEndpointServer
        let owner: RunLeaseToolOwner
    }
    func start(tools: Bool = false,
               traceIngest: @escaping HydrangeaLeaseBorrower.TraceIngest = HydrangeaLeaseBorrower.noTrace) async throws -> Running {
        let local = P11Provider()
        let server = WorkspaceLeaseServer(leasableClasses: [.sessionContainer], resolver: P11Resolver(),
                                         provider: { _ in local }, checkout: { _ in nil })
        await server.configureRuns(P11Factory(useTools: tools))
        let mesh = try await LeaseTestMesh.make(runServing: server)
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box, traceIngest: traceIngest)
        let provider = MeshWorkspaceExecProvider(client: borrower,
            offer: { _, _, _ in F.offer(spec: F.spec(.sessionContainer)) },
            candidates: { _ in [F.grantorID] }, laneCursor: { _ in nil })
        let lease = try await provider.acquire(.container(P11Resolver.container()),
                                               for: F.session, ownerGeneration: 1, kind: .run)
        let broker = InMemoryApprovalBroker()
        let endpoint = ToolEndpointServer(configuration: .init(
            identity: .init(serverName: "owner", tokenEnvVar: "OWNER_TOKEN")),
            tools: try .init([HostTool(name: "owner_echo", description: "Only the owner registers this") { call in
                .text("\(call.context.sessionID.rawValue):\(call.arguments["text"]?.stringValue ?? "")")
            }]))
        let owner = RunLeaseToolOwner(endpoint: endpoint,
            request: .init(sessionID: F.session, backend: .claudeCode, placement: .host,
                           grants: .init(), extensions: .init()), broker: broker,
            accept: { lease, path, body in await endpoint.acceptRunLease(lease, path: path, body: body) })
        let request = try RunLeaseSpecification(RunSpec(sessionID: F.session, worktree: "/work",
            prompt: .init(parts: [.text("test")]), extensions: .init())).request(backend: .claudeCode)
        let run = try await provider.run(request, in: lease,
            serve: { peer, method, value in try await owner.handle(peer: peer, method: method, value: value) },
            finished: { await owner.close() })
        let events = P11Events()
        Task { await events.consume(run.events) }
        #expect(await leaseEventually { await local.processes.count == 1 })
        return Running(mesh: mesh, box: box, borrower: borrower, local: local, provider: provider,
                       lease: lease, run: run, events: events, broker: broker, endpoint: endpoint, owner: owner)
    }
    func stop(_ r: Running) async {
        r.run.process.sendSignal(9)
        await r.owner.close(); await r.endpoint.stop(); await r.borrower.stop(); await r.mesh.stop()
    }

}

extension HydrangeaLeaseP11MeshTests {
    @Test func fakeCLIWriteBackLandsBeforeRunEnds() async throws {
        let local = P11Provider(writes: true)
        let node = LeaseBox<HydrangeaNode?>(nil)
        let server = WorkspaceLeaseServer(leasableClasses: [.sessionContainer], resolver: P11Resolver(),
            provider: { _ in local }, checkout: { session in await node.value?.leaseCheckout(of: session) })
        await server.configureRuns(P11Factory(useTools: false))
        let mesh = try await LeaseLaneMesh.make(runServing: server)
        node.set(mesh.lease.node)
        defer { Task { await mesh.stop() } }
        let oldOffer = mesh.offer()
        let offer = WorkspaceLeaseOffer(leaseID: oldOffer.leaseID, sessionID: oldOffer.sessionID,
            ownerGeneration: oldOffer.ownerGeneration,
            spec: WorkspaceLeaseSpec(workspaceClass: "sessionContainer", architectures: ["arm64"],
                logicalName: "p11", workdir: mesh.ownerTree, worktree: oldOffer.spec.worktree))
        let provider = MeshWorkspaceExecProvider(client: mesh.borrower, offer: { _, _, _ in offer },
            candidates: { _ in [F.grantorID] }, laneCursor: { _ in 0 })
        let lease = try await provider.acquire(.container(P11Resolver.container(mesh.ownerTree)),
                                               for: F.session, ownerGeneration: 1, kind: .run)
        #expect(await mesh.drive { await mesh.grantorTree() != nil })
        let request = try RunLeaseSpecification(RunSpec(sessionID: F.session, worktree: mesh.ownerTree,
            prompt: .init(parts: [.text("write")]), extensions: .init())).request(backend: .claudeCode)
        let run = try await provider.run(request, in: lease, serve: { _, _, _ in .null })
        let events = P11Events()
        Task { await events.consume(run.events) }
        #expect(await mesh.drive { await local.processes.count == 1 })
        let cli = try #require(await local.processes.first)
        cli.writeRaw(Data("wrote run.txt\n".utf8)); cli.finish(0)
        #expect(await mesh.drive(upTo: 80) { await events.ended })
        #expect(await events.failure == nil)
        #expect(mesh.ownerRead("run.txt") == "from fake CLI\n")
        #expect(await leaseEventually { await local.released.count == 1 })
    }
}

