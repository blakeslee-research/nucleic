import Foundation
import HydrangeaConvergence
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5's last write-back gap on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.17): a
/// guest write that a forward op replaces before the owner has ever followed the write-back lane.
/// The owner's first follow is a reset to the lane's state, not its history, so the grantor keeps
/// the guest's version in the lane's shadow (withheld from capture) until that reset is acked, and
/// the owner, which does not take an edit the grantor's stamps do not vouch for as its baseline,
/// parks it with the same provenance as any other write-back conflict.
@Suite("Workspace leases, C5 gap: guest write replaced before the owner follows", .serialized, .timeLimit(.minutes(3)))
struct HydrangeaLeaseP11GapMeshTests {
    typealias F = LeaseNodeFixtures

    private func ownerFollowsWriteBack(_ mesh: LeaseLaneMesh, _ leaseID: UUID) async -> Bool {
        await mesh.ownerLanes.replica(.lease(leaseID: leaseID))?.cursor != nil
    }

    private func asideText(_ mesh: LeaseLaneMesh, _ record: HydrangeaLeaseParkedEdits.Record) async
        -> String?
    {
        guard let url = await mesh.ownerLanes.leaseParkedAside(record) else { return nil }
        return FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A lease whose owner does not follow the write-back lane yet, with `shared.txt` in the
    /// checkout and the grantor's write-back lane already serving.
    private func holdingMesh(files: [String: String] = ["shared.txt": "base\n"]) async throws
        -> (mesh: LeaseLaneMesh, hold: LeaseBox<Bool>, lease: MeshWorkspaceLease)
    {
        let hold = LeaseBox(true)
        let mesh = try await LeaseLaneMesh.make(holdWriteBack: hold)
        for (path, text) in files { try mesh.ownerWrite(path, text) }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        let ready = await mesh.drive {
            for (path, text) in files where await mesh.guestRead(path) != text { return false }
            return await mesh.grantorLanes.servedCursor(.lease(leaseID: lease.id)) != nil
        }
        #expect(ready, "the checkout is ready and the write-back lane is served before any command")
        for _ in 0..<3 { await mesh.advance(0.5) }
        let reverse = LaneSubject.lease(leaseID: lease.id)
        #expect(await mesh.ownerLanes.replica(reverse) == nil, "held: the owner has not followed")
        return (mesh, hold, lease)
    }

    private func followAndSettle(
        _ mesh: LeaseLaneMesh, _ hold: LeaseBox<Bool>, _ lease: MeshWorkspaceLease
    ) async {
        hold.set(false)
        #expect(await mesh.drive(upTo: 60) {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.grantorLanes.preservedGuestPaths(lease.id).isEmpty
        })
        for _ in 0..<4 { await mesh.advance(0.5) }
    }

    // MARK: - The gap

    @Test("A guest write replaced by a forward op before the owner follows is kept and parked when the owner follows")
    func theReplacedGuestWriteSurvives() async throws {
        let (mesh, hold, lease) = try await holdingMesh()
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == "owner\n" },
            "the forward op replaced the guest's write")
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])
        #expect(await mesh.ownerLanes.leaseParkedEdits().isEmpty, "nothing reached the owner yet")

        await followAndSettle(mesh, hold, lease)
        #expect(mesh.ownerRead("shared.txt") == "owner\n", "the owner's version stays")
        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["shared.txt"])
        let record = try #require(parked.first)
        #expect(record.provenance.leaseID == lease.id)
        #expect(record.provenance.grantorDeviceID == F.grantorID)
        #expect(record.provenance.sessionID == mesh.session)
        #expect(record.provenance.ownerGeneration == 1)
        #expect(await asideText(mesh, record) == "guest\n", "the guest's version, set aside whole")
        #expect(await mesh.guestRead("shared.txt") == "owner\n", "the checkout keeps the owner's")
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id).isEmpty, "released once carried")

        // The same surface as any write-back park (B5 §10): listed with its provenance, discardable.
        let node = mesh.lease.node
        await node.installLaneServiceForTesting(mesh.ownerLanes)
        let listed = await node.parkedEdits()
        #expect(listed.map(\.path) == ["shared.txt"])
        #expect(listed.first?.lease?.leaseID == lease.id)
        #expect(listed.first?.lease?.ownerGeneration == 1)
        #expect(listed.first?.holder == F.grantorID)
        #expect(await mesh.ownerLanes.leaseParkedEdits().count == 1, "parked once, not twice")
    }

    // MARK: - Ordering across connections

    // MARK: - Fences and bounds

    // MARK: - The record

}

