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

    @Test("A concurrent owner edit the owner has not published yet stays too, and an unreplaced guest write still applies")
    func aConcurrentOwnerEditStaysAndOtherWritesApply() async throws {
        let (mesh, hold, lease) = try await holdingMesh(files: ["shared.txt": "base\n", "keep.txt": "k\n"])
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try await mesh.guestWrite("built/out.txt", "built\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == "owner\n" })
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])

        // The owner edits the path again, and the edit is not published when its follow starts.
        hold.set(false)
        try mesh.ownerWrite("shared.txt", "owner again\n")
        for _ in 0..<8 { await mesh.tick() }
        #expect(await mesh.drive(upTo: 40) { await ownerFollowsWriteBack(mesh, lease.id) })
        for _ in 0..<6 { await mesh.advance(0.5) }
        #expect(mesh.ownerRead("shared.txt") == "owner again\n")
        #expect(mesh.ownerRead("built/out.txt") == "built\n", "the unreplaced write applies")
        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["shared.txt"])
        #expect(await parked.first.asyncMap { await asideText(mesh, $0) } == "guest\n")
        // The owner's last version reaches the checkout and parks nothing more.
        #expect(await mesh.drive { await mesh.guestRead("shared.txt") == "owner again\n" })
        #expect(await mesh.ownerLanes.leaseParkedEdits().count == 1)
    }

    @Test("A forward op that deletes a path the guest wrote keeps the guest's version, the owner's deletion stays")
    func aForwardDeletionKeepsTheGuestsVersion() async throws {
        let (mesh, hold, lease) = try await holdingMesh()
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try FileManager.default.removeItem(
            atPath: (mesh.ownerTree as NSString).appendingPathComponent("shared.txt"))
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == nil })
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])

        await followAndSettle(mesh, hold, lease)
        #expect(mesh.ownerRead("shared.txt") == nil, "the owner's deletion stays")
        let record = try #require(await mesh.ownerLanes.leaseParkedEdits().first)
        #expect(record.path == "shared.txt")
        #expect(await asideText(mesh, record) == "guest\n")
    }

    // MARK: - Ordering across connections

    @Test("With the write-back frames slow on the wire, the preserved version still parks and the owner's edit stays")
    func reorderedFramesStillPark() async throws {
        let (mesh, hold, lease) = try await holdingMesh()
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == "owner\n" })

        // The owner follows, but the grantor's write-back frames (its server connection) are slow
        // while its forward acks (the other connection) are not.
        await mesh.link.holdWriteBackFrames()
        hold.set(false)
        #expect(await mesh.drive(upTo: 40) { await mesh.link.heldWriteBackCount > 0 })
        try mesh.ownerWrite("more.txt", "more\n")
        for _ in 0..<8 { await mesh.advance(0.5) }
        #expect(mesh.ownerRead("shared.txt") == "owner\n")
        #expect(await mesh.guestRead("more.txt") == "more\n", "the forward lane keeps flowing")

        await mesh.link.releaseWriteBackFrames()
        for _ in 0..<12 { await mesh.advance(0.5) }
        #expect(mesh.ownerRead("shared.txt") == "owner\n", "the guest's version never wins")
        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["shared.txt"])
        #expect(await parked.first.asyncMap { await asideText(mesh, $0) } == "guest\n")
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id).isEmpty)
    }

    // MARK: - Fences and bounds

    @Test("A frame of a stale owner generation is rejected and preserves nothing; the real frame preserves once")
    func aStaleGenerationFrameIsRejected() async throws {
        let (mesh, hold, lease) = try await holdingMesh()
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        let reverse = LaneSubject.lease(leaseID: lease.id)
        let before = try #require(await mesh.grantorLanes.servedCursor(reverse))
        let stale = LaneFrame(
            subject: mesh.sessionSubject, epoch: 1, frameSeq: 99, ownerGeneration: 0,
            sealedOps: Data([0, 1, 2, 3]), keyGeneration: 1)
        await mesh.grantorLanes.receive(stale, from: F.borrowerID)
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id).isEmpty)
        #expect(await mesh.guestRead("shared.txt") == "guest\n", "the stale frame changed nothing")
        #expect(await mesh.grantorLanes.servedCursor(reverse) == before, "and captured nothing")

        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == "owner\n" })
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])
        // The stale frame again, after the real one: still nothing, and not preserved twice.
        await mesh.grantorLanes.receive(stale, from: F.borrowerID)
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])

        await followAndSettle(mesh, hold, lease)
        #expect(await mesh.ownerLanes.leaseParkedEdits().map(\.path) == ["shared.txt"])
    }

    @Test("Preservation costs the forward lane no wait: later owner edits land at once while a version is kept")
    func preservationDoesNotStallTheForwardLane() async throws {
        let (mesh, hold, lease) = try await holdingMesh()
        defer { Task { await mesh.stop() } }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 20) { await mesh.guestRead("shared.txt") == "owner\n" })
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id) == ["shared.txt"])

        // Edit after edit, with a path preserved the whole time: each lands within the lane's own
        // debounce and ack, far inside the 5 s write-back hold, in virtual time.
        for round in 1...4 {
            try mesh.ownerWrite("round-\(round).txt", "r\(round)\n")
            let landed = await mesh.drive(1, upTo: 6) {
                await mesh.guestRead("round-\(round).txt") == "r\(round)\n"
            }
            #expect(landed, "round \(round) landed inside six virtual seconds")
        }
        let applied = try #require(await mesh.grantorLanes.leaseCheckoutApplied(mesh.session))
        let published = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq)
        #expect(applied == published, "the checkout is level with the owner's lane")

        await followAndSettle(mesh, hold, lease)
        #expect(await mesh.ownerLanes.leaseParkedEdits().map(\.path) == ["shared.txt"])
    }

    @Test("Once the owner has followed, a replaced guest write is handed off as before and nothing is kept")
    func aFollowingOwnerNeedsNoPreservation() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("shared.txt", "base\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.guestRead("shared.txt") == "base\n"
        })
        for _ in 0..<3 { await mesh.advance(0.5) }

        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        #expect(await mesh.drive(upTo: 30) { await mesh.guestRead("shared.txt") == "owner\n" })
        #expect(await mesh.grantorLanes.preservedGuestPaths(lease.id).isEmpty)
        for _ in 0..<6 { await mesh.advance(0.5) }
        #expect(await mesh.ownerLanes.leaseParkedEdits().map(\.path) == ["shared.txt"])
        #expect(mesh.ownerRead("shared.txt") == "owner\n")
    }

    // MARK: - The record

    @Test("A parked record written before the owner generation was kept still decodes")
    func anOldParkedRecordDecodes() throws {
        let leaseID = UUID()
        let bare = try JSONEncoder().encode(
            HydrangeaParkedEditLease(
                leaseID: leaseID, grantorDeviceID: "g", sessionID: F.session, opSeq: 3))
        let decoded = try JSONDecoder().decode(HydrangeaParkedEditLease.self, from: bare)
        #expect(decoded.ownerGeneration == nil)
        #expect(decoded.opSeq == 3)

        let fresh = HydrangeaParkedEditLease(
            leaseID: leaseID, grantorDeviceID: "g", sessionID: F.session, opSeq: 3,
            ownerGeneration: 7)
        let encoded = try JSONEncoder().encode(fresh)
        #expect(try JSONDecoder().decode(HydrangeaParkedEditLease.self, from: encoded) == fresh)
        #expect(!String(decoding: bare, as: UTF8.self).contains("ownerGeneration"),
            "a lease with no generation encodes as before")
    }
}

extension Optional {
    fileprivate func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let self else { return nil }
        return await transform(self)
    }
}

