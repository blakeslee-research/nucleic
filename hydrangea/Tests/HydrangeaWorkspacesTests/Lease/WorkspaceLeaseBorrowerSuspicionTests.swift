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

    @Test("the knobs default to 50 ms, 64 KiB and a 120 s grace, and clamp")
    func knobs() {
        let configuration = WorkspaceLeaseConfiguration.default
        #expect(configuration.ackBatchInterval == 0.05)
        #expect(configuration.ackBatchBytes == 64 * 1024)
        #expect(configuration.grantorSuspectGrace == 120)
        // The 5 s keepalive and the 15 s silence are unchanged.
        #expect(configuration.heartbeatInterval == 5)
        #expect(configuration.grantorSilence == 15)
        let clamped = WorkspaceLeaseConfiguration(
            grantorSuspectGrace: -1, ackBatchInterval: -1, ackBatchBytes: 0)
        #expect(clamped.grantorSuspectGrace == 0)
        #expect(clamped.ackBatchInterval == 0)
        #expect(clamped.ackBatchBytes == 1)
    }

    @Test("a probe that does not confirm leaves the grantor suspected, asked again each window")
    func inconclusiveProbeKeepsTheSuspicion() {
        var (table, lease) = borrowerWithLease()
        #expect(table.suspectedGrantors.isEmpty)
        #expect(table.tick(now: F.at(15)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.suspectedGrantors == [F.grantor])
        // The client's probe said present or unreachable: it just does not call confirmLost.
        #expect(table.tick(now: F.at(29)).isEmpty)
        #expect(table.nextDeadline() == F.at(30))
        #expect(table.tick(now: F.at(30)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.tick(now: F.at(44)).isEmpty)
        #expect(table.tick(now: F.at(45)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.leases(from: F.grantor) == [lease])
        // Absent at the next probe: lost at once.
        #expect(table.confirmLost(grantor: F.grantor, now: F.at(46))
            == [.lost(lease, .grantorUnreachable, inFlight: [])])
        #expect(table.suspectedGrantors.isEmpty)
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

    @Test("a frame from the grantor clears the suspicion and restarts the silence window")
    func hearingClearsIt() {
        var (table, lease) = borrowerWithLease(
            configuration: WorkspaceLeaseConfiguration(grantorSuspectGrace: 30))
        #expect(table.tick(now: F.at(15)) == [.suspect(grantorDeviceID: F.grantor)])
        table.heard(from: F.grantor, now: F.at(20))
        #expect(table.suspectedGrantors.isEmpty)
        #expect(table.tick(now: F.at(34)).isEmpty)
        #expect(table.tick(now: F.at(35)) == [.suspect(grantorDeviceID: F.grantor)])
        // Past the grace measured from this new suspicion, not the old one.
        #expect(table.tick(now: F.at(50)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.tick(now: F.at(65)) == [.lost(lease, .grantorUnreachable, inFlight: [])])
    }

    @Test("a zero silence window re-asks no faster than once a second")
    func reprobeIsBounded() {
        var (table, _) = borrowerWithLease(
            configuration: WorkspaceLeaseConfiguration(grantorSilence: 0, grantorSuspectGrace: 10))
        #expect(table.tick(now: F.at(0)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.tick(now: F.at(0.5)).isEmpty)
        #expect(table.nextDeadline() == F.at(1))
        #expect(table.tick(now: F.at(1)) == [.suspect(grantorDeviceID: F.grantor)])
    }
}
