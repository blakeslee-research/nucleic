import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("C5 grantor lease table on a virtual clock")
struct WorkspaceLeaseGrantorTableTests {
    typealias F = LeaseFixtures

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

}
