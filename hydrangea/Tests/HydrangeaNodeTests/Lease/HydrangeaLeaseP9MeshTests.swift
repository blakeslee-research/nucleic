import Foundation
import HydrangeaConvergence
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P9 on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15): the causal stamp that
/// orders the grantor's write-back frames against its forward acks across two connections, the
/// completion note that says a command's write-back parked something, and the adoption of a
/// fenced lease's warm guest by the session's new owner.
@Suite("Workspace leases, P9: causal stamp, adoption", .serialized, .timeLimit(.minutes(3)))
struct HydrangeaLeaseP9MeshTests {
    typealias F = LeaseNodeFixtures

    private func ownerFollowsWriteBack(_ mesh: LeaseLaneMesh, _ leaseID: UUID) async -> Bool {
        await mesh.ownerLanes.replica(.lease(leaseID: leaseID))?.cursor != nil
    }

    private func wait(_ handle: any ProcessHandle, _ mesh: LeaseLaneMesh) async -> Int32? {
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        _ = await mesh.drive { code.value != nil }
        waiting.cancel()
        return code.value
    }

    // MARK: - The reorder race

    // MARK: - The completion note

    // MARK: - Adoption

    private func inode(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? UInt64
    }

    private func adoptingOffer(_ mesh: LeaseLaneMesh, prior: UUID, generation: UInt64)
        -> WorkspaceLeaseOffer
    {
        let base = mesh.offer()
        return WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: F.session, ownerGeneration: generation, spec: base.spec,
            adopt: WorkspaceLeaseAdoption(priorLeaseID: prior))
    }

    @Test("A fenced lease keeps its guest and checkout warm; the new owner's offer adopts them and the checkout resets in place")
    func adoptionResetsTheWarmCheckoutInPlace() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let events = mesh.borrower.events()
        try mesh.ownerWrite("kept.txt", "kept\n")
        let first = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("kept.txt") == "kept\n" })
        let tree = try #require(await mesh.grantorTree())
        let directory = try #require(inode(tree))

        // The interrupted step left a half-finished write in the guest's mount.
        try await mesh.guestWrite("scratch.txt", "interrupted\n")

        // The takeover: the session's new owner (this device, at the next generation) promoted a
        // checkpoint's worktree, which differs from the lane the grantor had.
        mesh.ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: F.session, path: mesh.ownerTree, branch: "nucleic/lease-chat",
                projectUUID: LeaseLaneMesh.projectUUID, ownerGeneration: 2),
            for: F.session)
        try mesh.ownerWrite("promoted.txt", "from the checkpoint\n")
        try FileManager.default.removeItem(
            atPath: (mesh.ownerTree as NSString).appendingPathComponent("kept.txt"))

        let second = try await mesh.borrower.offer(
            adoptingOffer(mesh, prior: first.id, generation: 2), to: F.grantorID)

        // The first lease was fenced by the newer generation and the second adopted its guest:
        // the host was asked to adopt the first's hold, and retired it once the second held.
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(first, .revoked(.fenced)))
        let grantor = try await mesh.lease.grantor()
        #expect(await grantor.entry(first.id) == nil)
        #expect(await grantor.entry(second.id)?.isLive == true)
        #expect(mesh.lease.serving.adopted.count == 1)
        #expect(mesh.lease.serving.released.count == 1)

        // The checkout was reset in place: the same directory (the guest's mount stays valid), the
        // new owner's files in it, and nothing the interrupted step left.
        #expect(await mesh.drive { await mesh.guestRead("promoted.txt") == "from the checkpoint\n" })
        #expect(await mesh.guestRead("scratch.txt") == nil)
        #expect(await mesh.guestRead("kept.txt") == nil)
        let after = try #require(await mesh.grantorTree())
        #expect(after.path == tree.path)
        #expect(inode(after) == directory)
        #expect(await mesh.grantorLanes.leaseCheckoutApplied(mesh.session) != nil)

        // The new lease's write-back lane works: a guest write reaches the new owner.
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, second.id) })
        try await mesh.guestWrite("out.txt", "built after adoption\n")
        let run = try await mesh.borrower.exec(F.exec(second.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        #expect(await wait(run, mesh) == 0)
        #expect(mesh.ownerRead("out.txt") == "built after adoption\n")
    }

}
