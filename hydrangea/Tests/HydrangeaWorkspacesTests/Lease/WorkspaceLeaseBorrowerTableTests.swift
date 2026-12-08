import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("C5 borrower lease table on a virtual clock")
struct WorkspaceLeaseBorrowerTableTests {
    typealias F = LeaseFixtures

    /// A borrower holding the lease the fixture grantor granted.
    private func borrowerWithLease(
        _ leaseID: UUID = LeaseFixtures.id(1), generation: UInt64? = 1
    ) -> (WorkspaceLeaseBorrowerTable, MeshWorkspaceLease) {
        let (_, grant) = F.grantorWithLease(leaseID, generation: generation)
        var table = WorkspaceLeaseBorrowerTable(borrowerDeviceID: F.borrower)
        table.offered(F.offer(leaseID, generation: generation), to: F.grantor, now: F.t0)
        let effects = table.receive(.grant(grant), from: F.grantor, now: F.t0)
        let lease = try! MeshWorkspaceLease(grant: grant)
        #expect(effects == [.granted(lease)])
        return (table, lease)
    }

    @Test("an exit waits for its write-back, or is reported pending after the wait")
    func writeBackFence() {
        var (table, _) = borrowerWithLease()
        _ = table.execSent(F.exec(F.id(1), F.id(10)))
        _ = table.execSent(F.exec(F.id(1), F.id(11)))
        _ = table.execSent(F.exec(F.id(1), F.id(12)))
        let landed = LeaseExecExit(
            leaseID: F.id(1), execID: F.id(10), exitCode: 0, stdoutLength: 3, stderrLength: 0,
            writeBackOpSeq: 5)
        #expect(table.receive(.exit(landed), from: F.grantor, now: F.at(1)).isEmpty)
        #expect(table.writeBackApplied(leaseID: F.id(1), through: 4, now: F.at(2)).isEmpty)
        #expect(table.writeBackApplied(leaseID: F.id(1), through: 5, now: F.at(3)) == [.exit(landed)])
        // Already applied: delivered at once.
        let early = LeaseExecExit(
            leaseID: F.id(1), execID: F.id(11), exitCode: 0, stdoutLength: 0, stderrLength: 0,
            writeBackOpSeq: 5)
        #expect(table.receive(.exit(early), from: F.grantor, now: F.at(4)) == [.exit(early)])
        // Never lands: pending after 30 s.
        let stuck = LeaseExecExit(
            leaseID: F.id(1), execID: F.id(12), exitCode: 2, stdoutLength: 0, stderrLength: 9,
            writeBackOpSeq: 9)
        #expect(table.receive(.exit(stuck), from: F.grantor, now: F.at(5)).isEmpty)
        table.heard(from: F.grantor, now: F.at(34))
        #expect(table.tick(now: F.at(34)).isEmpty)
        #expect(table.tick(now: F.at(35)) == [.exit(LeaseExecExit(
            leaseID: F.id(1), execID: F.id(12), exitCode: 2, stdoutLength: 0, stderrLength: 9,
            writeBackOpSeq: 9, writeBackPending: true))])
    }

}
