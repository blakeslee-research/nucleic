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

    @Test func aLargeBatchDoesWholeFileWorkOncePerBoundedTransaction() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let bound = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
        let count = bound * 3 + 7
        let ops = (0..<count).map { HydrangeaHeadPublication.advance(head("s\($0)", project: f.project)) }

        let before = await store.metadataCounters
        let results = await store.publishHeads(ops)
        let after = await store.metadataCounters

        #expect(results.allSatisfy { $0.isPublished })
        let transactions = after.transactions - before.transactions
        #expect(transactions == (count + bound - 1) / bound)
        // One strict snapshot of each file per transaction, not one per publication...
        #expect(after.strictHeadsReads - before.strictHeadsReads <= transactions)
        #expect(after.strictLedgerReads - before.strictLedgerReads <= transactions)
        // ...and at most one encode of each file per transaction.
        #expect(after.headsEncodes - before.headsEncodes <= transactions)
        #expect(after.ledgerEncodes - before.ledgerEncodes <= transactions)
        #expect(try await store.strictWriterHeads(projectUUID: f.project).count == count)
    }

    @Test func aBatchOfRepeatsDoesNoEncodeOrWriteAtAll() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let ops = (0..<20).map { HydrangeaHeadPublication.advance(head("s\($0)", project: f.project)) }
        #expect(await store.publishHeads(ops).allSatisfy { $0.isPublished })

        let identity = try f.metadataIdentity()
        let before = await store.metadataCounters
        let again = await store.publishHeads(ops)
        let after = await store.metadataCounters

        // Each repeat is validated and refused as stale (see the publication tests); none of that
        // may touch the files.
        #expect(again.allSatisfy { if case .rejected(HydrangeaStoreError.staleHead) = $0 { true } else { false } })
        #expect(after.headsEncodes == before.headsEncodes)
        #expect(after.ledgerEncodes == before.ledgerEncodes)
        #expect(after.headsBytesWritten == before.headsBytesWritten)
        #expect(after.ledgerBytesWritten == before.ledgerBytesWritten)
        #expect(try f.metadataIdentity() == identity)
    }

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

    @Test func aTransactionWhoseResultEqualsItsSnapshotPlansNoWrite() throws {
        let project = UUID()
        let ledger = HydrangeaRetentionLedger()
        var tx = HydrangeaShardMetadataTransaction(
            projectUUID: project, projectKey: nil, heads: [:], ledger: .present(ledger))
        #expect(try tx.writePlan().isNoOp)

        let published = head("a", project: project)
        tx.setHead(published, for: HydrangeaStoredHeadKey(head: published))
        let plan = try tx.writePlan()
        #expect(plan.writesHeads)
        #expect(plan.ledgerToWrite == nil)
        #expect(plan.committedLedger == ledger)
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
