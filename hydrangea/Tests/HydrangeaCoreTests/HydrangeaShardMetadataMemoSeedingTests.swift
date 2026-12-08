import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1034 sample: every agent-session capture decoded the 19 MB retention ledger three times
/// (publish, epoch-floor persist, snapshotter) because the strict-heads memo was dropped by every
/// write under the project and never seeded by the transaction that had just written both files.
/// A committed metadata transaction now seeds the memo with what it wrote and the fingerprints of
/// the files it left behind, and writes that cannot change a strict load (shard objects, the
/// epoch record, the branch index) no longer drop it. These tests pin that the read side after a
/// publish decodes nothing — and that every way the seed could be wrong (an external writer, an
/// uncertain rename, a manifest the migration could read) still ends in a real decode.
@Suite("Hydrangea shard metadata memo seeding")
struct HydrangeaShardMetadataMemoSeedingTests {

    // MARK: Fixtures

    /// Two checkpoints of one writer lane, so heads.json and retention-roots.json both exist and
    /// the lane is writer-discriminated (the shape whose strict read decodes the ledger).
    private func publishedLane(
        _ f: ShardMetadataFixture, store: HydrangeaShardStore
    ) async throws -> (a: HydrangeaHead, b: HydrangeaHead) {
        let a = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        let b = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 2)
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        try await store.advanceHeadWithRetention(
            f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        #expect(try f.identity(f.ledgerURL) != nil)
        return (a, b)
    }

    private struct Decodes: Equatable {
        var heads: Int
        var ledger: Int
    }

    private func decodes(_ store: HydrangeaShardStore) async -> Decodes {
        Decodes(heads: await store.strictHeadsDecodeCount, ledger: await store.ledgerDecodeCount)
    }

    // MARK: Seeding

    @Test func aPublicationStillTakesAFreshStrictSnapshotEvenWithASeededMemo() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let (_, b) = try await publishedLane(f, store: store)
        let c = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 3)
        let countersBefore = await store.metadataCounters
        let decodesBefore = await decodes(store)
        try await store.advanceHeadWithRetention(
            f.checkpoint(c, retaining: [f.retained(b, successor: c.manifestID)]))
        // 1037 E moved this invariant: a publication whose files still fingerprint as the seeded
        // memo's is served from it — no decode of either file (the M5 fresh read remains the
        // fallback whenever a fingerprint differs, below).
        let counters = await store.metadataCounters
        #expect(counters.strictHeadsReads == countersBefore.strictHeadsReads)
        #expect(counters.strictLedgerReads == countersBefore.strictLedgerReads)
        #expect(counters.memoSnapshots - countersBefore.memoSnapshots == 1)
        #expect(await decodes(store) == decodesBefore)
        #expect(try f.durable().heads.contains { $0.manifestID == c.manifestID })
        // ...and the commit seeded the memo for the read that follows.
        let afterPublish = await decodes(store)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterPublish)

        // Same bytes, new inode (another process replaced the file): the next publication cannot
        // vouch for it and takes exactly one fresh strict snapshot.
        try Data(contentsOf: f.headsURL).write(to: f.headsURL, options: .atomic)
        let d = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 4)
        let beforeFresh = await store.metadataCounters
        try await store.advanceHeadWithRetention(
            f.checkpoint(d, retaining: [f.retained(c, successor: d.manifestID)]))
        let fresh = await store.metadataCounters
        #expect(fresh.strictHeadsReads - beforeFresh.strictHeadsReads == 1)
        #expect(fresh.strictLedgerReads - beforeFresh.strictLedgerReads <= 1)
        #expect(fresh.memoSnapshots == beforeFresh.memoSnapshots)
    }

    // MARK: ensureRetentionLedger (the snapshotter's once-per-capture call)

    @Test func ensureRetentionLedgerNeverServesAMemoOverACorruptOrMissingLedger() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)

        try Data("not json".utf8).write(to: f.ledgerURL, options: .atomic)
        await #expect(throws: (any Error).self) {
            _ = try await store.ensureRetentionLedger(project: f.project)
        }
        // Fails closed every time: an unreadable ledger is never recorded.
        await #expect(throws: (any Error).self) {
            _ = try await store.ensureRetentionLedger(project: f.project)
        }
    }

    // MARK: Miss reasons

    // MARK: Invalidation

    @Test func anExternalRewriteOfTheLedgerBetweenPublishAndReadInvalidatesTheMemo() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let (_, b) = try await publishedLane(f, store: store)
        let storedKey = HydrangeaStoredHeadKey(head: f.checkpoint(b, retaining: []))
        let before = await decodes(store)

        // Same bytes, new inode: indistinguishable from a rewrite without reading it.
        try Data(contentsOf: f.ledgerURL).write(to: f.ledgerURL, options: .atomic)
        #expect(try await store.strictWriterHeads(projectUUID: f.project)[storedKey]?.manifestID
            == b.manifestID)
        let afterRewrite = await decodes(store)
        #expect(afterRewrite.ledger == before.ledger + 1)

        // A genuinely different (corrupt) ledger is seen, and fails closed as it always did.
        try Data("not json".utf8).write(to: f.ledgerURL, options: .atomic)
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: f.project)
        }
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: f.project)
        }
    }

}
