import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1036 (1037 E): 0.53 core of a busy producer went to `publishOne` — every history head
/// advance decoded `heads.json` and `retention-roots.json` on open and re-encoded every head on
/// commit. These tests pin the three things that changed and the guarantees that did not:
///
/// - a publication whose files still fingerprint as the seeded memo's decodes neither file (and a
///   heads-only one never touches the ledger);
/// - a commit re-encodes only changed entries, and the bytes are exactly the full encode's;
/// - same-project publications batched by `publishHeads` share one commit (`headsCommits`,
///   `headsCoalesced`), land exactly where separate commits would, and a writer failure between
///   batched transactions leaves exactly the last durable commit behind.
@Suite("Hydrangea shard store coalescing")
struct HydrangeaShardStoreCoalescingTests {

    // MARK: Coalescing

    @Test func nAdvancesInOneBatchCommitOnceAndLandWhereNSeparateCommitsDo() async throws {
        let template = try ShardMetadataFixture()
        let seeding = template.store()
        var heads: [HydrangeaHead] = []
        for index in 1...8 {
            heads.append(try await template.put(
                seeding, stream: .history, sessionID: "s\(index)", seq: 1))
        }
        // A second advance of one session inside the same batch: per-session order must hold.
        let s1Next = try await template.put(
            seeding, stream: .history, sessionID: "s1", seq: 2, parent: heads[0].manifestID)
        let publications = heads.map { HydrangeaHeadPublication.advance($0) } + [.advance(s1Next)]

        let sequentialFixture = try template.copy()
        let sequential = sequentialFixture.store()
        let sequentialBefore = await sequential.metadataCounters
        for head in heads + [s1Next] {
            try await sequential.advanceHead(head)
        }
        let sequentialAfter = await sequential.metadataCounters
        #expect(sequentialAfter.headsCommits - sequentialBefore.headsCommits == publications.count)
        #expect(sequentialAfter.headsCoalesced == sequentialBefore.headsCoalesced)

        let batchedFixture = try template.copy()
        let batched = batchedFixture.store()
        let before = await batched.metadataCounters
        let results = await batched.publishHeads(publications)
        #expect(results.allSatisfy { $0.isPublished })
        let after = await batched.metadataCounters
        #expect(after.headsCommits - before.headsCommits == 1)
        #expect(after.headsCoalesced - before.headsCoalesced == publications.count - 1)
        #expect(after.transactions - before.transactions == 1)
        #expect(after.headsEncodes - before.headsEncodes == 1)

        // Same durable meaning, and the very same bytes, as nine separate commits.
        #expect(try batchedFixture.durable() == sequentialFixture.durable())
        #expect(
            try Data(contentsOf: batchedFixture.headsURL)
                == Data(contentsOf: sequentialFixture.headsURL))
        let durable = try batchedFixture.durable().heads.map(\.manifestID)
        #expect(durable.contains(s1Next.manifestID))
        #expect(!durable.contains(heads[0].manifestID))
        #expect(durable.count == heads.count)
    }

    @Test func aWriterFailureBetweenBatchedTransactionsLeavesTheLastDurableCommit() async throws {
        let f = try ShardMetadataFixture()
        // Heads write #1: the base publish. #2: the batch's first (full) transaction. #3: the
        // batch's second transaction — killed at its heads rename.
        let failing = FailNthHeadsWrite(failOnCall: 3)
        let store = f.store(writeHeads: { try failing.write($0, to: $1) })
        let limit = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
        let base = try await f.put(store, stream: .nativeTranscript, sessionID: "base", seq: 1)
        try await store.advanceHead(base)
        var heads: [HydrangeaHead] = []
        for index in 0..<(limit + 2) {
            heads.append(try await f.put(
                store, stream: .history, sessionID: "s\(index)", seq: 1))
        }

        let results = await store.publishHeads(heads.map { .advance($0) })
        #expect(results.prefix(limit).allSatisfy { $0.isPublished })
        for result in results.suffix(2) {
            guard case .failed = result else {
                Issue.record("a publication of the killed transaction reported \(result)")
                continue
            }
        }
        let committed = Set([base.manifestID] + heads.prefix(limit).map(\.manifestID))
        #expect(Set(try f.durable().heads.map(\.manifestID)) == committed)
        // The store's own view agrees with the disk: no memo or cache entry outlived the failure.
        let strict = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(Set(strict.values.map(\.manifestID)) == committed)
        #expect(Set(await store.writerHeads(projectUUID: f.project).values.map(\.manifestID))
            == committed)

        // Retrying the two lands them on top of exactly that commit.
        let retry = await store.publishHeads(heads.suffix(2).map { .advance($0) })
        #expect(retry.allSatisfy { $0.isPublished })
        #expect(
            Set(try f.durable().heads.map(\.manifestID))
                == committed.union(heads.suffix(2).map(\.manifestID)))
    }

    @Test func aFailedSingleCommitIsNeverFollowedByAMemoServedSnapshot() async throws {
        let f = try ShardMetadataFixture()
        let failing = FailNthHeadsWrite(failOnCall: 2)
        let store = f.store(writeHeads: { try failing.write($0, to: $1) })
        let a = try await f.put(store, stream: .history, sessionID: "s1", seq: 1)
        let b = try await f.put(store, stream: .history, sessionID: "s2", seq: 1)
        let c = try await f.put(store, stream: .history, sessionID: "s3", seq: 1)
        try await store.advanceHead(a)
        await #expect(throws: (any Error).self) { try await store.advanceHead(b) }

        // The failed write dropped the memo before it began: the next open reads the files.
        let before = await store.metadataCounters
        try await store.advanceHead(c)
        let after = await store.metadataCounters
        #expect(after.memoSnapshots == before.memoSnapshots)
        #expect(after.strictHeadsReads - before.strictHeadsReads == 1)
        #expect(Set(try f.durable().heads.map(\.manifestID)) == [a.manifestID, c.manifestID])
    }

    // MARK: Memo-served snapshot

    @Test func aHeadsOnlyPublicationDecodesNeitherTheLedgerNorTheHeads() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        // A writer-discriminated checkpoint, so both files exist and a strict open of this
        // project would decode the ledger (the migration check runs over its lane).
        let lane = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        try await store.advanceHeadWithRetention(f.checkpoint(lane, retaining: []))
        #expect(try f.identity(f.ledgerURL) != nil)

        let history = try await f.put(store, stream: .history, sessionID: "s1", seq: 1)
        let ledgerBefore = try f.identity(f.ledgerURL)
        let ledgerDecodes = await store.ledgerDecodeCount
        let headsDecodes = await store.strictHeadsDecodeCount
        let countersBefore = await store.metadataCounters
        try await store.advanceHead(history)

        #expect(await store.ledgerDecodeCount == ledgerDecodes)
        #expect(await store.strictHeadsDecodeCount == headsDecodes)
        let counters = await store.metadataCounters
        #expect(counters.memoSnapshots - countersBefore.memoSnapshots == 1)
        #expect(counters.strictHeadsReads == countersBefore.strictHeadsReads)
        #expect(counters.strictLedgerReads == countersBefore.strictLedgerReads)
        #expect(counters.headsCommits - countersBefore.headsCommits == 1)
        #expect(counters.ledgerEncodes == countersBefore.ledgerEncodes)
        #expect(try f.identity(f.ledgerURL) == ledgerBefore)
        #expect(try f.durable().heads.contains { $0.manifestID == history.manifestID })

        // And a run of them stays decode-free: each commit re-seeds what the next open uses.
        for index in 2...5 {
            let next = try await f.put(store, stream: .history, sessionID: "s\(index)", seq: 1)
            try await store.advanceHead(next)
        }
        #expect(await store.ledgerDecodeCount == ledgerDecodes)
        #expect(await store.strictHeadsDecodeCount == headsDecodes)
        #expect((await store.metadataCounters).memoSnapshots - countersBefore.memoSnapshots == 5)
    }

    @Test func aMemoServedSnapshotRefusesExactlyWhatAStrictOneWould() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .history, sessionID: "s1", seq: 1)
        try await store.advanceHead(a)
        let before = await store.metadataCounters
        // The identical head again is stale against the memo-served snapshot too.
        await #expect(throws: (any Error).self) { try await store.advanceHead(a) }
        let after = await store.metadataCounters
        #expect(after.memoSnapshots - before.memoSnapshots == 1)
        #expect(after.headsCommits == before.headsCommits)
        #expect(try f.durable().heads.map(\.manifestID) == [a.manifestID])
    }

    @Test func anExternalLedgerReplacementForcesAFreshSnapshot() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let lane = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        try await store.advanceHeadWithRetention(f.checkpoint(lane, retaining: []))
        // Same bytes, new inode: only the ledger changed identity.
        try Data(contentsOf: f.ledgerURL).write(to: f.ledgerURL, options: .atomic)
        let history = try await f.put(store, stream: .history, sessionID: "s1", seq: 1)
        let ledgerDecodes = await store.ledgerDecodeCount
        let before = await store.metadataCounters
        try await store.advanceHead(history)
        let after = await store.metadataCounters
        #expect(after.memoSnapshots == before.memoSnapshots)
        #expect(after.strictHeadsReads - before.strictHeadsReads == 1)
        #expect(await store.ledgerDecodeCount - ledgerDecodes >= 1)
    }

    // MARK: Incremental heads encode

    @Test func theIncrementalHeadsEncodeIsByteIdenticalToAFullEncode() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let project = f.project
        func head(
            _ session: String?, seq: UInt64, stream: HydrangeaStreamKind = .history,
            owner: String? = nil, retaining roots: [HydrangeaRetainedRestoreRoot]? = nil
        ) -> HydrangeaHead {
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: project, stream: stream, sessionID: session),
                manifestID: "m-\(session ?? "lane")-\(stream.rawValue)-\(seq)",
                ownerGeneration: 1, snapshotSeq: seq,
                retention: roots.map { HydrangeaHeadRetention(retainedRestoreRoots: $0) },
                ownerDeviceID: owner)
        }
        var map: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        func set(_ value: HydrangeaHead) { map[HydrangeaStoredHeadKey(head: value)] = value }
        func remove(_ value: HydrangeaHead) { map[HydrangeaStoredHeadKey(head: value)] = nil }
        func check(
            _ step: String, _ snapshot: [HydrangeaStoredHeadKey: HydrangeaHead]
        ) async throws {
            let incremental = try await store.encodedHeads(snapshot, projectUUID: project)
            let full = try HydrangeaShardStore.fullyEncodedHeads(snapshot)
            #expect(incremental == full, "step \(step)")
            // And it is the shape every reader decodes.
            #expect(
                Set(try JSONDecoder().decode([HydrangeaHead].self, from: incremental))
                    == Set(snapshot.values), "step \(step)")
        }

        try await check("empty", map)
        set(head("s1", seq: 1))
        set(head("s2", seq: 1, stream: .nativeTranscript))
        set(head(nil, seq: 1, stream: .worktreeSnapshot, owner: "host-A", retaining: []))
        try await check("add three", map)
        let reusedBefore = await store.metadataCounters.headsEntriesReused
        set(head("s1", seq: 2))
        try await check("update one (same key set)", map)
        let afterUpdate = await store.metadataCounters
        #expect(afterUpdate.headsEntriesReused - reusedBefore == 2)
        set(head(nil, seq: 1, stream: .history, owner: "host-B"))
        set(head("s0", seq: 1))
        try await check("add two (key set grows, re-sorted)", map)
        remove(head("s2", seq: 1, stream: .nativeTranscript))
        try await check("remove one", map)
        let root = HydrangeaRetainedRestoreRoot(
            manifestID: "m-lane-worktreeSnapshot-1", ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: "m-lane-worktreeSnapshot-2")
        set(head(nil, seq: 2, stream: .worktreeSnapshot, owner: "host-A", retaining: [root]))
        try await check("update a retention-bearing lane", map)
        set(head(nil, seq: 1, stream: .worktreeSnapshot, owner: "host-B", retaining: []))
        remove(head("s0", seq: 1))
        try await check("add and remove at once (same count, different keys)", map)
        map.removeAll()
        try await check("remove all", map)
        set(head("s9", seq: 4))
        try await check("re-add after empty", map)
    }

    // MARK: Process-wide summary

    @Test func theFootprintSummaryCarriesTheHeadsCommitRatio() {
        let quiet = HydrangeaStrictHeadsMemoStats()
        #expect(quiet.summary == nil)
        let stats = HydrangeaStrictHeadsMemoStats(
            missBy: ["noEntry": 2], headsCommits: 10, headsCoalesced: 4, snapshotMemoHits: 9,
            ledgerWrites: 3)
        #expect(
            stats.summary
                == "strictHeadsMemoMissBy=[noEntry=2] headsCommits=10 headsCoalesced=4 snapshotMemoHits=9 ledgerWrites=3")
        let headsOnly = HydrangeaStrictHeadsMemoStats(headsCommits: 1)
        #expect(
            headsOnly.summary
                == "headsCommits=1 headsCoalesced=0 snapshotMemoHits=0 ledgerWrites=0")
    }

    // MARK: Ledger writes (1037 K)

    @Test func nHeadsOnlyAdvancesWriteTheLedgerZeroTimes() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        // A worktree checkpoint creates the ledger: that one is a real ledger write.
        let lane = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        let created = await store.metadataCounters
        let processBefore = HydrangeaStrictHeadsMemoStats.processStats.ledgerWrites
        try await store.advanceHeadWithRetention(f.checkpoint(lane, retaining: []))
        let afterCheckpoint = await store.metadataCounters
        #expect(afterCheckpoint.ledgerWrites - created.ledgerWrites == 1)
        #expect(HydrangeaStrictHeadsMemoStats.processStats.ledgerWrites - processBefore >= 1)

        let ledgerBytes = try Data(contentsOf: f.ledgerURL)
        let ledgerIdentity = try f.identity(f.ledgerURL)
        for index in 1...6 {
            let next = try await f.put(
                store, stream: .history, sessionID: "s\(index)", seq: 1)
            try await store.advanceHead(next)
        }
        let after = await store.metadataCounters
        #expect(after.headsCommits - afterCheckpoint.headsCommits == 6)
        #expect(after.ledgerWrites == afterCheckpoint.ledgerWrites)
        #expect(after.ledgerEncodes == afterCheckpoint.ledgerEncodes)
        #expect(after.ledgerBytesWritten == afterCheckpoint.ledgerBytesWritten)
        // retention-roots.json was never touched: same bytes, same inode.
        #expect(try Data(contentsOf: f.ledgerURL) == ledgerBytes)
        #expect(try f.identity(f.ledgerURL) == ledgerIdentity)
    }

    @Test func aLedgerMutationWritesItOnceAndTheBytesAreAFullEncode() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let laneA = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        try await store.advanceHeadWithRetention(f.checkpoint(laneA, retaining: []))

        // A second writer lane adds a page: the ledger changed, so it is written exactly once.
        let laneB = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-B", seq: 1)
        let before = await store.metadataCounters
        try await store.advanceHeadWithRetention(f.checkpoint(laneB, retaining: []))
        let after = await store.metadataCounters
        #expect(after.ledgerWrites - before.ledgerWrites == 1)
        #expect(after.ledgerEncodes - before.ledgerEncodes == 1)
        #expect(after.headsCommits - before.headsCommits == 1)

        let onDisk = try Data(contentsOf: f.ledgerURL)
        let decoded = try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: onDisk)
        #expect(decoded.streams.count == 2)
        #expect(onDisk == (try HydrangeaShardStore.fullyEncodedLedger(decoded.normalized())))

        // A worktree head's stamp and retained roots are ledger facts too: a second checkpoint
        // writes the ledger once more (and, again, the file is exactly a full encode).
        let laneANext = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 2)
        let beforeStamp = await store.metadataCounters
        try await store.advanceHeadWithRetention(
            f.checkpoint(
                laneANext,
                retaining: [f.retained(laneA, successor: laneANext.manifestID)]))
        let afterStamp = await store.metadataCounters
        #expect(afterStamp.ledgerWrites - beforeStamp.ledgerWrites == 1)
        let onDiskNext = try Data(contentsOf: f.ledgerURL)
        let decodedNext = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: onDiskNext)
        #expect(onDiskNext == (try HydrangeaShardStore.fullyEncodedLedger(decodedNext.normalized())))
    }

    @Test func theIncrementalLedgerEncodeIsByteIdenticalToAFullEncode() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let project = f.project
        func root(_ id: String, seq: UInt64) -> HydrangeaRetainedRestoreRoot {
            HydrangeaRetainedRestoreRoot(
                manifestID: id, ownerGeneration: 1, snapshotSeq: seq,
                successorCheckpointManifestID: "succ-\(id)")
        }
        func page(
            _ session: String?, owner: String? = nil, stamp: UInt64? = nil,
            records: [HydrangeaRetainedRootRecord] = []
        ) -> HydrangeaRetentionStreamLedger {
            HydrangeaRetentionStreamLedger(
                key: HydrangeaStreamKey(
                    projectUUID: project, stream: .worktreeSnapshot, sessionID: session),
                head: stamp.map {
                    HydrangeaRetentionHeadStamp(
                        manifestID: "m-\(session ?? "lane")-\($0)", ownerGeneration: 1,
                        snapshotSeq: $0)
                },
                advertisedRoots: records.map(\.root.manifestID), ledger: records,
                writerDeviceID: owner)
        }
        func check(_ step: String, _ ledger: HydrangeaRetentionLedger) async throws {
            let normalized = ledger.normalized()
            let incremental = try await store.encodedLedger(normalized, projectUUID: project)
            #expect(incremental == (try HydrangeaShardStore.fullyEncodedLedger(normalized)), "step \(step)")
            #expect(
                try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: incremental)
                    == normalized, "step \(step)")
        }

        let records = [
            HydrangeaRetainedRootRecord(root: root("r1", seq: 1), state: .active),
            HydrangeaRetainedRootRecord(root: root("r2", seq: 2), state: .active),
        ]
        try await check("empty", HydrangeaRetentionLedger())
        var ledger = HydrangeaRetentionLedger(streams: [
            page("s1", stamp: 1, records: records), page("s2", stamp: 1), page(nil, stamp: 1),
        ])
        try await check("three pages", ledger)
        try await check("the identical ledger again", ledger)
        // Only the stamp moves: the records' cached bytes are spliced back in.
        ledger.streams[0].head = HydrangeaRetentionHeadStamp(
            manifestID: "m-s1-2", ownerGeneration: 1, snapshotSeq: 2)
        try await check("stamp only", ledger)
        ledger.streams[0].record(root("r3", seq: 3), as: .active)
        try await check("a record appended", ledger)
        ledger.streams[0].ledger[0].state = .retirementEligible
        try await check("a record's state moved", ledger)
        ledger.streams[1].legacyWriterGap = true
        try await check("a flag moved", ledger)
        ledger.streams.append(page("s3", stamp: 4, records: records))
        try await check("a page added", ledger)
        ledger.streams.removeFirst()
        try await check("a page removed", ledger)
        ledger.streams.removeAll()
        try await check("all pages removed", ledger)
    }
}

/// Fails exactly the `failOnCall`-th heads write (1-based) before anything reaches the disk — a
/// kill at that transaction's heads rename. Every other write is the real durable writer.
private final class FailNthHeadsWrite: @unchecked Sendable {
    struct Killed: Error {}
    private let lock = NSLock()
    private var calls = 0
    private let failOnCall: Int

    init(failOnCall: Int) { self.failOnCall = failOnCall }

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        calls += 1
        let fail = calls == failOnCall
        lock.unlock()
        if fail { throw Killed() }
        try HydrangeaDurableFileWriter.write(data, to: url)
    }
}
