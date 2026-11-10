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

// MARK: - Proportional ledger and heads encodes (Canary 1040)

/// Canary 1040: `publishOne` was 760 of 1,170 samples on the busiest cooperative thread, 599 of
/// them in `commitMetadataTransaction` re-encoding a worktree lane's whole retained-root record
/// array (and the head carrying the same list) on every checkpoint, because the page that changes
/// always differed from 1037 K's per-page cache by one appended root. These pin the replacement:
/// untouched pages recognised by storage identity, changed arrays encoded only where they differ,
/// caches that survive transactions and a host's worth of projects — and bytes that are always
/// exactly the full encode.
extension HydrangeaShardStoreCoalescingTests {

    @Test func stampOnlyLedgerCommitsEncodeNoRecordArrayAfterTheFirst() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let project = f.project
        var ledger = HydrangeaShardStore.canonicalLedger(HydrangeaRetentionLedger(streams: [
            Self.ledgerPage(project, "s1", stamp: 1, records: 200),
            Self.ledgerPage(project, "s2", stamp: 1, records: 50),
            Self.ledgerPage(project, "s3", stamp: 1, records: 0),
        ]))
        let cold = await store.metadataCounters
        let first = try await store.encodedLedger(ledger, projectUUID: project)
        #expect(first == (try HydrangeaShardStore.fullyEncodedLedger(ledger)))
        let warmed = await store.metadataCounters
        // Cold start encodes each page's records once.
        #expect(warmed.ledgerRecordsEncoded - cold.ledgerRecordsEncoded == 250)
        #expect(warmed.ledgerPagesEncoded - cold.ledgerPagesEncoded == 2)

        for commit in 2...12 {
            let before = await store.metadataCounters
            ledger.streams[0].head = Self.stamp("s1", UInt64(commit))
            if commit.isMultiple(of: 2) {
                // What a fold does: every record re-recorded with an equal value, in new storage.
                ledger.streams[0].ledger = ledger.streams[0].ledger.map { $0 }
                ledger.streams[0].advertisedRoots = ledger.streams[0].advertisedRoots.map { $0 }
            }
            ledger = HydrangeaShardStore.canonicalLedger(ledger)
            #expect(ledger == ledger.normalized(), "commit \(commit)")
            let bytes = try await store.encodedLedger(ledger, projectUUID: project)
            #expect(bytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger)), "commit \(commit)")
            let after = await store.metadataCounters
            #expect(after.ledgerRecordsEncoded == before.ledgerRecordsEncoded, "commit \(commit)")
            #expect(after.ledgerPagesEncoded == before.ledgerPagesEncoded, "commit \(commit)")
            #expect(after.ledgerPagesReused - before.ledgerPagesReused == 3, "commit \(commit)")
            #expect(after.ledgerRecordsReused - before.ledgerRecordsReused == 250, "commit \(commit)")
        }
    }

    @Test func aChangeToOneLedgerPageReEncodesOnlyThatPage() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let project = f.project
        var ledger = HydrangeaShardStore.canonicalLedger(HydrangeaRetentionLedger(streams: [
            Self.ledgerPage(project, "s1", stamp: 1, records: 200),
            Self.ledgerPage(project, "s2", stamp: 1, records: 50),
            Self.ledgerPage(project, "s3", stamp: 1, records: 10),
        ]))
        _ = try await store.encodedLedger(ledger, projectUUID: project)

        // A checkpoint: one root appended to one page (and advertised), its stamp moved.
        var before = await store.metadataCounters
        ledger.streams[1].record(Self.ledgerRoot("s2-next", seq: 1_000), as: .active)
        ledger.streams[1].advertisedRoots.append("s2-next")
        ledger.streams[1].head = Self.stamp("s2", 2)
        ledger = HydrangeaShardStore.canonicalLedger(ledger)
        var bytes = try await store.encodedLedger(ledger, projectUUID: project)
        #expect(bytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger)))
        var after = await store.metadataCounters
        #expect(after.ledgerPagesEncoded - before.ledgerPagesEncoded == 1)
        #expect(after.ledgerPagesReused - before.ledgerPagesReused == 2)
        #expect(after.ledgerRecordsEncoded - before.ledgerRecordsEncoded == 1)
        #expect(after.ledgerRecordsReused - before.ledgerRecordsReused == 260)

        // One record's state moved in the middle of a page: that record alone.
        before = after
        ledger.streams[0].ledger[100].state = .retirementEligible
        ledger = HydrangeaShardStore.canonicalLedger(ledger)
        bytes = try await store.encodedLedger(ledger, projectUUID: project)
        #expect(bytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger)))
        after = await store.metadataCounters
        #expect(after.ledgerPagesEncoded - before.ledgerPagesEncoded == 1)
        #expect(after.ledgerRecordsEncoded - before.ledgerRecordsEncoded == 1)

        // A record that sorts first: canonicalization sorts that page exactly as `normalized()`
        // does, and only the inserted record is encoded.
        before = after
        ledger.streams[0].record(Self.ledgerRoot("s1-early", seq: 0), as: .active)
        let reordered = HydrangeaShardStore.canonicalLedger(ledger)
        #expect(reordered == ledger.normalized())
        #expect(reordered.streams[0].ledger.first?.root.manifestID == "s1-early")
        bytes = try await store.encodedLedger(reordered, projectUUID: project)
        #expect(bytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger.normalized())))
        after = await store.metadataCounters
        #expect(after.ledgerRecordsEncoded - before.ledgerRecordsEncoded == 1)
        ledger = reordered

        // A page removed and one added: the survivors are reused untouched.
        before = after
        ledger.streams.remove(at: 2)
        ledger.streams.append(Self.ledgerPage(project, "s4", stamp: 1, records: 3))
        ledger = HydrangeaShardStore.canonicalLedger(ledger)
        bytes = try await store.encodedLedger(ledger, projectUUID: project)
        #expect(bytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger)))
        after = await store.metadataCounters
        #expect(after.ledgerRecordsEncoded - before.ledgerRecordsEncoded == 3)
        #expect(after.ledgerPagesEncoded - before.ledgerPagesEncoded == 1)
        #expect(after.ledgerPagesReused - before.ledgerPagesReused == 2)
    }

    @Test func canonicalLedgerIsNormalizedButKeepsAnOrderedPagesStorage() {
        let project = UUID()
        let ordered = Self.ledgerPage(project, "s2", stamp: 1, records: 30)
        var shuffled = Self.ledgerPage(project, "s1", stamp: 1, records: 30)
        shuffled.ledger.reverse()
        let ledger = HydrangeaRetentionLedger(streams: [ordered, shuffled])
        let canonical = HydrangeaShardStore.canonicalLedger(ledger)
        #expect(canonical == ledger.normalized())
        #expect(
            (try? HydrangeaShardStore.fullyEncodedLedger(canonical))
                == (try? HydrangeaShardStore.fullyEncodedLedger(ledger.normalized())))
        // Pages re-ordered by stored key; the already-ordered one is the very same storage.
        #expect(canonical.streams.map { $0.key.sessionID } == ["s1", "s2"])
        #expect(Self.sameStorage(canonical.streams[1].ledger, ordered.ledger))
        #expect(Self.sameStorage(canonical.streams[1].advertisedRoots, ordered.advertisedRoots))
        #expect(!Self.sameStorage(canonical.streams[0].ledger, shuffled.ledger))
    }

    @Test func theEncodingCachesSurviveTwentyProjectsWithoutThrash() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let projects = (0..<20).map { _ in UUID() }
        var ledgers: [UUID: HydrangeaRetentionLedger] = [:]
        var headMaps: [UUID: [HydrangeaStoredHeadKey: HydrangeaHead]] = [:]
        for project in projects {
            ledgers[project] = HydrangeaShardStore.canonicalLedger(HydrangeaRetentionLedger(streams: [
                Self.ledgerPage(project, "s1", stamp: 1, records: 40),
                Self.ledgerPage(project, "s2", stamp: 1, records: 20),
            ]))
            headMaps[project] = Self.headMap(project, historySeq: 1, roots: 40)
        }
        let cold = await store.metadataCounters
        for project in projects {
            _ = try await store.encodedLedger(ledgers[project]!, projectUUID: project)
            _ = try await store.encodedHeads(headMaps[project]!, projectUUID: project)
        }
        let warmed = await store.metadataCounters
        #expect(warmed.ledgerRecordsEncoded - cold.ledgerRecordsEncoded == 20 * 60)
        #expect(warmed.headsEntriesEncoded - cold.headsEntriesEncoded == 20 * 3)

        // Every project is used again, round-robin — the access pattern that thrashed a cache
        // cleared whole at its limit. Nothing is re-encoded but what changed.
        for round in 2...4 {
            let before = await store.metadataCounters
            for project in projects {
                var ledger = ledgers[project]!
                ledger.streams[0].head = Self.stamp("s1", UInt64(round))
                ledger = HydrangeaShardStore.canonicalLedger(ledger)
                ledgers[project] = ledger
                let ledgerBytes = try await store.encodedLedger(ledger, projectUUID: project)
                #expect(ledgerBytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger)))
                let heads = Self.headMap(project, historySeq: UInt64(round), roots: 40)
                let headsBytes = try await store.encodedHeads(heads, projectUUID: project)
                #expect(headsBytes == (try HydrangeaShardStore.fullyEncodedHeads(heads)))
            }
            let after = await store.metadataCounters
            #expect(after.ledgerRecordsEncoded == before.ledgerRecordsEncoded, "round \(round)")
            #expect(after.ledgerPagesEncoded == before.ledgerPagesEncoded, "round \(round)")
            #expect(after.ledgerPagesReused - before.ledgerPagesReused == 20 * 2, "round \(round)")
            // One head moved per project; the other two (the root list's included) are reused.
            #expect(after.headsEntriesEncoded - before.headsEntriesEncoded == 20, "round \(round)")
            #expect(after.headsEntriesReused - before.headsEntriesReused == 20 * 2, "round \(round)")
            #expect(after.headsRetainedRootsEncoded == before.headsRetainedRootsEncoded)
        }

        // A checkpoint in every project: one more root on each lane's list, one root encoded each.
        let before = await store.metadataCounters
        for project in projects {
            let heads = Self.headMap(project, historySeq: 4, roots: 41)
            let headsBytes = try await store.encodedHeads(heads, projectUUID: project)
            #expect(headsBytes == (try HydrangeaShardStore.fullyEncodedHeads(heads)))
        }
        let after = await store.metadataCounters
        #expect(after.headsRetainedRootsEncoded - before.headsRetainedRootsEncoded == 20)
        #expect(after.headsRetainedRootsReused - before.headsRetainedRootsReused == 20 * 40)
    }

    @Test func checkpointsEncodeOneRootPerCommitThroughThePublicationPath() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        var lane = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        try await store.advanceHeadWithRetention(f.checkpoint(lane, retaining: []))
        var roots: [HydrangeaRetainedRestoreRoot] = []
        for seq in UInt64(2)...9 {
            let next = try await f.put(
                store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: seq)
            roots.append(f.retained(lane, successor: next.manifestID))
            let before = await store.metadataCounters
            try await store.advanceHeadWithRetention(f.checkpoint(next, retaining: roots))
            let after = await store.metadataCounters
            #expect(after.ledgerWrites - before.ledgerWrites == 1, "seq \(seq)")
            #expect(after.headsCommits - before.headsCommits == 1, "seq \(seq)")
            if seq >= 3 {
                // The page grew by the severed root; the head's list by the same one.
                #expect(after.ledgerRecordsEncoded - before.ledgerRecordsEncoded == 1, "seq \(seq)")
                #expect(after.ledgerPagesEncoded - before.ledgerPagesEncoded == 1, "seq \(seq)")
                #expect(
                    after.headsRetainedRootsEncoded - before.headsRetainedRootsEncoded == 1,
                    "seq \(seq)")
                #expect(
                    after.headsRetainedRootsReused - before.headsRetainedRootsReused
                        == roots.count - 1, "seq \(seq)")
            }
            try Self.expectFullEncodes(f, "checkpoint \(seq)")
            lane = next
        }

        // Ordinary advances that keep the same list: the ledger changes by its stamp alone.
        for seq in UInt64(10)...14 {
            let next = try await f.put(
                store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: seq,
                parent: lane.manifestID)
            let before = await store.metadataCounters
            try await store.advanceHead(f.checkpoint(next, retaining: roots))
            let after = await store.metadataCounters
            #expect(after.ledgerWrites - before.ledgerWrites == 1, "seq \(seq)")
            #expect(after.ledgerRecordsEncoded == before.ledgerRecordsEncoded, "seq \(seq)")
            #expect(after.ledgerPagesEncoded == before.ledgerPagesEncoded, "seq \(seq)")
            #expect(after.headsRetainedRootsEncoded == before.headsRetainedRootsEncoded, "seq \(seq)")
            try Self.expectFullEncodes(f, "advance \(seq)")
            lane = next
        }
    }

    @Test func theIncrementalArrayEncodeMatchesAFullEncodeAcrossEdits() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Strings that would break a naive split: separators, quotes, escapes, brackets, slashes.
        var values = ["plain", "a,b", "q\"x", "[{]}", "back\\slash", "/path/x", "é\u{1}", ""]
        var previous: HydrangeaShardStore.EncodedJSONArray<String>?
        var step = 0
        while step < 12 {
            let result = try HydrangeaShardStore.incrementalArray(
                values, previous: previous, encoder: encoder)
            #expect(result.array.bytes == (try encoder.encode(values)), "step \(step)")
            #expect(result.encoded + result.reused == values.count, "step \(step)")
            #expect(
                result.array.ends
                    == HydrangeaShardStore.jsonArrayElementEnds(
                        result.array.bytes, expected: values.count), "step \(step)")
            previous = result.array
            switch step % 6 {
            case 0: values.append("tail,\"\(step)\"")
            case 1: values.insert("head]\(step)", at: 0)
            case 2: values[values.count / 2] = "mid{\(step)}"
            case 3: values.remove(at: values.count / 2)
            case 4: values = values.map { $0 }
            default: values.removeLast()
            }
            step += 1
        }
        let emptied = try HydrangeaShardStore.incrementalArray(
            [String](), previous: previous, encoder: encoder)
        #expect(emptied.array.bytes == Data("[]".utf8))
    }

    @Test func theFootprintSummaryCarriesTheLedgerPageRatio() {
        let stats = HydrangeaStrictHeadsMemoStats(
            headsCommits: 30, snapshotMemoHits: 31, ledgerWrites: 26, ledgerPagesEncoded: 26,
            ledgerPagesReused: 140, ledgerRecordsEncoded: 26)
        #expect(
            stats.summary
                == "headsCommits=30 headsCoalesced=0 snapshotMemoHits=31 ledgerWrites=26 ledgerPagesEncoded=26 ledgerPagesReused=140 ledgerRecordsEncoded=26")
    }

    // MARK: Helpers

    static func ledgerRoot(_ id: String, seq: UInt64) -> HydrangeaRetainedRestoreRoot {
        HydrangeaRetainedRestoreRoot(
            manifestID: id, ownerGeneration: 1, snapshotSeq: seq,
            successorCheckpointManifestID: "succ-\(id)")
    }

    static func stamp(_ session: String, _ seq: UInt64) -> HydrangeaRetentionHeadStamp {
        HydrangeaRetentionHeadStamp(
            manifestID: "m-\(session)-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }

    /// A page of `records` active roots in canonical order, every one advertised.
    static func ledgerPage(
        _ project: UUID, _ session: String, stamp seq: UInt64, records count: Int
    ) -> HydrangeaRetentionStreamLedger {
        let records = (0..<count).map {
            HydrangeaRetainedRootRecord(
                root: ledgerRoot("\(session)-r\($0)", seq: UInt64($0) + 1), state: .active)
        }
        return HydrangeaRetentionStreamLedger(
            key: HydrangeaStreamKey(projectUUID: project, stream: .worktreeSnapshot, sessionID: session),
            head: stamp(session, seq), advertisedRoots: records.map(\.root.manifestID),
            ledger: records)
    }

    /// Three heads: a history lane at `historySeq`, a transcript, and a worktree lane carrying
    /// `roots` retained roots (deterministic, so equal arguments give equal heads).
    static func headMap(
        _ project: UUID, historySeq: UInt64, roots count: Int
    ) -> [HydrangeaStoredHeadKey: HydrangeaHead] {
        let roots = (0..<count).map { ledgerRoot("w-r\($0)", seq: UInt64($0) + 1) }
        let heads = [
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: project, stream: .history, sessionID: "s1"),
                manifestID: "m-history-\(historySeq)", ownerGeneration: 1,
                snapshotSeq: historySeq),
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: project, stream: .nativeTranscript, sessionID: "s1"),
                manifestID: "m-transcript-1", ownerGeneration: 1, snapshotSeq: 1),
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: project, stream: .worktreeSnapshot, sessionID: nil),
                manifestID: "m-lane-\(count)", ownerGeneration: 1, snapshotSeq: UInt64(count) + 1,
                retention: HydrangeaHeadRetention(retainedRestoreRoots: roots),
                ownerDeviceID: "host-A"),
        ]
        return Dictionary(uniqueKeysWithValues: heads.map { (HydrangeaStoredHeadKey(head: $0), $0) })
    }

    /// Both files on disk are exactly the full encode of what they hold.
    static func expectFullEncodes(_ f: ShardMetadataFixture, _ step: String) throws {
        let ledgerBytes = try Data(contentsOf: f.ledgerURL)
        let ledger = try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: ledgerBytes)
        #expect(
            ledgerBytes == (try HydrangeaShardStore.fullyEncodedLedger(ledger.normalized())),
            "\(step)")
        let headsBytes = try Data(contentsOf: f.headsURL)
        let heads = try JSONDecoder().decode([HydrangeaHead].self, from: headsBytes)
        let map = Dictionary(uniqueKeysWithValues: heads.map { (HydrangeaStoredHeadKey(head: $0), $0) })
        #expect(headsBytes == (try HydrangeaShardStore.fullyEncodedHeads(map)), "\(step)")
    }

    static func sameStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }
}
