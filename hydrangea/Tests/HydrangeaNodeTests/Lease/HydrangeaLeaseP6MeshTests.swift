import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing
@testable import HydrangeaNode

@Suite("C5 P6 completion notes", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseP6MeshTests {
    typealias F = LeaseNodeFixtures
    @Test(arguments: [SyncTransportHint.relay, .lan])
    func pendingPerHeldExitAndAbsentOnDirect(transport: SyncTransportHint) async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect(transport: transport)
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        await grantor.setWriteBackCursor { _ in 7 }
        let first = try await borrower.exec(F.exec(lease.id))
        let second = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 2 })
        mesh.serving.processes.forEach { $0.finish(0) }
        #expect(await leaseEventually { await borrower.heldExitCount() == 2 })
        #expect((first as? any WorkspaceExecCompletionNoting)?.completionNote == nil)
        await mesh.advance(by: 29, armed: 2)
        #expect(await borrower.heldExitCount() == 2)
        await mesh.advance(by: 1, armed: 2)
        #expect(await first.wait() == 0)
        #expect(await second.wait() == 0)
        #expect((first as? any WorkspaceExecCompletionNoting)?.completionNote == .writeBackPending(host: F.grantorID))
        #expect((second as? any WorkspaceExecCompletionNoting)?.completionNote == .writeBackPending(host: F.grantorID))
        await borrower.writeBackApplied(leaseID: lease.id, through: 7)
        #expect(await borrower.heldExitCount() == 0)
        #expect(await first.wait() == 0)
        let direct = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 3 })
        mesh.serving.processes[2].finish(0)
        #expect(await direct.wait() == 0)
        #expect((direct as? any WorkspaceExecCompletionNoting)?.completionNote == nil)
        await borrower.stop()
    }
    @Test func sameTickCaptureAdvancesExactBarrier() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        _ = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })
        let before = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq)
        try mesh.ownerWrite("same-tick.txt", "new\n")
        let exact = try #require(await mesh.ownerLanes.leaseExecCursor(mesh.session))
        #expect(exact > before)
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq == exact)
    }

    @Test func initialCursorStartsOneLaneAndFollowReusesIt() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject) == nil)
        #expect(await mesh.ownerLanes.leaseExecCursor(mesh.session) != nil)
        let initial = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject))
        _ = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.epoch == initial.epoch)
    }

    @Test func zeroCursorWaitsForInitialReset() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let execID = UUID()
        let handle = try await borrower.exec(.init(leaseID: lease.id, execID: execID,
            argv: ["make"], workdir: "/work", laneOpSeq: 0))
        #expect(await leaseEventually { await grantor.isExecAwaitingLane(leaseID: lease.id, execID: execID) })
        #expect(mesh.serving.processes.isEmpty)
        await grantor.laneApplied(through: 0, session: F.session)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        mesh.serving.processes[0].finish(0)
        #expect(await handle.wait() == 0)
        await borrower.stop()
    }
}
