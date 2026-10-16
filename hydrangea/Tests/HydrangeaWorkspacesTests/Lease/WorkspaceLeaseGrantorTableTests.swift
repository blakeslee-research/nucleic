import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("C5 grantor lease table on a virtual clock")
struct WorkspaceLeaseGrantorTableTests {
    typealias F = LeaseFixtures

    @Test("a re-sent offer is answered with the same grant; the lease id is the borrower's")
    func idempotentOffer() {
        var (table, grant) = F.grantorWithLease()
        #expect(grant.leaseID == F.id(1))
        #expect(grant.grantorEpoch == F.epoch)
        #expect(grant.hold.physicalName == "vm-7f3a")
        #expect(table.entry(F.id(1))?.localHold.id != F.id(1))
        let again = table.admit(F.offer(F.id(1)), from: F.borrower, now: F.at(1))
        #expect(again.decision == .regrant(grant))
        // Another borrower, another session or another generation reusing the id is refused.
        #expect(table.admit(F.offer(F.id(1)), from: "intruder", now: F.at(1)).decision
            == .refuse(.duplicateLease))
        #expect(table.admit(
            F.offer(F.id(1), session: F.otherSession), from: F.borrower, now: F.at(1)
        ).decision == .refuse(.duplicateLease))
    }

    @Test("the host class is never lent")
    func hostRefused() {
        var table = WorkspaceLeaseGrantorTable(grantorDeviceID: F.grantor, grantorEpoch: F.epoch)
        let admission = table.admit(
            F.offer(F.id(2), spec: F.spec(.host)), from: F.borrower, now: F.t0)
        #expect(admission.decision == .refuse(.unsupportedClass))
    }

    @Test("a newer owner generation fences older leases, kills their commands, keeps the guest warm")
    func fenceRevokes() throws {
        var (table, _) = F.grantorWithLease()
        #expect(table.admitExec(F.exec(F.id(1), F.id(10)), laneAppliedOpSeq: nil, now: F.at(1)) == .run)
        let revocations = table.observeOwnerGeneration(2, for: F.session, now: F.at(2))
        #expect(revocations.count == 1)
        let revocation = try #require(revocations.first)
        #expect(revocation.reason == .fenced)
        #expect(revocation.killExecs == [F.id(10)])
        #expect(!revocation.releasesLocal)
        #expect(revocation.end == WorkspaceLeaseEnd(leaseID: F.id(1), reason: .fenced))
        #expect(table.entry(F.id(1))?.state == .fenced(at: F.at(2), generation: 2))
        // A stamp seen again, or an older one, changes nothing.
        #expect(table.observeOwnerGeneration(2, for: F.session, now: F.at(3)).isEmpty)
        #expect(table.observeOwnerGeneration(1, for: F.session, now: F.at(3)).isEmpty)
        // The fenced lease takes no command and no longer heartbeats.
        #expect(table.admitExec(F.exec(F.id(1), F.id(11)), laneAppliedOpSeq: nil, now: F.at(3))
            == .ended(.fenced))
        #expect(table.heartbeat(for: F.borrower).leaseIDs.isEmpty)
        // An offer from the superseded owner is refused.
        #expect(table.admit(F.offer(F.id(3), generation: 1), from: F.borrower, now: F.at(4)).decision
            == .refuse(.fenced))
    }

    @Test("an offer at a newer generation fences the old owner's leases in the same step")
    func newerOfferFences() {
        var (table, _) = F.grantorWithLease()
        let admission = table.admit(F.offer(F.id(2), generation: 2), from: "standby", now: F.at(5))
        #expect(admission.decision == .acquire)
        #expect(admission.revocations.map(\.lease.id) == [F.id(1)])
    }

    @Test("leases without a generation are never fenced")
    func unfencedLease() {
        var (table, _) = F.grantorWithLease(generation: nil)
        #expect(table.observeOwnerGeneration(9, for: F.session, now: F.at(1)).isEmpty)
        #expect(table.entry(F.id(1))?.state == .active)
    }

    @Test("adoption at G+1 within the grace reuses the warm guest and retires the prior hold")
    func adoption() throws {
        var (table, _) = F.grantorWithLease()
        let priorHold = try #require(table.entry(F.id(1))?.localHold)
        _ = table.observeOwnerGeneration(2, for: F.session, now: F.at(10))
        let offer = F.offer(F.id(2), generation: 2, adopt: F.id(1))
        let admission = table.admit(offer, from: "standby", now: F.at(100))
        guard case .adopt(let prior) = admission.decision else {
            Issue.record("expected adopt, got \(admission.decision)")
            return
        }
        #expect(prior.id == F.id(1))
        let (grant, retired) = table.record(
            offer, from: "standby", local: F.localHold(for: offer, physicalName: "vm-7f3a"),
            architecture: "arm64", now: F.at(101))
        #expect(retired == priorHold)
        #expect(grant.hold.ownerGeneration == 2)
        #expect(grant.hold.physicalName == "vm-7f3a")
        #expect(table.entry(F.id(1)) == nil)
        #expect(table.endReason(F.id(1)) == .fenced)
        #expect(table.liveLeases(of: "standby").map(\.id) == [F.id(2)])
    }

    @Test("adoption after the grace is refused, and the fenced guest is reaped")
    func adoptionExpires() {
        var (table, _) = F.grantorWithLease()
        _ = table.observeOwnerGeneration(2, for: F.session, now: F.at(10))
        let tick = table.tick(now: F.at(130))
        #expect(tick.reaped.count == 1)
        #expect(table.entry(F.id(1)) == nil)
        let late = table.admit(
            F.offer(F.id(2), generation: 2, adopt: F.id(1)), from: "standby", now: F.at(131))
        #expect(late.decision == .refuse(.adoptionExpired))
    }

    @Test("a silent borrower orphans its leases, and a resume brings them back")
    func orphanThenResume() {
        var (table, _) = F.grantorWithLease()
        #expect(table.tick(now: F.at(14)).orphaned.isEmpty)
        let tick = table.tick(now: F.at(15))
        #expect(tick.orphaned == [F.id(1)])
        #expect(table.entry(F.id(1))?.state == .orphaned(since: F.at(15)))
        let resumed = table.resume(borrower: F.borrower, epoch: F.epoch, now: F.at(60))
        #expect(resumed)
        #expect(table.entry(F.id(1))?.state == .active)
        #expect(table.tick(now: F.at(200)).revocations.isEmpty)
    }

    @Test("an orphan past its grace is reaped and its commands killed")
    func orphanReaped() throws {
        var (table, _) = F.grantorWithLease()
        _ = table.admitExec(F.exec(F.id(1), F.id(10)), laneAppliedOpSeq: nil, now: F.t0)
        _ = table.tick(now: F.at(15))
        #expect(table.tick(now: F.at(134)).revocations.isEmpty)
        let revocation = try #require(table.tick(now: F.at(135)).revocations.first)
        #expect(revocation.reason == .orphaned)
        #expect(revocation.killExecs == [F.id(10)])
        #expect(revocation.releasesLocal)
        #expect(table.admitExec(F.exec(F.id(1), F.id(11)), laneAppliedOpSeq: nil, now: F.at(136))
            == .ended(.orphaned))
    }

    @Test("a resume naming another epoch is refused, and the reaper finds old-epoch leases")
    func epochMismatch() {
        var (table, grant) = F.grantorWithLease()
        let resumed = table.resume(borrower: F.borrower, epoch: "boot-0", now: F.at(1))
        #expect(!resumed)
        let old = try! MeshWorkspaceLease(grant: grant)
        let restarted = MeshWorkspaceLease(
            local: old.local, grantorDeviceID: old.grantorDeviceID,
            borrowerDeviceID: old.borrowerDeviceID, grantorEpoch: "boot-0",
            architecture: old.architecture, grantedAt: old.grantedAt)
        #expect(WorkspaceLeaseGrantorTable.staleLeases([old, restarted], currentEpoch: F.epoch)
            == [restarted])
    }

    @Test("a command waits for the lane cursor, bounded by the barrier")
    func execBarrier() {
        var (table, _) = F.grantorWithLease()
        #expect(table.admitExec(F.exec(F.id(1), F.id(10), laneOpSeq: 7), laneAppliedOpSeq: 7, now: F.t0)
            == .run)
        #expect(table.admitExec(F.exec(F.id(1), F.id(11), laneOpSeq: 9), laneAppliedOpSeq: 7, now: F.t0)
            == .waitForLane(opSeq: 9, deadline: F.at(5)))
        #expect(table.admitExec(F.exec(F.id(1), F.id(12), laneOpSeq: 12), laneAppliedOpSeq: 7, now: F.t0)
            == .waitForLane(opSeq: 12, deadline: F.at(5)))
        #expect(table.laneApplied(through: 10, session: F.session, now: F.at(1)).map(\.execID)
            == [F.id(11)])
        #expect(table.tick(now: F.at(4)).released.isEmpty)
        #expect(table.tick(now: F.at(5)).released.map(\.execID) == [F.id(12)])
        #expect(table.entry(F.id(1))?.running == [F.id(10), F.id(11), F.id(12)])
        // A re-sent request is recognized.
        #expect(table.admitExec(F.exec(F.id(1), F.id(11)), laneAppliedOpSeq: nil, now: F.at(6))
            == .duplicate)
        #expect(table.admitExec(F.exec(F.id(9), F.id(13)), laneAppliedOpSeq: nil, now: F.at(6))
            == .unknownLease)
    }

    @Test("local demand reclaims only idle leases, and a departure waits for the exec boundary")
    func capacityAndDeparture() throws {
        var (table, _) = F.grantorWithLease()
        _ = table.admitExec(F.exec(F.id(1), F.id(10)), laneAppliedOpSeq: nil, now: F.t0)
        #expect(table.revoke(F.id(1), reason: .capacityReclaimed, now: F.at(1)) == nil)
        #expect(table.revoke(F.id(1), reason: .departing, now: F.at(1)) == nil)
        #expect(table.admitExec(F.exec(F.id(1), F.id(11)), laneAppliedOpSeq: nil, now: F.at(2))
            == .ended(.departing))
        let finished = table.execFinished(leaseID: F.id(1), execID: F.id(10), now: F.at(3))
        let revocation = try #require(finished)
        #expect(revocation.reason == .departing)
        #expect(revocation.killExecs.isEmpty)

        var (idle, _) = F.grantorWithLease(F.id(2))
        let idleRevocation = idle.revoke(F.id(2), reason: .capacityReclaimed, now: F.at(1))
        let reclaimed = try #require(idleRevocation)
        #expect(reclaimed.reason == .capacityReclaimed)
        #expect(reclaimed.releasesLocal)
    }

    @Test("release is idempotent and leaves a tombstone a late re-offer cannot revive")
    func releaseIdempotent() throws {
        var (table, _) = F.grantorWithLease()
        let release = table.release(F.id(1), now: F.at(1))
        let released = try #require(release)
        #expect(released.reason == .released)
        #expect(released.releasesLocal)
        #expect(table.release(F.id(1), now: F.at(2)) == nil)
        #expect(table.admit(F.offer(F.id(1)), from: F.borrower, now: F.at(3)).decision
            == .refuse(.duplicateLease))
        #expect(table.admitExec(F.exec(F.id(1), F.id(10)), laneAppliedOpSeq: nil, now: F.at(3))
            == .ended(.released))
    }

    @Test("an idle channel owes a heartbeat every interval, and traffic defers it")
    func heartbeats() {
        var (table, _) = F.grantorWithLease()
        let first = table.tick(now: F.at(0))
        #expect(first.heartbeats[F.borrower] == LeaseHeartbeat(grantorEpoch: F.epoch, leaseIDs: [F.id(1)]))
        #expect(table.tick(now: F.at(4)).heartbeats.isEmpty)
        table.noteSent(to: F.borrower, now: F.at(4))
        table.heard(from: F.borrower, now: F.at(4))
        #expect(table.tick(now: F.at(8)).heartbeats.isEmpty)
        #expect(table.tick(now: F.at(9)).heartbeats[F.borrower] != nil)
        #expect(table.nextDeadline(after: F.at(9)) == F.at(14))
    }
}
