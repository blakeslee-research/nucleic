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

    private func asideText(_ mesh: LeaseLaneMesh, _ record: HydrangeaLeaseParkedEdits.Record) async
        -> String?
    {
        guard let url = await mesh.ownerLanes.leaseParkedAside(record) else { return nil }
        return FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - The reorder race

    /// The wire reorders (the grantor's write-back frames are slow, its forward ack is not): a guest
    /// write and an owner edit to the same path are concurrent, and the forward frame is applied
    /// after the hold limit. Returns what the owner's worktree holds and what it parked.
    private func raceOutcome(stampsOff: Bool) async throws -> (owner: String?, parked: [String]) {
        let off = LeaseBox(stampsOff)
        let mesh = try await LeaseLaneMesh.make(stampsOff: off)
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("shared.txt", "base\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.guestRead("shared.txt") == "base\n"
        })
        for _ in 0..<3 { await mesh.advance(0.5) }

        await mesh.link.holdWriteBackFrames()
        try await mesh.guestWrite("shared.txt", "guest\n")
        try mesh.ownerWrite("shared.txt", "owner\n")
        // Past the hold limit the grantor applies the owner's op and acks it, though the owner
        // has not got the guest's write: the ack is on the other connection and overtakes it.
        for _ in 0..<16 { await mesh.advance(0.5) }
        #expect(await mesh.guestRead("shared.txt") == "owner\n", "the forward op landed")
        #expect(await mesh.link.heldWriteBackCount > 0, "the guest's write is still in flight")

        await mesh.link.releaseWriteBackFrames()
        for _ in 0..<10 { await mesh.advance(0.5) }
        return (mesh.ownerRead("shared.txt"), await mesh.ownerLanes.leaseParkedEdits().map(\.path))
    }

    @Test("Without the stamp the race is real: the overtaking ack lets the guest's write win unparked")
    func theRaceIsReproducedWithoutTheStamp() async throws {
        let outcome = try await raceOutcome(stampsOff: true)
        #expect(outcome.owner == "guest\n", "the owner's concurrent edit was silently replaced")
        #expect(outcome.parked.isEmpty)
    }

    @Test("With the causal stamp the same race parks the guest's write and keeps the owner's edit")
    func theStampClosesTheRace() async throws {
        let outcome = try await raceOutcome(stampsOff: false)
        #expect(outcome.owner == "owner\n")
        #expect(outcome.parked == ["shared.txt"])
    }

    @Test("A grantor's heartbeats name its stamps, and an owner edit the guest has seen still applies the guest's write")
    func theStampDoesNotParkWhatTheGuestSaw() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        try mesh.ownerWrite("fmt.swift", "let a=1\n")
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive {
            guard await ownerFollowsWriteBack(mesh, lease.id) else { return false }
            return await mesh.guestRead("fmt.swift") == "let a=1\n"
        })

        // The grantor stamps; the owner learns it from the first heartbeat on the channel.
        #expect(await mesh.drive {
            await mesh.borrower.writeBackCover(
                leaseID: lease.id, forward: LaneCursor(epoch: 1, opSeq: 0)) != .unstamped
        })

        // An edit the guest then builds on: the stamp for it says the guest saw it, the owner has
        // applied the write-back through the stamp, and the formatter's rewrite applies.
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
        let note = (format as? any WorkspaceExecCompletionNoting)?.completionNote
        #expect(note == nil, "nothing parked and the write-back landed: no note")
    }

    // MARK: - The completion note

    @Test("A command whose write-back parked something says so in its completion note")
    func theNoteSaysWhatParked() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })

        let build = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })
        try mesh.ownerWrite("notes.txt", "owner's notes\n")
        try await mesh.guestWrite("notes.txt", "guest's notes\n")
        try await mesh.guestWrite("out/generated.txt", "built\n")
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        await mesh.settle()
        #expect(await wait(build, mesh) == 0)
        #expect(await mesh.ownerLanes.leaseParkedEdits().map(\.path) == ["notes.txt"])
        let noting = try #require(build as? any WorkspaceExecCompletionNoting)
        #expect(noting.completionNote == .parked(
            host: F.grantorID, paths: ["notes.txt"], writeBackPending: false))

        // The next command's note names only what its own write-back parked.
        let again = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 2 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 2 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 2 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[1].finish(0)
        #expect(await wait(again, mesh) == 0)
        #expect((again as? any WorkspaceExecCompletionNoting)?.completionNote == nil)
    }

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

    @Test("A fenced lease nobody adopts is reaped after the grace: its hold is released and its checkout goes")
    func anUnadoptedFencedLeaseIsReaped() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let first = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") == "# leased\n" })
        let tree = try #require(await mesh.grantorTree())

        // A newer owner generation is observed (gossip): the lease is fenced, its guest kept warm.
        let grantor = try await mesh.lease.grantor()
        await grantor.observeOwnerGeneration(2, for: F.session)
        for _ in 0..<4 { await mesh.advance(1) }
        if case .fenced = await grantor.entry(first.id)?.state {} else { Issue.record("not fenced") }
        #expect(await grantor.warmLaneGrants().map(\.leaseID) == [first.id])
        #expect(await grantor.laneGrants().isEmpty)
        #expect(mesh.lease.serving.released.isEmpty, "the guest stays warm")
        #expect(await mesh.grantorLanes.leaseCheckoutTree(mesh.session) != nil, "so does the checkout")
        #expect(FileManager.default.fileExists(atPath: tree.path))

        // Nobody adopts it: past the grace it is reaped.
        for _ in 0..<130 { await mesh.advance(1) }
        #expect(await grantor.entry(first.id) == nil)
        #expect(mesh.lease.serving.released.count == 1)
        #expect(await mesh.drive { await mesh.grantorLanes.leaseCheckoutTree(mesh.session) == nil })
    }
}
