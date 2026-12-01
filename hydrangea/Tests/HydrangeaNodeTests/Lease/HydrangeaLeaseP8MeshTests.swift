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

    /// Lane temp files (`.lane-<uuid>`) anywhere in the owner's worktree: a half-applied write.
    private func halfWritten(_ mesh: LeaseLaneMesh) -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: mesh.ownerTree)) ?? [])
            .filter { $0.contains(".lane-") }
    }

    private func wait(_ handle: any ProcessHandle, _ mesh: LeaseLaneMesh) async -> Int32? {
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        _ = await mesh.drive { code.value != nil }
        waiting.cancel()
        return code.value
    }

    // MARK: - Adoption

    @Test("The owner's first write-back reset leaves a differing owner file untouched and parks the guest's version")
    func firstResetAdoptsAndParks() async throws {
        let hold = LeaseBox(true)
        let mesh = try await LeaseLaneMesh.make(holdWriteBack: hold)
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("shared.txt", "base\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("shared.txt") == "base\n" })
        let reverse = LaneSubject.lease(leaseID: lease.id)
        #expect(await mesh.ownerLanes.replica(reverse) == nil, "held: no write-back follow yet")
        // The grantor's ack lands and the owner's due scan runs, all at this instant.
        await mesh.tick()
        await mesh.tick()

        // Both sides change shared.txt; the guest also adds a file. No virtual time passes from
        // here, so the owner's edit is not yet published when the first reset lands.
        try await mesh.guestWrite("shared.txt", "guest\n")
        try await mesh.guestWrite("guest-only.txt", "from the guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        hold.set(false)
        for _ in 0..<6 { await mesh.tick() }
        #expect(await mesh.ownerLanes.replica(reverse)?.cursor != nil)
        #expect(mesh.ownerRead("shared.txt") == "owner\n", "the owner's version is untouched")
        #expect(mesh.ownerRead("guest-only.txt") == "from the guest\n", "the guest's own change applies")

        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["shared.txt"])
        let record = try #require(parked.first)
        #expect(record.namespace == LeaseLaneMesh.projectUUID)
        #expect(record.provenance.leaseID == lease.id)
        #expect(record.provenance.grantorDeviceID == F.grantorID)
        #expect(record.provenance.sessionID == mesh.session)
        #expect(await asideText(mesh, record) == "guest\n", "the guest's version, set aside whole")
        #expect(halfWritten(mesh).isEmpty)

        // The owner's edit is published from here and reaches the checkout; nothing more parks.
        #expect(await mesh.drive { await mesh.guestRead("shared.txt") == "owner\n" })
        for _ in 0..<4 { await mesh.advance(0.5) }
        #expect(await mesh.ownerLanes.leaseParkedEdits().count == 1)
        #expect(mesh.ownerRead("shared.txt") == "owner\n")
    }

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

    @Test("After a partition the owner gets the guest's writes before the forward ack: a collision across it parks")
    func partitionCollisionParks() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("shared.txt", "base\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.guestRead("shared.txt") == "base\n"
        })
        for _ in 0..<3 { await mesh.advance(0.5) }

        // Cut off, both sides change shared.txt and each captures its change.
        await mesh.link.sever(F.borrowerID, F.grantorID)
        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        for _ in 0..<6 { await mesh.advance(0.5) }

        // Healed, the grantor moves first: it re-attaches the session lane and is replayed the
        // owner's edit, but holds it (unapplied, unacked) while the owner lacks its write-back.
        await mesh.link.heal()
        for _ in 0..<3 {
            await mesh.grantorLanes.tick()
            await mesh.settle()
        }
        #expect(await mesh.guestRead("shared.txt") == "guest\n", "held: the owner's op is not applied yet")

        // The owner re-attaches its write-back follow, takes the guest's write and parks it; then
        // the held forward frame lands.
        #expect(await mesh.drive { await mesh.guestRead("shared.txt") == "owner\n" })
        #expect(mesh.ownerRead("shared.txt") == "owner\n")
        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["shared.txt"])
        if let record = parked.first { #expect(await asideText(mesh, record) == "guest\n") }
    }

    // MARK: - The prepared checkout

    @Test("A prepared checkout: the guest is acquired before the first command, which runs without a barrier wait")
    func preparedCheckoutRunsTheFirstCommandAtOnce() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(mesh.lease.serving.prepared.isEmpty, "no checkout yet: nothing to prepare")

        // The lane reports the checkout: the grantor asks the host to prepare that lease's guest.
        #expect(await mesh.drive { mesh.lease.serving.prepared.count == 1 })
        let hold = try #require(await mesh.lease.grantor().entry(lease.id)?.localHold)
        #expect(mesh.lease.serving.prepared.map(\.id) == [hold.id])

        // The prepared-lane query reads the checkout in one step.
        let cursor = try #require(await mesh.ownerLanes.leaseExecCursor(mesh.session))
        #expect(await mesh.drive { await mesh.grantorLanes.leaseCheckoutApplied(mesh.session) == cursor })
        let material = try #require(await mesh.lease.node.preparedLaneMaterial(for: mesh.session))
        #expect(material.checkoutPath == (await mesh.grantorTree())?.path)
        #expect(material.laneOpSeq == cursor)
        #expect(material.laneEpoch == (await mesh.ownerLanes.servedCursor(mesh.sessionSubject))?.epoch)
        #expect(material.ownerDeviceID == F.borrowerID)
        #expect(material.ownerGeneration == 1)
        #expect(!material.nativeFilesStaged)

        // The first command names the owner's exact cursor and starts with no virtual time passing.
        let started = mesh.clock.nodeClock.now()
        let execID = UUID()
        let handle = try await mesh.borrower.exec(LeaseExecRequest(
            leaseID: lease.id, execID: execID, argv: ["make"], workdir: "/work", laneOpSeq: cursor))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })
        #expect(mesh.clock.nodeClock.now() == started, "no barrier wait")
        let grantor = try await mesh.lease.grantor()
        #expect(await grantor.isExecAwaitingLane(leaseID: lease.id, execID: execID) == false)
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process
        // (this guard also covers the `processes[0]` below).
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        #expect(mesh.lease.serving.processes[0].hold.id == hold.id)

        // Prepared once, however many reports follow.
        for _ in 0..<4 { await mesh.advance(0.5) }
        #expect(mesh.lease.serving.prepared.count == 1)
        mesh.lease.serving.processes[0].finish(0)
        #expect(await wait(handle, mesh) == 0)
    }

    // MARK: - Grantor restart mid-parking

    @Test("A grantor restart mid-parking leaves nothing half-applied, and what was parked survives")
    func grantorRestartMidParking() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let events = mesh.borrower.events()
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })

        // A first command parks one collision.
        let first = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })
        try mesh.ownerWrite("a.txt", "owner a\n")
        try await mesh.guestWrite("a.txt", "guest a\n")
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        await mesh.settle()
        #expect(await wait(first, mesh) == 0)
        #expect(await mesh.ownerLanes.leaseParkedEdits().map(\.path) == ["a.txt"])

        // A second is cut off from the owner: another collision and a new file, its exit held.
        let second = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 2 })
        await mesh.link.sever(F.borrowerID, F.grantorID)
        try mesh.ownerWrite("b.txt", "owner b\n")
        try await mesh.guestWrite("b.txt", "guest b\n")
        try await mesh.guestWrite("out.txt", "never delivered\n")
        // h3-sdk-fix-7 (class T): the wait before the sever (`== 2`) only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 2 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 2 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[1].finish(0)
        let code = LeaseFlag()
        let waiting = Task { code.set(await second.wait()) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(code.value == nil, "held for a write-back the owner has not got")

        // The grantor node restarts: lease service, lane service and connection all go.
        await mesh.lease.node.stopWorkspaceLeases()
        await mesh.grantorLanes.stop()
        let reconnected = try await mesh.lease.reconnect()
        mesh.box.set(reconnected)
        await mesh.client.disconnect()
        await mesh.link.heal()
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorRestarted))
        #expect(await leaseEventually { code.value == -1 }, "the held exit is never delivered")
        waiting.cancel()
        #expect(await mesh.drive { await mesh.ownerLanes.replica(.lease(leaseID: lease.id)) == nil })

        // Nothing half-applied: the owner's versions, no guest output, no lane temp files.
        #expect(mesh.ownerRead("a.txt") == "owner a\n")
        #expect(mesh.ownerRead("b.txt") == "owner b\n")
        #expect(mesh.ownerRead("out.txt") == nil)
        #expect(halfWritten(mesh).isEmpty)

        // The lease's lane state went with it; the parked version did not.
        let convergence = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-convergence")
        #expect(!FileManager.default.fileExists(
            atPath: convergence.appendingPathComponent("leases/\(lease.id.uuidString)").path))
        let parked = await mesh.ownerLanes.leaseParkedEdits()
        #expect(parked.map(\.path) == ["a.txt"])
        let record = try #require(parked.first)
        #expect(await asideText(mesh, record) == "guest a\n")
        // An owner restart reads it back from disk.
        var reread = HydrangeaLeaseParkedEdits(root: convergence.appendingPathComponent("lease-parked"))
        #expect(reread.all() == parked)
    }
}
