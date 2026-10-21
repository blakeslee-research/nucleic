import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 §8.20: what a viewer lists of a node's leases.
@Suite("Workspace leases: diagnostics for the viewer", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseDiagnosticsTests {
    typealias F = LeaseNodeFixtures

    @Test("A node that has taken no lease lists none")
    func emptyBeforeAnyLease() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        #expect(await mesh.node.leaseDiagnostics().isEmpty)
        _ = try await mesh.grantor()
        let diagnostics = await mesh.node.leaseDiagnostics()
        #expect(diagnostics.isEmpty)
        #expect(diagnostics.held.isEmpty && diagnostics.served.isEmpty && diagnostics.pendingOffers == 0)
    }

    @Test("A lease the node lends over a session's checkout shows who borrows it, and its state")
    func servedRows() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        _ = try await mesh.grantor()
        let spec = WorkspaceLeaseSpec(
            workspaceClass: .linuxVM, architectures: ["arm64"], logicalName: "session-vm",
            worktree: WorkspaceLeaseWorktree(
                sessionID: F.session, projectUUID: UUID(), guestPath: "/work"))
        let lease = try await borrower.offer(F.offer(spec: spec), to: F.grantorID)

        let served = try #require(await mesh.node.leaseDiagnostics().served.first)
        #expect(served.leaseID == lease.id)
        #expect(served.role == .served)
        #expect(served.grantorDeviceID == F.grantorID)
        #expect(served.borrowerDeviceID == F.borrowerID)
        #expect(served.sessionID == F.session)
        #expect(served.state == .active)
        #expect(served.parkedCount == 0)
        // A lease with no checkout has no lane record, so it is not listed (a follow-up).
        let bare = try await borrower.offer(F.offer(), to: F.grantorID)
        let rows = await mesh.node.leaseDiagnostics().served
        #expect(rows.map(\.leaseID) == [lease.id])
        #expect(!rows.contains { $0.leaseID == bare.id })
        await borrower.stop()
    }
}
