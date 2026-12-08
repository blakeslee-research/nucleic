import Foundation
import HydrangeaConvergence
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P8 on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.13): the owner follows a
/// lease's write-back lane with an adopting replica, so a guest write that collides with an owner
/// edit is parked with its provenance instead of overwriting the owner's version; and a grantor
/// whose lane checkout is ready acquires the guest before the first command (the prepared
/// checkout), which then runs without waiting at the exec barrier.
@Suite("Workspace leases, P8: adoption, parking, prepared checkouts", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseP8MeshTests {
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

    private func wait(_ handle: any ProcessHandle, _ mesh: LeaseLaneMesh) async -> Int32? {
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        _ = await mesh.drive { code.value != nil }
        waiting.cancel()
        return code.value
    }

    // MARK: - Adoption

    // MARK: - Parking while a command runs

    @Test("A guest write that collides with an owner edit parks with provenance; a non-colliding one applies")
    func collidingGuestWriteParks() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("fmt.swift", "let a=1\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.guestRead("fmt.swift") == "let a=1\n"
        })

        // The agent edits a file and formats it remotely at once: the barrier put the edit in the
        // checkout first, so the guest's rewrite is based on it and applies.
        try mesh.ownerWrite("fmt.swift", "let a =  1\n")
        let cursor = try #require(await mesh.ownerLanes.leaseExecCursor(mesh.session))
        let format = try await mesh.borrower.exec(LeaseExecRequest(
            leaseID: lease.id, execID: UUID(), argv: ["swift-format"], workdir: "/work",
            laneOpSeq: cursor))
        #expect(await mesh.drive { mesh.lease.serving.processes.count == 1 })
        #expect(await mesh.guestRead("fmt.swift") == "let a =  1\n")
        try await mesh.guestWrite("fmt.swift", "let a = 1\n")
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        #expect(await wait(format, mesh) == 0)
        #expect(mesh.ownerRead("fmt.swift") == "let a = 1\n")
        #expect(await mesh.ownerLanes.leaseParkedEdits().isEmpty)

        // A build: the guest writes notes.txt and a build output while the owner, unseen by the
        // grantor yet, writes notes.txt too.
        let build = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 2 })
        try mesh.ownerWrite("notes.txt", "owner's notes\n")
        try await mesh.guestWrite("notes.txt", "guest's notes\n")
        try await mesh.guestWrite("out/generated.txt", "built\n")
        // h3-sdk-fix-7 (class T): the wait above (`== 2`) only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 2 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 2 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[1].finish(0)
        await mesh.settle()
        #expect(await wait(build, mesh) == 0, "a parked write holds no exit")
        #expect(mesh.ownerRead("out/generated.txt") == "built\n", "no collision: applied")
        #expect(mesh.ownerRead("notes.txt") == "owner's notes\n", "the owner's version stays")

        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["notes.txt"])
        let record = try #require(parked.first)
        #expect(record.provenance.leaseID == lease.id)
        #expect(record.provenance.grantorDeviceID == F.grantorID)
        #expect(record.provenance.sessionID == mesh.session)
        let fence = try #require(await mesh.grantorLanes.servedCursor(.lease(leaseID: lease.id))?.opSeq)
        #expect(record.provenance.opSeq >= 1 && record.provenance.opSeq <= fence)
        #expect(await asideText(mesh, record) == "guest's notes\n")

        // The owner's version is the one everywhere: it reaches the checkout, and parks nothing.
        #expect(await mesh.drive { await mesh.guestRead("notes.txt") == "owner's notes\n" })
        #expect(await mesh.ownerLanes.leaseParkedEdits().count == 1)

        // B5 §10's surface lists it with its provenance; Discard drops the guest's version only.
        let node = mesh.lease.node
        await node.installLaneServiceForTesting(mesh.ownerLanes)
        let listed = await node.parkedEdits()
        #expect(listed.map(\.path) == ["notes.txt"])
        #expect(listed.first?.lease?.leaseID == lease.id)
        #expect(listed.first?.lease?.opSeq == record.provenance.opSeq)
        #expect(listed.first?.holder == F.grantorID)
        #expect(listed.first?.copies == 1)
        let aside = try #require(await mesh.ownerLanes.leaseParkedAside(record))
        #expect(await node.discardParkedEdit(namespace: LeaseLaneMesh.projectUUID, path: "notes.txt")
            == .discarded)
        #expect(await node.parkedEdits().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: aside.path))
        #expect(mesh.ownerRead("notes.txt") == "owner's notes\n")
        await node.installLaneServiceForTesting(mesh.grantorLanes)
    }

    // MARK: - The prepared checkout

    // MARK: - Grantor restart mid-parking

}
