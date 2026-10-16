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

    @Test("a grant answers the pending offer; a re-grant changes nothing")
    func grant() {
        var (table, lease) = borrowerWithLease()
        #expect(table.pending.isEmpty)
        #expect(table.leases(from: F.grantor) == [lease])
        #expect(table.grantorEpochs[F.grantor] == F.epoch)
        #expect(table.grantorIDs(for: F.session) == [F.grantor])
        #expect(table.receive(.grant(lease.grant), from: F.grantor, now: F.at(1)).isEmpty)
    }

    @Test("a refusal sends the borrower to its next candidate")
    func refusal() {
        var table = WorkspaceLeaseBorrowerTable(borrowerDeviceID: F.borrower)
        table.offered(F.offer(F.id(2)), to: F.grantor, now: F.t0)
        let effects = table.receive(
            .refused(WorkspaceLeaseRefused(leaseID: F.id(2), reason: .capacity)), from: F.grantor,
            now: F.at(1))
        #expect(effects == [.refused(leaseID: F.id(2), grantorDeviceID: F.grantor, reason: .capacity)])
        #expect(table.pending.isEmpty)
    }

    @Test("a revoke loses the lease and fails its in-flight commands")
    func revoke() {
        var (table, lease) = borrowerWithLease()
        let sent = table.execSent(F.exec(F.id(1), F.id(10)))
        #expect(sent)
        let effects = table.receive(
            .revoked(WorkspaceLeaseEnd(leaseID: F.id(1), reason: .fenced)), from: F.grantor,
            now: F.at(1))
        #expect(effects == [.lost(lease, .revoked(.fenced), inFlight: [F.id(10)])])
        let sentAfterLoss = table.execSent(F.exec(F.id(1), F.id(11)))
        #expect(!sentAfterLoss)
        #expect(table.grantorIDs(for: F.session).isEmpty)
    }

    @Test("a changed grantor epoch loses every lease it granted")
    func epochChange() {
        var (table, lease) = borrowerWithLease()
        let effects = table.receive(
            .heartbeat(LeaseHeartbeat(grantorEpoch: "boot-2", leaseIDs: [])), from: F.grantor,
            now: F.at(5))
        #expect(effects == [.lost(lease, .grantorRestarted, inFlight: [])])
        #expect(table.grantorEpochs[F.grantor] == "boot-2")
        // A reopened channel on the same epoch is not a restart.
        #expect(table.channelEpoch("boot-2", from: F.grantor, now: F.at(6)).isEmpty)
    }

    @Test("a heartbeat that no longer lists a lease means its revoke was missed")
    func forgotten() {
        var (table, lease) = borrowerWithLease()
        #expect(table.receive(
            .heartbeat(LeaseHeartbeat(grantorEpoch: F.epoch, leaseIDs: [F.id(1)])),
            from: F.grantor, now: F.at(5)).isEmpty)
        #expect(table.receive(
            .heartbeat(LeaseHeartbeat(grantorEpoch: F.epoch, leaseIDs: [])), from: F.grantor,
            now: F.at(10)) == [.lost(lease, .forgotten, inFlight: [])])
    }

    @Test("a silent grantor is suspected once, then lost when the probe confirms it")
    func silence() {
        var (table, lease) = borrowerWithLease()
        #expect(table.nextDeadline() == F.at(15))
        #expect(table.tick(now: F.at(14)).isEmpty)
        #expect(table.tick(now: F.at(15)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.tick(now: F.at(20)).isEmpty)
        // A frame clears the suspicion (a Wi-Fi blip).
        table.heard(from: F.grantor, now: F.at(21))
        #expect(table.tick(now: F.at(36)) == [.suspect(grantorDeviceID: F.grantor)])
        #expect(table.confirmLost(grantor: F.grantor, now: F.at(40))
            == [.lost(lease, .grantorUnreachable, inFlight: [])])
        #expect(table.tick(now: F.at(100)).isEmpty)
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

    @Test("output and trace are passed on only for what this borrower runs and owns")
    func outputAndTrace() {
        var (table, _) = borrowerWithLease(generation: 2)
        let header = LeaseExecOutputHeader(
            leaseID: F.id(1), execID: F.id(10), stream: .stdout, offset: 0)
        #expect(table.receive(.output(header), from: F.grantor, now: F.at(1)).isEmpty)
        _ = table.execSent(F.exec(F.id(1), F.id(10)))
        #expect(table.receive(.output(header), from: F.grantor, now: F.at(1)) == [.output(header)])
        let mine = LeaseTraceBatch(leaseID: F.id(1), ownerGeneration: 2, events: [])
        let stale = LeaseTraceBatch(leaseID: F.id(1), ownerGeneration: 1, events: [])
        #expect(table.receive(.trace(mine), from: F.grantor, now: F.at(2)) == [.trace(mine)])
        #expect(table.receive(.trace(stale), from: F.grantor, now: F.at(2)).isEmpty)
        #expect(table.receive(.unknown(type: "streamOpen", raw: .object([:])), from: F.grantor,
            now: F.at(2)).isEmpty)
    }

    @Test("release is idempotent and yields the input to send")
    func release() {
        var (table, _) = borrowerWithLease()
        #expect(table.release(F.id(1)) == .release(WorkspaceLeaseRelease(leaseID: F.id(1))))
        #expect(table.release(F.id(1)) == nil)
        #expect(WorkspaceLeaseBorrowerTable.keepalive() == .ack(LeaseChannelAck()))
    }
}
