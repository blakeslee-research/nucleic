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
        // The same sequence through the ledger entry point the snapshotter uses first: it no
        // longer decodes the ledger either (the publish seeded the memo with it), and the strict
        // heads that follow it still do not.
        _ = try await store.ensureRetentionLedger(project: f.project)
        let afterEnsure = await decodes(store)
        #expect(afterEnsure == before)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterEnsure)
    }

    // MARK: ensureRetentionLedger (the snapshotter's once-per-capture call)

    @Test func ensureRetentionLedgerAfterAPublishDecodesNothingAndReturnsTheDurableLedger() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        let first = try await store.ensureRetentionLedger(project: f.project)
        let second = try await store.ensureRetentionLedger(project: f.project)
        #expect(await decodes(store) == before)
        #expect(first == second)
        // What the memo serves is what is durable.
        #expect(first.normalized() == (try f.durable().ledger))
    }

    @Test func ensureRetentionLedgerDecodesWhenTheFileIsReplacedAndThenServesTheMemoAgain() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        // Same bytes, new inode: only the fingerprint can tell.
        try Data(contentsOf: f.ledgerURL).write(to: f.ledgerURL, options: .atomic)
        let afterRewrite = try await store.ensureRetentionLedger(project: f.project)
        #expect((await decodes(store)).ledger == before.ledger + 1)
        #expect(afterRewrite.normalized() == (try f.durable().ledger))

        // The stale entry is not patched in place (its heads were derived alongside the old
        // fingerprint): the next strict read re-records the whole entry, ledger included, and the
        // calls after that are hits again.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let recorded = await decodes(store)
        #expect(recorded.ledger == before.ledger + 2)
        let again = try await store.ensureRetentionLedger(project: f.project)
        #expect(await decodes(store) == recorded)
        #expect(again == afterRewrite)
    }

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

    @Test func ensureRetentionLedgerStillWritesTheAbsentCase() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        try? FileManager.default.removeItem(at: f.ledgerURL)

        // The memo seeded by the publish held the ledger, but the file is gone: the fingerprint
        // is `.absent`, so the call goes the adoption route and writes a ledger back.
        _ = try await store.ensureRetentionLedger(project: f.project)
        #expect(try f.identity(f.ledgerURL) != nil)
    }

    @Test func aShardObjectPutAndANewManifestPutKeepTheMemo() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        let sealed = try f.crypto.seal(Data("an object the metadata load never reads".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == before)

        // A new manifest is not the migration's input here: this memo's load opened no manifest
        // (the lane is named, the ledger has no keyless page), and a manifest is immutable, so one
        // appearing changes nothing it read. Canary 1035: every capture puts one.
        _ = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        _ = try await store.ensureRetentionLedger(project: f.project)
        #expect(await decodes(store) == before)
        #expect(await store.metadataCounters.missBy.isEmpty)
    }

    @Test func aCaptureThatPutsAManifestWithoutPublishingStillReadsTheMemoNextTime() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let before = await decodes(store)

        // The snapshotter's sequence with no heads publish behind it: ledger and heads read, then
        // the capture's own manifest put, then the next capture's reads.
        for seq: UInt64 in 10...13 {
            _ = try await store.ensureRetentionLedger(project: f.project)
            _ = try await store.strictWriterHeads(projectUUID: f.project)
            _ = try await f.put(store, stream: .worktreeSnapshot, sessionID: nil, seq: seq)
        }
        #expect(await decodes(store) == before)
        #expect(await store.metadataCounters.missBy.isEmpty)
    }

    @Test func aQuarantinedManifestDropsTheMemoAndTheMissNamesIt() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        _ = try await publishedLane(f, store: store)
        let put = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        let before = await decodes(store)

        // Corrupt the held manifest; reading it quarantines it (a move out of manifests/).
        let blob = f.projectDir.appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent(String(put.manifestID.prefix(2)), isDirectory: true)
            .appendingPathComponent(put.manifestID)
        try Data("not the manifest".utf8).write(to: blob, options: .atomic)
        #expect(await store.manifestBlob(id: put.manifestID, projectUUID: f.project) == nil)

        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let afterMiss = await decodes(store)
        #expect(afterMiss.heads == before.heads + 1)
        #expect(afterMiss.ledger == before.ledger + 1)
        // The move's source is the manifest leaving manifests/: that is what the drop is named for.
        #expect(await store.metadataCounters.missBy == ["dropped:manifestRemoved": 1])
        // The miss re-recorded the memo.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == afterMiss)
    }

    /// A ledger page with no writer lane whose stamp manifest is not held yet stays in the unknown
    /// lane and is memoised — but that load *did* try to open a manifest, so the manifest arriving
    /// must drop it: the next load can now prove the page's lane and has to migrate it.
    @Test func aMemoOverAKeylessPageIsNeverServedAcrossTheArrivalOfItsManifest() async throws {
        let f = try ShardMetadataFixture()
        let scratch = try ShardMetadataFixture()  // same project and key, its own root
        let scratchStore = scratch.store()
        let root1 = try await scratch.put(
            scratchStore, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let root1Blob = try #require(
            await scratchStore.manifestBlob(id: root1.manifestID, projectUUID: scratch.project))

        let store = f.store()
        let hist1 = try await f.put(
            store, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([hist1]).write(to: f.headsURL)
        let page = HydrangeaRetentionStreamLedger(
            key: root1.key, head: HydrangeaRetentionHeadStamp(root1), advertisedRoots: [])
        try encoder.encode(HydrangeaRetentionLedger(streams: [page])).write(to: f.ledgerURL)

        // Unprovable for now (no manifest to open): read, memoised, and served from the memo.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let memoised = await decodes(store)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == memoised)
        #expect(try f.durable().ledger?.streams.first?.writerDeviceID == nil)

        // The stamp manifest arrives. The memo must not answer: the load migrates the page.
        try await store.putManifest(
            ciphertext: root1Blob, expectedID: root1.manifestID, projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect((await decodes(store)).heads == memoised.heads + 1)
        #expect(try f.durable().ledger?.streams.first?.writerDeviceID == "writer-A")
        // The load that found the page provable replaces the lookup's reason with this one.
        #expect(await store.metadataCounters.missBy == ["noEntry": 1, "migrationNeeded": 1])
    }

    // MARK: Miss reasons

    @Test func theMissReasonCountersNameTheCause() async throws {
        let f = try ShardMetadataFixture()
        let seed = f.store()
        _ = try await publishedLane(f, store: seed)

        // A store that never saw the files: no entry.
        let keyBox = KeyBox(f.key)
        let store = HydrangeaShardStore(root: f.root, keyProvider: { _ in keyBox.key })
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await store.metadataCounters.missBy == ["noEntry": 1])
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await store.metadataCounters.missBy == ["noEntry": 1])  // a hit counts nothing

        try Data(contentsOf: f.headsURL).write(to: f.headsURL, options: .atomic)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        try Data(contentsOf: f.ledgerURL).write(to: f.ledgerURL, options: .atomic)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        keyBox.key = nil
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await store.metadataCounters.missBy == [
            "noEntry": 1, "fingerprint:heads": 1, "fingerprint:ledger": 1, "key": 1,
        ])
        #expect(HydrangeaStrictHeadsMemoStats.processStats.summary != nil)
    }

    @Test func aLoadThatMustMigrateIsCountedAsMigrationNeededAndRecordsNoMemo() async throws {
        let f = try ShardMetadataFixture()
        let seed = f.store()
        let root1 = try await f.put(
            seed, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([root1]).write(to: f.headsURL)
        let page = HydrangeaRetentionStreamLedger(
            key: root1.key, head: HydrangeaRetentionHeadStamp(root1), advertisedRoots: [])
        try encoder.encode(HydrangeaRetentionLedger(streams: [page])).write(to: f.ledgerURL)

        // The manifest is held, so the keyless page migrates onto its owner: a load that decodes
        // and then writes is never served from, or recorded in, the memo.
        let store = f.store()
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await store.metadataCounters.missBy == ["migrationNeeded": 1])
        #expect(try f.durable().ledger?.streams.first?.writerDeviceID == "writer-A")
        // The next read records the migrated state, and the one after is a hit.
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let recorded = await decodes(store)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(await decodes(store) == recorded)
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

private final class KeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: HydrangeaCrypto.ProjectKey?

    init(_ key: HydrangeaCrypto.ProjectKey?) { held = key }

    var key: HydrangeaCrypto.ProjectKey? {
        get { lock.lock(); defer { lock.unlock() }; return held }
        set { lock.lock(); held = newValue; lock.unlock() }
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
