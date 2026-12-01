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

    @Test func backendToolsApprovalsEventsAndExit() async throws {
        let r = try await start(tools: true)
        defer { Task { await stop(r) } }
        #expect(await leaseEventually { await r.broker.outstandingRequests().count == 1 })
        let card = try #require(await r.broker.outstandingRequests().first)
        #expect(card.sessionID == F.session)
        #expect(card.toolName == "Bash")
        #expect(await r.events.texts.first?.contains("owner-only") == true)
        #expect(await r.broker.resolve(card.id, .allow(), by: "owner") == .resolved)
        #expect(await leaseEventually { await r.events.texts.count == 2 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        let approvalTexts = await r.events.texts
        guard approvalTexts.count >= 2 else {
            Issue.record("only \(approvalTexts.count) of the 2 event texts arrived (h3-sdk-fix-7: index after a wait)")
            return
        }
        #expect(approvalTexts[1].contains("allow"))
        let cli = try #require(await r.local.processes.first)
        #expect(cli.exec.argv == ["fake-agent"])
        #expect(cli.exec.attribution?.sessionID == F.session)
        #expect(cli.hold.owner == F.session && cli.hold.ownerGeneration == 1 && cli.hold.kind == .run)
        cli.writeRaw(Data("one\ntwo\nthree\n".utf8)); cli.finish(0)
        #expect(await leaseEventually { await r.events.ended })
        #expect(await r.events.failure == nil)
        #expect(await r.events.texts.suffix(3) == ["one", "two", "three"])
        #expect(await r.events.events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(await leaseEventually { await r.local.released.count == 1 })
        #expect(await r.endpoint.activeLeaseCount == 0)
        #expect(await r.borrower.heldLeases().isEmpty)
    }
    @Test func reconnectResumesEventsWithoutDuplicates() async throws {
        let r = try await start()
        defer { Task { await stop(r) } }
        let cli = try #require(await r.local.processes.first)
        for i in 0..<30 { cli.writeRaw(Data("\(i)\n".utf8)) }
        #expect(await leaseEventually { await r.events.events.count == 30 })
        let old = r.box.client
        let second = try await r.mesh.reconnect()
        r.box.set(second)
        await old.disconnect()
        for i in 30..<100 { cli.writeRaw(Data("\(i)\n".utf8)) }
        cli.finish(0)
        #expect(await leaseEventually { await r.events.ended })
        #expect(await r.events.failure == nil)
        #expect(await r.events.texts == (0..<100).map(String.init))
        #expect(r.box.resumes.count == 2)
        // h3-sdk-fix-7 (class T): the waits above only record their failure; an index past the end ends the test process.
        guard r.box.resumes.count >= 2 else {
            Issue.record("only \(r.box.resumes.count) of the 2 resumes happened (h3-sdk-fix-7: index after a wait)")
            return
        }
        #expect(r.box.resumes[1]?.epoch == (try await r.mesh.grantor()).epoch)
        #expect(await r.local.processes.count == 1)
    }
    @Test func grantorRestartLosesRunWithExistingReason() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let traceTests = HydrangeaLeaseTraceRingTests()
        let (trace, time) = await traceTests.ownerTrace(generation: 1, rig: rig)
        let r = try await start(traceIngest: { session, generation, events in
            await trace.ingestLeaseTrace(sessionID: session, ownerGeneration: generation, events: events)
        })
        defer { Task { await stop(r) } }
        var losses = r.borrower.events().makeAsyncIterator()
        let cli = try #require(await r.local.processes.first)
        cli.writeRaw(Data("before restart\n".utf8))
        #expect(await leaseEventually { await r.events.events.count == 1 })
        let grantor = try await r.mesh.grantor()
        _ = await grantor.noteTrace(leaseID: r.lease.id,
            events: HydrangeaLeaseTraceRingTests.interruptedStep(time, reaching: true))
        #expect(await leaseEventually { await grantor.traceRing(r.lease.id)?.isEmpty == true })
        let old = r.box.client
        await r.mesh.node.stopWorkspaceLeases()
        let second = try await r.mesh.reconnect()
        r.box.set(second)
        await old.disconnect()
        let loss = await losses.next()
        guard case .lost(let lease, let reason) = loss else { Issue.record("missing loss"); return }
        #expect(lease.id == r.lease.id)
        #expect(reason == .grantorRestarted)
        #expect(await leaseEventually { await r.events.ended })
        #expect(await r.events.failure != nil)
        #expect(await r.events.texts == ["before restart"])
        #expect(await r.local.processes.count == 1, "B7 decides rerun; the transport never reruns")
        let decision = await traceTests.decide(trace)
        #expect(decision.action == .ask)
        #expect(decision.reasons.contains(.networkReach))
        #expect(!decision.evidence.isEmpty)
    }
    @Test func ordinaryExecNeverParsesRunMagic() async throws {
        let mesh = try await LeaseTestMesh.make(serving: FakeLeaseServing(byteStreams: true))
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let cli = try #require(mesh.serving.processes.first)
        let bytes = LeaseStreamFramer.magic + Data([255, 0, 13, 10, 0])
        cli.writeRaw(bytes); cli.finish(0)
        var received = Data()
        for try await chunk in handle.stdoutBytes { received.append(chunk) }
        #expect(received == bytes)
        #expect(await handle.wait() == 0)
        await borrower.stop()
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

extension HydrangeaLeaseP11MeshTests {
    @Test func terminalEventWaitsForWriteBackFence() async throws {
        let r = try await start()
        defer { Task { await stop(r) } }
        let grantor = try await r.mesh.grantor()
        await grantor.setWriteBackCursor { _ in 12 }
        let cli = try #require(await r.local.processes.first)
        cli.writeRaw(Data("before\n@finished\n".utf8)); cli.finish(0)
        #expect(await leaseEventually { await r.events.events.count == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await r.events.events.count == 1)
        #expect(!(await r.events.ended))
        await r.borrower.writeBackApplied(leaseID: r.lease.id, through: 12)
        #expect(await leaseEventually { await r.events.ended })
        #expect(await r.events.events.map(\.kind.tag) == ["assistantText", "runFinished"])
    }
}

extension HydrangeaLeaseP11MeshTests {
    @Test func backendFailureStillWaitsForWriteBackFence() async throws {
        let r = try await start()
        defer { Task { await stop(r) } }
        let grantor = try await r.mesh.grantor()
        await grantor.setWriteBackCursor { _ in 13 }
        let cli = try #require(await r.local.processes.first)
        cli.writeRaw(Data("before\n@throw\n".utf8))
        #expect(await leaseEventually { await r.events.events.count == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(!(await r.events.ended))
        #expect(await r.local.released.isEmpty)
        await r.borrower.writeBackApplied(leaseID: r.lease.id, through: 13)
        #expect(await leaseEventually { await r.events.ended })
        #expect(await r.events.failure?.contains("backend failed") == true)
        #expect(await leaseEventually { await r.local.released.count == 1 })
    }
}
