import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 P4: a silent grantor stays suspected until its relay presence probe reports it absent or
/// `grantorSuspectGrace` runs out, and the ack batching knobs (hydrangea/docs/
/// HYDRANGEA_LEASES_C5_PLAN.md §8.7).
@Suite("C5 P4 borrower suspicion and the ack batching knobs")
struct WorkspaceLeaseBorrowerSuspicionTests {
    typealias F = LeaseFixtures

    private func borrowerWithLease(
        configuration: WorkspaceLeaseConfiguration = .default
    ) -> (WorkspaceLeaseBorrowerTable, MeshWorkspaceLease) {
        let (_, grant) = F.grantorWithLease(F.id(1), generation: 1)
        var table = WorkspaceLeaseBorrowerTable(
            borrowerDeviceID: F.borrower, configuration: configuration)
        table.offered(F.offer(F.id(1), generation: 1), to: F.grantor, now: F.t0)
        let lease = try! MeshWorkspaceLease(grant: grant)
        #expect(table.receive(.grant(grant), from: F.grantor, now: F.t0) == [.granted(lease)])
        return (table, lease)
    }

    @Test("the grace ends a suspicion no probe confirmed, with the leases and offers")
    func graceEndsTheSuspicion() {
        var (table, lease) = borrowerWithLease()
        table.offered(F.offer(F.id(2), generation: 1), to: F.grantor, now: F.at(1))
        #expect(table.tick(now: F.at(15)) == [.suspect(grantorDeviceID: F.grantor)])
        // Suspected at 15; the grace runs 120 s from there.
        #expect(table.nextDeadline() == F.at(30))
        var lastSuspect = 15.0
        for second in stride(from: 30.0, through: 120.0, by: 15) {
            #expect(table.tick(now: F.at(second)) == [.suspect(grantorDeviceID: F.grantor)])
            lastSuspect = second
        }
        #expect(lastSuspect == 120)
        #expect(table.tick(now: F.at(134)).isEmpty)
        #expect(table.nextDeadline() == F.at(135))
        #expect(table.tick(now: F.at(135)) == [.lost(lease, .grantorUnreachable, inFlight: [])])
        #expect(table.suspectedGrantors.isEmpty)
        #expect(table.pending.isEmpty)
        #expect(table.grantorIDs(for: F.session).isEmpty)
        #expect(table.tick(now: F.at(300)).isEmpty)
    }

}
