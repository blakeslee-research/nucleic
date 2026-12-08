import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Incident S4 / M5: what a metadata publication holds in memory and how often it reads, decodes
/// and encodes the whole of a project's `heads.json` and `retention-roots.json`. The files for the
/// incident's project decode to tens of megabytes, so the guard is on *counts of whole-file work*
/// and on the bounded size of a batch's working set, not on wall time.
@Suite("Hydrangea shard store metadata memory")
struct HydrangeaShardStoreMemoryTests {

    private struct Unreadable: Error {}

    private func head(_ session: String, project: UUID, seq: UInt64 = 1) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: project, stream: .nativeTranscript, sessionID: session),
            manifestID: "m-\(session)-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }

    // MARK: - Whole-file work is per transaction, never per publication

    // MARK: - The transaction value is a bounded working copy

    @Test func rollbackRestoresExactlyWhatOnePublicationTouched() {
        let project = UUID()
        let keep = head("keep", project: project)
        let keepKey = HydrangeaStoredHeadKey(head: keep)
        var tx = HydrangeaShardMetadataTransaction(
            projectUUID: project, projectKey: nil, heads: [keepKey: keep], ledger: .absent)

        let rejected = head("rejected", project: project)
        let rejectedKey = HydrangeaStoredHeadKey(head: rejected)
        let mark = tx.mark(touching: [rejectedKey, keepKey])
        tx.setHead(rejected, for: rejectedKey)
        tx.setHead(head("keep", project: project, seq: 2), for: keepKey)
        tx.rollback(to: mark)

        #expect(tx.heads == [keepKey: keep])
        #expect(tx.publicationCount == 1)
        // A fully rolled-back transaction has nothing to write.
        #expect(tx.heads == tx.baseHeads)
        #expect((try? tx.writePlan())?.isNoOp == true)
    }

    @Test func aWriteNeverOverwritesALedgerTheSnapshotCouldNotRead() {
        let project = UUID()
        var folded = HydrangeaShardMetadataTransaction(
            projectUUID: project, projectKey: nil, heads: [:], ledger: .unreadable(Unreadable()))
        // A publication folded a root into a ledger the snapshot could not read: no write.
        folded.ledger = .present(HydrangeaRetentionLedger())
        #expect(throws: Unreadable.self) { try folded.writePlan() }
    }
}
