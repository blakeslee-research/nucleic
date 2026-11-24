import Foundation
import HydrangeaConvergence
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P5 on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.9): the grantor follows the
/// owner's session lane as `.lease` and serves the lease's write-back lane, and an exit is held
/// for the owner's applied cursor. The lane services run on the same virtual clock as the lease
/// timers; the lane wire between them can be severed.
@Suite("Workspace leases, P5: lanes both ways", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseP5MeshTests {
    typealias F = LeaseNodeFixtures

    private func ownerFollowsWriteBack(_ mesh: LeaseLaneMesh, _ leaseID: UUID) async -> Bool {
        await mesh.ownerLanes.replica(.lease(leaseID: leaseID))?.cursor != nil
    }

    // MARK: - Forward: the grantor follows the session lane

    @Test("The grantor follows the session lane as .lease into a checkout, and holds no standby coverage")
    func grantorFollowsAndApplies() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(try await mesh.lease.grantor().laneGrants().map(\.leaseID) == [lease.id])
        #expect(await mesh.borrower.laneBorrows().map(\.leaseID) == [lease.id])

        #expect(await mesh.drive { await mesh.guestRead("README.md") == "# leased\n" })
        #expect(await mesh.grantorLanes.leaseCheckoutTree(mesh.session) != nil)
        #expect(await mesh.grantorLanes.leaseCheckoutApplied(mesh.session) != nil)

        // The owner's later edits arrive in the checkout, new directories and removals included.
        try mesh.ownerWrite("Sources/App/main.swift", "print(1)\n")
        #expect(await mesh.drive { await mesh.guestRead("Sources/App/main.swift") == "print(1)\n" })
        try FileManager.default.removeItem(
            atPath: (mesh.ownerTree as NSString).appendingPathComponent("README.md"))
        #expect(await mesh.drive { await mesh.guestRead("README.md") == nil })

        // A lease's checkout is nobody's standby: it covers nothing and cannot be promoted.
        #expect(await mesh.grantorLanes.laneCoverage.isEmpty)
        #expect(await mesh.grantorLanes.coverageState.held.isEmpty)
        let promotion = await mesh.grantorLanes.promote(
            mesh.session, ownerGeneration: 1, repoPath: nil,
            destination: URL(fileURLWithPath: mesh.container).appendingPathComponent("promoted"),
            branch: nil, rollBackToCheckpoint: false, nativePlacement: nil)
        #expect(promotion.isFailure)
    }

    @Test("A command that names the owner's lane cursor waits for the checkout to apply it, and runs the moment it does")
    func execBarrierReleasedByTheLane() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })

        // The lane is cut; the owner edits, and its lane moves on without the grantor.
        await mesh.link.sever(F.borrowerID, F.grantorID)
        try mesh.ownerWrite("late.txt", "late\n")
        for _ in 0..<5 { await mesh.advance(0.5) }
        let target = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq)
        let applied = try #require(await mesh.grantorLanes.leaseCheckoutApplied(mesh.session))
        #expect(target > applied)

        let request = LeaseExecRequest(
            leaseID: lease.id, execID: UUID(), argv: ["make"], workdir: "/work", laneOpSeq: target)
        let started = mesh.clock.nodeClock.now()
        let handle = try await mesh.borrower.exec(request)
        try await Task.sleep(for: .milliseconds(250))
        #expect(mesh.lease.serving.processes.isEmpty, "held at the barrier: the checkout lacks the edit")
        #expect(await mesh.guestRead("late.txt") == nil)

        // The lane comes back: the grantor re-attaches from its cursor, applies, and the command runs.
        await mesh.link.heal()
        #expect(await mesh.drive(upTo: 8) { mesh.lease.serving.processes.count == 1 })
        #expect(await mesh.guestRead("late.txt") == "late\n", "the command saw the edit")
        let waited = mesh.clock.nodeClock.now().timeIntervalSince(started)
        #expect(waited < 5, "released by the lane, not by the 5 s barrier (\(waited) s)")

        // h3-sdk-fix-7 (class T): the waits above only record their failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        #expect(await handle.wait() == 0)
    }

    @Test("A grantor that is also the session's standby shares its one checkout with the lease")
    func standbyCheckoutIsShared() async throws {
        let mesh = try await LeaseLaneMesh.make(grantorIsStandby: true)
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })
        // One follow of the session lane, the standby's: its coverage stands.
        #expect(await mesh.grantorLanes.laneCoverage.map(\.sessionID) == [mesh.session])

        // The barrier still releases from that follow.
        await mesh.link.sever(F.borrowerID, F.grantorID)
        try mesh.ownerWrite("shared.txt", "x\n")
        for _ in 0..<5 { await mesh.advance(0.5) }
        let target = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq)
        let handle = try await mesh.borrower.exec(LeaseExecRequest(
            leaseID: lease.id, execID: UUID(), argv: ["make"], workdir: "/work", laneOpSeq: target))
        await mesh.link.heal()
        #expect(await mesh.drive(upTo: 8) { mesh.lease.serving.processes.count == 1 })
        #expect(await mesh.guestRead("shared.txt") == "x\n")
        // h3-sdk-fix-7 (class T): the waits above only record their failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        #expect(await handle.wait() == 0)
    }

    // MARK: - Back: the write-back fence

    @Test("A command that wrote nothing is not held; one whose write-back the owner has not applied is held until it does")
    func exitHeldForTheOwnersAppliedCursor() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })

        // Nothing written: no write-back to wait for.
        let quiet = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        #expect(await quiet.wait() == 0)

        // The lane is cut; the guest writes a build output and the command exits.
        let build = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 2 })
        await mesh.link.sever(F.borrowerID, F.grantorID)
        try await mesh.guestWrite("out/result.txt", "built\n")
        // h3-sdk-fix-7 (class T): the wait above (`== 2`) only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 2 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 2 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[1].finish(0)

        let released = LeaseFlag()
        let ownerHadItWhenReleased = LeaseBox<Bool>(false)
        let waiting = Task {
            let code = await build.wait()
            ownerHadItWhenReleased.set(mesh.ownerRead("out/result.txt") == "built\n")
            released.set(code)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(released.value == nil, "the exit waits: the owner has not applied the write-back")
        #expect(mesh.ownerRead("out/result.txt") == nil)
        let reverse = LaneSubject.lease(leaseID: lease.id)
        let fence = try #require(await mesh.grantorLanes.servedCursor(reverse)?.opSeq)
        #expect(fence >= 1)
        let appliedBefore = try #require(await mesh.ownerLanes.replica(reverse)?.cursor?.opSeq)
        #expect(appliedBefore < fence)

        // The lane returns. The owner applies through the fence and the exit follows it.
        await mesh.link.heal()
        #expect(await mesh.drive { released.value == 0 })
        #expect(ownerHadItWhenReleased.value, "the write-back was in the owner's worktree before the exit")
        #expect(mesh.ownerRead("out/result.txt") == "built\n")
        let appliedAfter = try #require(await mesh.ownerLanes.replica(reverse)?.cursor?.opSeq)
        #expect(appliedAfter >= fence)
        waiting.cancel()

        // No echo: the owner's session lane does not stream the applied file back as a new edit,
        // and the grantor's write-back lane does not carry what the forward lane applied.
        let ownerLane = await mesh.ownerLanes.servedCursor(mesh.sessionSubject)
        let reverseLane = await mesh.grantorLanes.servedCursor(reverse)
        for _ in 0..<6 { await mesh.advance(0.5) }
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject) == ownerLane)
        #expect(await mesh.grantorLanes.servedCursor(reverse) == reverseLane)
        #expect(await mesh.guestRead("out/result.txt") == "built\n")
    }

    @Test("An owner edit made after the exec started is not lost when the write-back lands")
    func ownerEditsSurviveWriteBack() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })
        let handle = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })

        // The guest writes one file; the owner (the agent or the user) edits another meanwhile.
        try await mesh.guestWrite("generated.txt", "g\n")
        try mesh.ownerWrite("notes.txt", "mine\n")
        for _ in 0..<5 { await mesh.advance(0.5) }
        // h3-sdk-fix-7 (class T): the wait before the writes only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        #expect(await mesh.drive { code.value == 0 })
        waiting.cancel()
        #expect(mesh.ownerRead("generated.txt") == "g\n")
        #expect(mesh.ownerRead("notes.txt") == "mine\n")
        #expect(await mesh.drive { await mesh.guestRead("notes.txt") == "mine\n" })
    }

    // MARK: - Grantor restart mid write-back

    @Test("A grantor that restarts with a write-back owed loses the lease: the held exit is never delivered, and the owner stops following")
    func grantorRestartMidWriteBack() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let events = mesh.borrower.events()
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })
        let handle = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })

        await mesh.link.sever(F.borrowerID, F.grantorID)
        try await mesh.guestWrite("out.txt", "never delivered\n")
        // h3-sdk-fix-7 (class T): the wait before the sever only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(code.value == nil, "held for a write-back the owner has not got")

        // The grantor node restarts: lease service, lane service and connection all go.
        let oldGrantor = try await mesh.lease.grantor()
        await mesh.lease.node.stopWorkspaceLeases()
        await mesh.grantorLanes.stop()
        let second = try await mesh.lease.reconnect()
        mesh.box.set(second)
        await mesh.client.disconnect()
        await mesh.link.heal()

        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorRestarted))
        #expect(await leaseEventually { code.value == -1 }, "the held exit is never delivered")
        waiting.cancel()
        #expect(await mesh.borrower.laneBorrows().isEmpty)
        #expect(mesh.stamps.grantorIDs(for: F.session).isEmpty)
        let newGrantor = try await mesh.lease.grantor()
        #expect(newGrantor.epoch != oldGrantor.epoch)
        #expect(await newGrantor.laneGrants().isEmpty)
        #expect(await mesh.grantorLanes.leaseWriteBackFence(lease.id) == nil)

        // The owner's follow of the write-back lane ends with the lease; nothing half-applied.
        #expect(await mesh.drive { await mesh.ownerLanes.replica(.lease(leaseID: lease.id)) == nil })
        #expect(mesh.ownerRead("out.txt") == nil)
        #expect(mesh.ownerRead("README.md") == "# leased\n")
    }

    // MARK: - The host's presence probe

    @Test("The host's probe source answers for a node with no resuscitation monitor")
    func hostProbeSourceAnswers() async throws {
        let script = LeaseProbeScript([.hostAbsent, .hostPresent, .unreachable("offline")])
        let mesh = try await LeaseTestMesh.make(presenceProbe: { await script.answer(for: $0) })
        defer { Task { await mesh.stop() } }
        #expect(await mesh.node.resuscitationMonitor == nil)
        #expect(await mesh.node.leaseGrantorPresence("desk-mac") == .hostAbsent)
        #expect(await mesh.node.leaseGrantorPresence("desk-mac") == .hostPresent)
        #expect(await mesh.node.leaseGrantorPresence("desk-mac") == .unreachable("offline"))
        #expect(await script.grantors == ["desk-mac", "desk-mac", "desk-mac"])
    }

    @Test("A borrower with no failover loses a silent grantor on the host's absent answer, not at the grace")
    func hostProbeLosesTheLeaseEarly() async throws {
        let script = LeaseProbeScript([.hostPresent, .hostAbsent])
        let mesh = try await LeaseTestMesh.make(presenceProbe: { await script.answer(for: $0) })
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let node = mesh.node
        let borrower = mesh.borrower(over: client, probe: { await node.leaseGrantorPresence($0) })
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)

        await grantor.stop()
        await mesh.advance(by: 15, armed: 1)
        #expect(await leaseEventually { await script.count == 1 })
        #expect(await borrower.heldLeases().map(\.id) == [lease.id], "present on the relay: kept")

        await mesh.advance(by: 15, armed: 1)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorUnreachable))
        #expect(await script.count == 2, "lost at 30 s on the answer, 90 s before the grace")
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        await borrower.stop()
    }

    @Test("A node with neither a monitor nor a probe source cannot ask")
    func noProbeCannotAsk() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        #expect(await mesh.node.leaseGrantorPresence("peer")
            == .unreachable("no resuscitation monitor or presence probe installed"))
    }
}

final class LeaseBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}
