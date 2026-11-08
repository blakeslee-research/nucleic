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

    @Test func aPublishFollowedByStrictReadsDecodesNeitherFile() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let (_, b) = try await publishedLane(f, store: store)
        let storedKey = HydrangeaStoredHeadKey(head: f.checkpoint(b, retaining: []))
        let before = await decodes(store)

        let first = try await store.strictWriterHeads(projectUUID: f.project)
        let second = try await store.strictWriterHeads(projectUUID: f.project)
        _ = try await store.strictHeads(projectUUID: f.project)
        #expect(first == second)
        #expect(first[storedKey]?.manifestID == b.manifestID)
        #expect(await decodes(store) == before)
        // And what the memo serves is what is durable.
        #expect(Set(first.values) == (try f.durable().heads))
    }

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
        // Mutation authority (M5): the transaction's snapshot reads both files, memo or not.
        let counters = await store.metadataCounters
        #expect(counters.strictHeadsReads - countersBefore.strictHeadsReads == 1)
        #expect(counters.strictLedgerReads - countersBefore.strictLedgerReads == 1)
        #expect((await decodes(store)).ledger - decodesBefore.ledger == 1)
        // ...and the commit seeded the memo for the read that follows.
        let afterPublish = await decodes(store)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterPublish)
    }

    @Test func epochFloorAndSnapshotterStyleReadsAfterAPublishDecodeNoLedger() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let (_, b) = try await publishedLane(f, store: store)
        let storedKey = HydrangeaStoredHeadKey(head: f.checkpoint(b, retaining: []))
        let before = await decodes(store)

        // persistProjectWriterEpochFloor: read the heads, then raise the writer's epoch record.
        let heads = try await store.strictWriterHeads(projectUUID: f.project)
        let published = heads.values.map(\.ownerGeneration).max() ?? 1
        _ = try await store.ensureWriterEpoch(
            projectUUID: f.project, writerDeviceID: "host-A", atLeast: published,
            updatedAtMs: 1_752_000_000_000)
        // The next capture's snapshotter lane read, and the branch index the producer replaces.
        try await store.replaceHistoryBranchIndex(
            HydrangeaHistoryBranchIndex(writers: []), projectUUID: f.project)
        #expect(try await store.strictWriterHeads(projectUUID: f.project)[storedKey]?.manifestID
            == b.manifestID)
        #expect(await decodes(store) == before)
        // The same sequence through the ledger entry point the snapshotter uses first: only that
        // call reads the ledger; the strict heads that follow it still do not.
        _ = try await store.ensureRetentionLedger(project: f.project)
        let afterEnsure = await decodes(store)
        #expect(afterEnsure.heads == before.heads)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterEnsure)
    }

    @Test func aShardObjectPutKeepsTheMemoButAManifestPutDropsIt() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        let sealed = try f.crypto.seal(Data("an object the metadata load never reads".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == before)

        // A manifest is the migration's input: its arrival cannot be seen in either fingerprint.
        _ = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let afterMiss = await decodes(store)
        #expect(afterMiss.heads == before.heads + 1)
        #expect(afterMiss.ledger == before.ledger + 1)
        // The miss re-recorded the memo.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterMiss)
    }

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

    @Test func anExternalRewriteOfHeadsBetweenPublishAndReadInvalidatesTheMemo() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        try Data("[]".utf8).write(to: f.headsURL, options: .atomic)
        #expect(try await store.strictWriterHeads(projectUUID: f.project).isEmpty)
        #expect((await decodes(store)).heads == before.heads + 1)
    }

    @Test func aWriterThatReplacesHeadsRightAfterOurRenameIsNotMistakenForOurs() async throws {
        let f = try ShardMetadataFixture()
        let interferer = ReplaceAfterWrite()
        let store = f.store(writeHeads: { try interferer.write($0, to: $1) })
        let a = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        interferer.arm()
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        let before = await decodes(store)

        // The file is not the bytes the transaction wrote, so nothing was seeded: the read decodes
        // and answers with what is actually on disk.
        #expect(try await store.strictWriterHeads(projectUUID: f.project).isEmpty)
        #expect((await decodes(store)).heads == before.heads + 1)
    }

    @Test func anUncertainRenameSeedsNothingSoTheNextReadDecodes() async throws {
        let f = try ShardMetadataFixture()
        let uncertain = UncertainRename()
        let store = f.store(writeHeads: { try uncertain.write($0, to: $1) })
        let a = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        let b = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 2)
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        // Seeded by the clean publish above.
        let seeded = await decodes(store)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == seeded)

        uncertain.arm()
        do {
            try await store.advanceHeadWithRetention(
                f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
            Issue.record("the uncertain rename must surface as a failed publish")
        } catch let failure as HydrangeaDurableFileWriter.Failure {
            #expect(failure.outcome == .publishedDurabilityUncertain)
        }
        // The rename landed, but the store cannot know that: no seed, so the read decodes and
        // reports what is durable.
        let afterFailure = await decodes(store)
        let heads = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(heads.values.contains { $0.manifestID == b.manifestID })
        #expect((await decodes(store)).heads == afterFailure.heads + 1)
        // That read re-recorded the memo.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect((await decodes(store)).heads == afterFailure.heads + 1)
    }
}

/// A heads write that lands, and then — once, when armed — is replaced by another process with
/// different bytes before the store looks at the file again.
private final class ReplaceAfterWrite: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false

    func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    func write(_ data: Data, to url: URL) throws {
        try HydrangeaDurableFileWriter.write(data, to: url)
        lock.lock()
        let fire = armed
        armed = false
        lock.unlock()
        if fire { try Data("[]".utf8).write(to: url, options: .atomic) }
    }
}

/// A heads write whose rename succeeds but whose directory sync fails — exactly
/// `publishedDurabilityUncertain` — once, when armed.
private final class UncertainRename: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false

    func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        let fire = armed
        armed = false
        lock.unlock()
        guard fire else {
            try HydrangeaDurableFileWriter.write(data, to: url)
            return
        }
        var io = HydrangeaDurableFileWriter.IO.system
        io.syncDirectory = { _ in .fail(EIO) }
        try HydrangeaDurableFileWriter.write(data, to: url, io: io)
    }
}
