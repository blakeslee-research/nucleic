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

    // MARK: Memo-served snapshot

    // MARK: Incremental heads encode

    // MARK: Process-wide summary

    // MARK: Ledger writes (1037 K)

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

    // MARK: Helpers

    static func stamp(_ session: String, _ seq: UInt64) -> HydrangeaRetentionHeadStamp {
        HydrangeaRetentionHeadStamp(
            manifestID: "m-\(session)-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }

}
