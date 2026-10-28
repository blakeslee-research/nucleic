import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Incident S4 / M5 phase 1, failure side: what a reader and the next writer find after a
/// publication stops at each durable boundary, after a batch commit fails part-way, after a
/// metadata file is torn, after another writer replaced a file between transactions, and when the
/// metadata still needs the legacy writer-lane migration.
///
/// Phase 1 keeps whole-file JSON, so the publication boundaries are the two renames: before the
/// first (nothing changed), between them (ledger new, heads old — additive order), and after the
/// second. Process death at each is modeled by stopping the transaction at that rename through
/// the heads-write seam and then opening a fresh store over the files left behind;
/// `HydrangeaDurableFileWriterTests` covers death *inside* one replacement.
@Suite("Hydrangea shard metadata recovery")
struct HydrangeaShardMetadataRecoveryTests {
    private struct Killed: Error {}

    /// Every root the store must keep reachable: current heads plus every marked ledger root.
    private func requiredRoots(_ semantics: ShardMetadataFixture.DurableSemantics) -> Set<String> {
        Set(semantics.heads.map(\.manifestID)).union(semantics.ledger?.markedRootManifestIDs ?? [])
    }

    private func checkpointChain(
        _ f: ShardMetadataFixture
    ) async throws -> (setup: [HydrangeaHeadPublication], batch: [HydrangeaHeadPublication]) {
        let store = f.store()
        var roots: [HydrangeaHead] = []
        for seq in 1...4 {
            roots.append(try await f.put(
                store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: UInt64(seq)))
        }
        let t = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        func link(_ index: Int) -> HydrangeaHead {
            f.checkpoint(roots[index], retaining: (0..<index).map {
                f.retained(roots[$0], successor: roots[$0 + 1].manifestID)
            })
        }
        return ([.checkpoint(link(0))], [.checkpoint(link(1)), .advance(t), .checkpoint(link(2)), .checkpoint(link(3))])
    }

    // MARK: - Kill at every publication boundary

    @Test func deathAtEveryPublicationBoundaryOnlyOverPinsAndRetryConverges() async throws {
        let template = try ShardMetadataFixture()
        let chain = try await checkpointChain(template)
        _ = await template.store().publishHeads(chain.setup)
        let initial = try template.durable()

        let uninterrupted = try template.copy()
        #expect(await uninterrupted.store().publishHeads(chain.batch).allSatisfy { $0.isPublished })
        let final = try uninterrupted.durable()

        // Boundary 1: the ledger landed, the heads rename never happened.
        let torn = try template.copy()
        let tearing = torn.store(writeHeads: { _, _ in throw Killed() })
        let results = await tearing.publishHeads(chain.batch)
        #expect(results.allSatisfy { if case .failed = $0 { true } else { false } })
        let midway = try torn.durable()
        #expect(midway.heads == initial.heads)
        #expect(midway.ledger == final.ledger)
        // Over-pin only: everything either side needs is still a root.
        #expect(requiredRoots(midway).isSuperset(of: requiredRoots(initial)))
        #expect(requiredRoots(midway).isSuperset(of: requiredRoots(final).subtracting(final.heads.map(\.manifestID))))

        // A fresh process reads it strictly and the same batch, retried, converges.
        let reopened = torn.store()
        _ = try await reopened.strictWriterHeads(projectUUID: torn.project)
        _ = try await reopened.readRetentionLedger(project: torn.project)
        #expect(await reopened.publishHeads(chain.batch).allSatisfy { $0.isPublished })
        #expect(try torn.durable() == final)

        // Boundaries 0 and 2 are the two whole states; retrying the batch on the finished state
        // refuses every publication as stale and writes nothing.
        let finished = try uninterrupted.metadataIdentity()
        let retry = await uninterrupted.store().publishHeads(chain.batch)
        #expect(retry.allSatisfy { if case .rejected(HydrangeaStoreError.staleHead) = $0 { true } else { false } })
        #expect(try uninterrupted.metadataIdentity() == finished)
    }

    @Test func aFailedSecondTransactionLeavesTheFirstDurableAndTheRestUnattempted() async throws {
        let f = try ShardMetadataFixture()
        let writes = HeadWriteCounter(failOnCall: 2)
        let store = f.store(writeHeads: { try writes.write($0, to: $1) })
        let a = HydrangeaHead(
            key: .init(projectUUID: f.project, stream: .nativeTranscript, sessionID: "a"),
            manifestID: "a1", ownerGeneration: 1, snapshotSeq: 1)
        let b = HydrangeaHead(
            key: .init(projectUUID: f.otherProject, stream: .nativeTranscript, sessionID: "b"),
            manifestID: "b1", ownerGeneration: 1, snapshotSeq: 1)
        let c = HydrangeaHead(
            key: .init(projectUUID: f.project, stream: .nativeTranscript, sessionID: "c"),
            manifestID: "c1", ownerGeneration: 1, snapshotSeq: 1)
        // Seed the convenience caches so the failure has stale values to discard.
        _ = await store.heads(projectUUID: f.otherProject)
        let results = await store.publishHeads([.advance(a), .advance(b), .advance(c)])
        #expect(results[0].isPublished)
        guard case .failed = results[1], case .notAttempted = results[2] else {
            Issue.record("unexpected \(results.map(ShardMetadataFixture.describe))")
            return
        }
        #expect(await store.heads(projectUUID: f.project).count == 1)
        #expect(await store.heads(projectUUID: f.otherProject).isEmpty)
        // The caller retries the whole batch: the landed publication is now stale, the rest land.
        let retry = await store.publishHeads([.advance(a), .advance(b), .advance(c)])
        guard case .rejected(HydrangeaStoreError.staleHead) = retry[0] else {
            Issue.record("unexpected \(retry[0])")
            return
        }
        #expect(retry[1].isPublished && retry[2].isPublished)
        #expect(await store.heads(projectUUID: f.project).count == 2)
    }

    @Test func aFailedHeadsWriteDropsBothConvenienceCaches() async throws {
        let template = try ShardMetadataFixture()
        let chain = try await checkpointChain(template)
        _ = await template.store().publishHeads(chain.setup)
        let writes = HeadWriteCounter(failOnCall: 1)
        let store = template.store(writeHeads: { try writes.write($0, to: $1) })
        let headsBefore = await store.writerHeads(projectUUID: template.project)
        _ = await store.retentionLedger(project: template.project)
        let results = await store.publishHeads(chain.batch)
        #expect(results.allSatisfy { if case .failed = $0 { true } else { false } })
        // Heads: the old durable map. Ledger: the new durable file, not the cached predecessor.
        #expect(await store.writerHeads(projectUUID: template.project) == headsBefore)
        #expect(await store.retentionLedger(project: template.project)?.normalized()
            == (try template.durable().ledger))
    }

    // MARK: - Torn files

    @Test func aTornMetadataFileFailsEveryPublicationClosedAndWritesNothing() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let b = try await f.put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 2)
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        let next = f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)])
        for url in [f.headsURL, f.ledgerURL] {
            let good = try Data(contentsOf: url)
            let tail = good.prefix(good.count / 2)  // a torn tail, as a non-atomic writer leaves it
            try tail.write(to: url)
            let identity = try f.metadataIdentity()
            let results = await f.store().publishHeads([.checkpoint(next), .advance(f.bare(next))])
            #expect(results.allSatisfy { if case .rejected = $0 { true } else { false } })
            await #expect(throws: (any Error).self) { try await f.store().advanceHeadWithRetention(next) }
            #expect(try f.metadataIdentity() == identity)
            try good.write(to: url, options: .atomic)
        }
        #expect(await f.store().publishHeads([.checkpoint(next)])[0].isPublished)
    }

    @Test func anUnreadableLedgerIsLeftByteIdenticalExactlyAsSingleCallsLeaveIt() async throws {
        let template = try ShardMetadataFixture()
        let seed = template.store()
        let t1 = try await template.put(seed, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        let t2 = try await template.put(seed, stream: .nativeTranscript, sessionID: "s1", seq: 2)
        let root = try await template.put(seed, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let hist = try await template.put(seed, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        try await seed.advanceHead(t1)
        try FileManager.default.createDirectory(at: template.projectDir, withIntermediateDirectories: true)
        let garbage = Data("{\"v\":1,\"streams\":[".utf8)
        try garbage.write(to: template.ledgerURL)
        let ops: [HydrangeaHeadPublication] = [
            .advance(t2), .checkpoint(template.checkpoint(root, retaining: [])), .advance(hist),
        ]
        let single = try template.copy()
        var expected: [String] = []
        for op in ops { expected.append(await ShardMetadataFixture.singleCallOutcome(op, on: single.store())) }
        let batched = try template.copy()
        let results = await batched.store().publishHeads(ops)
        #expect(results.map(ShardMetadataFixture.describe) == expected)
        #expect(expected[0] == "published")
        #expect(try Data(contentsOf: batched.ledgerURL) == garbage)
        #expect(try batched.durable() == single.durable())
    }

    // MARK: - Cross-writer interference

    @Test func anotherWritersReplacementBetweenTransactionsIsNeverLost() async throws {
        let f = try ShardMetadataFixture()
        let external = HydrangeaHead(
            key: .init(projectUUID: f.project, stream: .nativeTranscript, sessionID: "external"),
            manifestID: "external-1", ownerGeneration: 1, snapshotSeq: 1)
        let interferer = Interferer(headsURL: f.headsURL, inject: external)
        let store = f.store(writeHeads: { try interferer.write($0, to: $1) })
        func head(_ project: UUID, _ session: String) -> HydrangeaHead {
            HydrangeaHead(
                key: .init(projectUUID: project, stream: .nativeTranscript, sessionID: session),
                manifestID: "\(session)-1", ownerGeneration: 1, snapshotSeq: 1)
        }
        // Warm every cache and the strict-load memo first: none of them may authorize the next write.
        _ = await store.writerHeads(projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let results = await store.publishHeads([
            .advance(head(f.project, "a")),  // txn 1 — another process rewrites heads.json after it
            .advance(head(f.otherProject, "x")),  // txn 2
            .advance(head(f.project, "b")),  // txn 3 — must start from the replaced file
        ])
        #expect(results.allSatisfy { $0.isPublished })
        let durable = try f.durable()
        #expect(durable.heads == [head(f.project, "a"), external, head(f.project, "b")])
        // A second store instance (another process) advancing in between is likewise kept.
        let other = f.store()
        try await other.advanceHead(head(f.project, "c"))
        try await store.advanceHead(head(f.project, "d"))
        #expect(try f.durable().heads.count == 5)
    }

    // MARK: - Legacy writer-lane migration

    @Test func legacyMetadataIsPublishedOneTransactionAtATimeExactlyAsSingleCalls() async throws {
        let template = try ShardMetadataFixture()
        let seed = template.store()
        let hist1 = try await template.put(seed, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        let hist2 = try await template.put(seed, stream: .history, sessionID: nil, owner: "writer-A", seq: 2, parent: hist1.manifestID)
        let root1 = try await template.put(seed, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let root2 = try await template.put(seed, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 2)
        let t1 = try await template.put(seed, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        // A pre-writer-lane heads.json (no ownerDeviceID) and a keyless ledger page for the root.
        let legacyHist = HydrangeaHead(key: hist1.key, manifestID: hist1.manifestID, ownerGeneration: 1, snapshotSeq: 1)
        let legacyRoot = HydrangeaHead(
            key: root1.key, manifestID: root1.manifestID, ownerGeneration: 1, snapshotSeq: 1,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([legacyHist, legacyRoot]).write(to: template.headsURL)
        let page = HydrangeaRetentionStreamLedger(
            key: root1.key, head: HydrangeaRetentionHeadStamp(root1), advertisedRoots: [])
        try encoder.encode(HydrangeaRetentionLedger(streams: [page])).write(to: template.ledgerURL)
        let ops: [HydrangeaHeadPublication] = [
            .advance(t1), .advance(hist2),
            .checkpoint(template.checkpoint(root2, retaining: [template.retained(root1, successor: root2.manifestID)])),
        ]

        let single = try template.copy()
        var expected: [String] = []
        var states: [ShardMetadataFixture.DurableSemantics] = []
        for op in ops {
            expected.append(await ShardMetadataFixture.singleCallOutcome(op, on: single.store()))
            states.append(try single.durable())
        }
        #expect(expected.allSatisfy { $0 == "published" })
        let batched = try template.copy()
        let batchStore = batched.store()
        let before = await batchStore.metadataCounters
        let results = await batchStore.publishHeads(ops)
        #expect(results.map(ShardMetadataFixture.describe) == expected)
        #expect(try batched.durable() == states.last)
        // The first publication went alone (its load migrated and wrote); with the migration done
        // the remaining two shared one snapshot again.
        let transactions = await batchStore.metadataCounters.transactions - before.transactions
        #expect(transactions == 2)
        let migrated = try #require(try batched.durable().ledger)
        #expect(migrated.streams.allSatisfy {
            !HydrangeaStoredHeadKey.isWriterDiscriminated($0.key) || $0.writerDeviceID != nil
        })
    }

    @Test func aMigrationThatOnlyChangesTheLedgerLeavesHeadsUntouched() async throws {
        let f = try ShardMetadataFixture()
        let seed = f.store()
        let root1 = try await f.put(seed, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: f.projectDir, withIntermediateDirectories: true)
        try encoder.encode([root1]).write(to: f.headsURL)
        let page = HydrangeaRetentionStreamLedger(
            key: root1.key, head: HydrangeaRetentionHeadStamp(root1), advertisedRoots: [])
        try encoder.encode(HydrangeaRetentionLedger(streams: [page])).write(to: f.ledgerURL)
        let headsBefore = try f.identity(f.headsURL)
        let ledgerBefore = try f.identity(f.ledgerURL)
        _ = try await f.store().strictWriterHeads(projectUUID: f.project)
        #expect(try f.identity(f.headsURL) == headsBefore)
        #expect(try f.identity(f.ledgerURL) != ledgerBefore)
        #expect(try f.durable().ledger?.streams.first?.writerDeviceID == "writer-A")
    }
}

/// Counts heads writes and fails exactly the `failOnCall`-th one (1-based) — a kill at the heads
/// rename of that transaction.
private final class HeadWriteCounter: @unchecked Sendable {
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

/// Writes heads normally, then — once, right after the first write to `headsURL` — replaces the
/// file as another process would, adding `inject`.
private final class Interferer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let headsURL: URL
    private let inject: HydrangeaHead

    init(headsURL: URL, inject: HydrangeaHead) {
        self.headsURL = headsURL
        self.inject = inject
    }

    func write(_ data: Data, to url: URL) throws {
        try HydrangeaDurableFileWriter.write(data, to: url)
        lock.lock()
        let fire = !done && url.standardizedFileURL == headsURL.standardizedFileURL
        if fire { done = true }
        lock.unlock()
        guard fire else { return }
        var heads = try JSONDecoder().decode([HydrangeaHead].self, from: data)
        heads.append(inject)
        try JSONEncoder().encode(heads).write(to: url, options: .atomic)
    }
}
