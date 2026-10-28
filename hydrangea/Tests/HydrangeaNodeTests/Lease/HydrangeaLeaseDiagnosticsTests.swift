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
        #expect(served.workspaceClass == "linuxVM")
        #expect(served.grantedAt != nil)
        await borrower.stop()
    }

    @Test("A command-only lease is listed with its class, kind, architecture and grant time")
    func commandOnlyLeaseListed() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let bare = try await borrower.offer(F.offer(), to: F.grantorID)
        let rows = await mesh.node.leaseDiagnostics().served
        let row = try #require(rows.first)
        #expect(rows.map(\.leaseID) == [bare.id])
        #expect(row.state == .active && row.parkedCount == 0)
        #expect(row.workspaceClass == bare.local.workspace.workspaceClass.rawValue)
        #expect(row.kind == bare.local.kind.rawValue)
        #expect(row.architecture == bare.architecture)
        #expect(row.grantedAt == bare.grantedAt)
        let served = try #require(await grantor.servedLeases().first)
        #expect(!served.hasLane && served.runningCount == 0)
        // `held` is the borrower role's, and this node borrows nothing.
        #expect(await mesh.node.leaseDiagnostics().held.isEmpty)
        // An ended lease is gone.
        await borrower.release(bare.id)
        #expect(await leaseEventually { await mesh.node.leaseDiagnostics().served.isEmpty })
        await borrower.stop()
    }

    @Test("A fenced lease reads warm for adoption; a worktree lease and a bare one both list")
    func fencedAndMixed() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let spec = WorkspaceLeaseSpec(
            workspaceClass: .linuxVM, architectures: ["arm64"], logicalName: "session-vm",
            worktree: WorkspaceLeaseWorktree(
                sessionID: F.session, projectUUID: UUID(), guestPath: "/work"))
        let tree = try await borrower.offer(F.offer(spec: spec), to: F.grantorID)
        let bare = try await borrower.offer(F.offer(), to: F.grantorID)
        let before = await grantor.servedLeases()
        #expect(Set(before.map(\.lease.id)) == [tree.id, bare.id])
        #expect(before.first { $0.lease.id == tree.id }?.hasLane == true)
        #expect(before.first { $0.lease.id == bare.id }?.hasLane == false)

        await grantor.observeOwnerGeneration(2, for: F.session)
        let rows = await mesh.node.leaseDiagnostics().served
        #expect(!rows.isEmpty)
        #expect(rows.allSatisfy { $0.state == .warmForAdoption })
        await borrower.stop()
    }
}
