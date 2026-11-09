import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Incident S4 / M5 phase 1: publication of `heads.json` and `retention-roots.json` reads one
/// strict snapshot per transaction, skips sort/encode/write for an unchanged file only after
/// validation, and batches already-available same-project publications without changing what any
/// single publication means. The differential tests drive the same publications through the
/// single-call entry points, through one `publishHeads` batch, and through one-publication
/// batches, and compare outcomes and durable semantics after every operation.
@Suite("Hydrangea shard metadata publication")
struct HydrangeaShardMetadataPublicationTests {

    // MARK: - Identical publication and semantic no-ops

    @Test func identicalPublicationIsValidatedAndWritesZeroMetadataBytes() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        let b = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 2, parent: a.manifestID)
        try await store.advanceHead(a)
        try await store.advanceHeadWithRetention(
            f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        let before = try f.metadataIdentity()
        let countersBefore = await store.metadataCounters

        // The exact durable head again: validation still runs and still refuses it as stale.
        await #expect(throws: HydrangeaStoreError.self) {
            try await store.advanceHead(f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        }
        let duplicateBatch = await store.publishHeads([
            .checkpoint(f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)])),
            .advance(b),
        ])
        #expect(duplicateBatch.allSatisfy { if case .rejected(HydrangeaStoreError.staleHead) = $0 { true } else { false } })
        // A present ledger and an already-agreeing reconcile are pure reads.
        _ = try await store.ensureRetentionLedger(project: f.project)
        _ = try await store.reconcileRetentionLedger(project: f.project)

        #expect(try f.metadataIdentity() == before)
        let counters = await store.metadataCounters
        #expect(counters.headsBytesWritten == countersBefore.headsBytesWritten)
        #expect(counters.ledgerBytesWritten == countersBefore.ledgerBytesWritten)
        #expect(counters.headsEncodes == countersBefore.headsEncodes)
        #expect(counters.ledgerEncodes == countersBefore.ledgerEncodes)
    }

    @Test func aPublicationThatLeavesTheLedgerUnchangedRewritesOnlyTheHeads() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        let b = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 2, parent: a.manifestID)
        try await store.advanceHead(a)
        try await store.advanceHeadWithRetention(
            f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        // A transcript stream has no ledger page: its advance changes heads.json only.
        let t = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        let ledgerBefore = try f.identity(f.ledgerURL)
        let headsBefore = try f.identity(f.headsURL)
        let countersBefore = await store.metadataCounters
        try await store.advanceHead(t)
        #expect(try f.identity(f.ledgerURL) == ledgerBefore)
        #expect(try f.identity(f.headsURL) != headsBefore)
        let counters = await store.metadataCounters
        #expect(counters.ledgerEncodes == countersBefore.ledgerEncodes)
        #expect(counters.headsEncodes == countersBefore.headsEncodes + 1)
        // At most one strict snapshot: heads read at most once, ledger read at most once. 1037 E:
        // here the checkpoint's commit seeded the memo, so the snapshot is served from it (none).
        #expect(counters.strictHeadsReads <= countersBefore.strictHeadsReads + 1)
        #expect(counters.strictLedgerReads <= countersBefore.strictLedgerReads + 1)
        #expect(counters.strictHeadsReads == countersBefore.strictHeadsReads)
        #expect(counters.strictLedgerReads == countersBefore.strictLedgerReads)
    }

    @Test func adoptionWritesTheLedgerWithoutRewritingUnchangedHeads() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        try await store.advanceHead(a)
        #expect(!FileManager.default.fileExists(atPath: f.ledgerURL.path))
        let headsBefore = try f.identity(f.headsURL)
        let adopted = try await store.ensureRetentionLedger(project: f.project)
        #expect(try f.identity(f.headsURL) == headsBefore)
        #expect(try f.durable().ledger == adopted.normalized())
    }

    @Test func singlePublicationReadsEachFileAtMostOnce() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 1)
        let b = try await f.put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: 2)
        try await store.advanceHeadWithRetention(f.checkpoint(a, retaining: []))
        let before = await store.metadataCounters
        try await store.advanceHeadWithRetention(
            f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        let after = await store.metadataCounters
        // Before phase 1 a writer-discriminated checkpoint decoded the ledger three times. The
        // bound stays at most once each; 1037 E serves this one from the memo the first
        // checkpoint's commit seeded, so it reads neither file.
        #expect(after.strictHeadsReads - before.strictHeadsReads <= 1)
        #expect(after.strictLedgerReads - before.strictLedgerReads <= 1)
        #expect(after.strictHeadsReads == before.strictHeadsReads)
        #expect(after.strictLedgerReads == before.strictLedgerReads)
        #expect(after.memoSnapshots - before.memoSnapshots == 1)
        #expect(after.transactions - before.transactions == 1)
    }

    // MARK: - Differential: single calls vs. batches, after every operation

    @Test func batchedPublicationMatchesSequentialSemanticsAfterEveryOperation() async throws {
        let template = try ShardMetadataFixture()
        let script = try await template.differentialScript()
        let ops = script.publications

        // Reference: the single-call entry points, one at a time.
        let reference = try template.copy()
        let referenceStore = reference.store()
        var referenceOutcomes: [String] = []
        var referenceStates: [ShardMetadataFixture.DurableSemantics] = []
        for op in ops {
            referenceOutcomes.append(await ShardMetadataFixture.singleCallOutcome(op, on: referenceStore))
            referenceStates.append(try reference.durable())
        }
        // Every root state the scenario promises occurred at some point (a root active
        // mid-scenario is retired by a later checkpoint, so the final ledger alone never shows it).
        let finalLedger = try #require(referenceStates.last?.ledger)
        let states = Set(
            referenceStates.compactMap(\.ledger).flatMap { $0.streams.flatMap { $0.ledger.map(\.state) } })
        #expect(states.isSuperset(of: [.active, .retirementEligible, .legacyPreserved]))
        #expect(finalLedger.streams.contains { $0.legacyWriterGap })
        #expect(finalLedger.streams.contains { $0.writerDeviceID != nil })
        #expect(referenceOutcomes.contains { $0.hasPrefix("rejected") })

        // One-publication batches agree after every single operation.
        let stepped = try template.copy()
        let steppedStore = stepped.store()
        for (index, op) in ops.enumerated() {
            let result = await steppedStore.publishHeads([op])
            #expect(ShardMetadataFixture.describe(result[0]) == referenceOutcomes[index], "op \(index)")
            #expect(try stepped.durable() == referenceStates[index], "op \(index)")
        }

        // A batch of every prefix agrees with the reference at that point, outcome by outcome.
        for prefix in 1...ops.count {
            let batched = try template.copy()
            let results = await batched.store().publishHeads(Array(ops.prefix(prefix)))
            #expect(results.map(ShardMetadataFixture.describe) == Array(referenceOutcomes.prefix(prefix)), "prefix \(prefix)")
            #expect(try batched.durable() == referenceStates[prefix - 1], "prefix \(prefix)")
        }

        // The canonical bytes an old reader sees are identical, not merely equivalent.
        let whole = try template.copy()
        _ = await whole.store().publishHeads(ops)
        #expect(try Data(contentsOf: whole.headsURL) == Data(contentsOf: reference.headsURL))
        #expect(try Data(contentsOf: whole.ledgerURL) == Data(contentsOf: reference.ledgerURL))
    }

    @Test func aBatchCoalescesWritesButKeepsEveryDisplacedRoot() async throws {
        let template = try ShardMetadataFixture()
        let store = template.store()
        // Three successive checkpoints of one stream, published in one batch: the middle one is
        // displaced inside the batch and must still be retained exactly as if it had landed alone.
        var heads: [HydrangeaHead] = []
        for seq in 1...3 {
            heads.append(try await template.put(
                store, stream: .worktreeSnapshot, sessionID: nil, owner: "host-A", seq: UInt64(seq)))
        }
        let c1 = template.checkpoint(heads[0], retaining: [])
        let c2 = template.checkpoint(heads[1], retaining: [template.retained(heads[0], successor: heads[1].manifestID)])
        let c3 = template.checkpoint(heads[2], retaining: [
            template.retained(heads[0], successor: heads[1].manifestID),
            template.retained(heads[1], successor: heads[2].manifestID),
        ])
        let ops: [HydrangeaHeadPublication] = [.checkpoint(c1), .checkpoint(c2), .checkpoint(c3)]

        let sequential = try template.copy()
        for op in ops { _ = await ShardMetadataFixture.singleCallOutcome(op, on: sequential.store()) }
        let batched = try template.copy()
        let batchStore = batched.store()
        let before = await batchStore.metadataCounters
        let results = await batchStore.publishHeads(ops)
        let after = await batchStore.metadataCounters
        #expect(results.allSatisfy { $0.isPublished })
        #expect(try batched.durable() == sequential.durable())
        // Coalesced: one transaction, one heads replacement, one ledger replacement.
        #expect(after.transactions - before.transactions == 1)
        #expect(after.headsEncodes - before.headsEncodes == 1)
        #expect(after.ledgerEncodes - before.ledgerEncodes == 1)
        let ledger = try #require(try batched.durable().ledger)
        let marked = Set(ledger.markedRootManifestIDs)
        #expect(marked.isSuperset(of: [heads[0].manifestID, heads[1].manifestID]))
    }

    @Test func staleAndInvalidPublicationsInsideABatchAreRejectedAlone() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a1 = try await f.put(store, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        let a2 = try await f.put(store, stream: .history, sessionID: nil, owner: "writer-A", seq: 2, parent: a1.manifestID)
        let b1 = try await f.put(store, stream: .history, sessionID: nil, owner: "writer-B", seq: 1)
        let invalid = HydrangeaHead(
            key: a1.key, manifestID: "", ownerGeneration: 1, snapshotSeq: 3, ownerDeviceID: "writer-A")
        let results = await store.publishHeads([
            .advance(a2), .advance(a1), .advance(invalid), .advance(b1),
            .checkpoint(b1),  // no retention assertion: refused before any metadata is read
        ])
        #expect(results[0].isPublished)
        guard case .rejected(HydrangeaStoreError.staleHead(let current, _)) = results[1] else {
            Issue.record("a1 behind an earlier a2 in the same batch must be stale: \(results[1])")
            return
        }
        #expect(current == a2)
        #expect(ShardMetadataFixture.describe(results[2]).hasPrefix("rejected"))
        #expect(results[3].isPublished)
        guard case .rejected(HydrangeaStoreError.retentionRequired) = results[4] else {
            Issue.record("unexpected \(results[4])")
            return
        }
        let heads = try await store.strictWriterHeads(projectUUID: f.project)
        #expect(heads == [HydrangeaStoredHeadKey(head: a2): a2, HydrangeaStoredHeadKey(head: b1): b1])
    }

    @Test func aKeylessCopyOfANamedLaneIsRefusedInsideABatch() async throws {
        let f = try ShardMetadataFixture()
        let keyed = f.store()
        let named = try await f.put(keyed, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        let keyless = f.store(keyKnown: false)
        let bare = HydrangeaHead(
            key: named.key, manifestID: named.manifestID, ownerGeneration: 1, snapshotSeq: 1)
        let results = await keyless.publishHeads([.advance(named), .advance(bare)])
        #expect(results[0].isPublished)
        guard case .rejected(HydrangeaStoreError.staleHead) = results[1] else {
            Issue.record("keyless duplicate of a named lane must be refused: \(results[1])")
            return
        }
        // The same refusal the single-call path makes.
        await #expect(throws: HydrangeaStoreError.self) { try await keyless.advanceHead(bare) }
    }

    @Test func batchesAreBoundedAndNeverSpanProjects() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let count = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction * 2 + 5
        var ops: [HydrangeaHeadPublication] = []
        for index in 0..<count {
            ops.append(.advance(HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: f.project, stream: .nativeTranscript, sessionID: "s\(index)"),
                manifestID: "m\(index)", ownerGeneration: 1, snapshotSeq: 1)))
        }
        let other = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: f.otherProject, stream: .nativeTranscript, sessionID: "x"),
            manifestID: "other", ownerGeneration: 1, snapshotSeq: 1)
        ops.insert(.advance(other), at: 10)
        let before = await store.metadataCounters
        let results = await store.publishHeads(ops)
        let after = await store.metadataCounters
        #expect(results.allSatisfy { $0.isPublished })
        // [0,10) | other | the remaining count-10 in chunks of the bound.
        let bound = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
        let expected = 2 + (count - 10 + bound - 1) / bound
        #expect(after.transactions - before.transactions == expected)
        #expect(try await store.strictWriterHeads(projectUUID: f.project).count == count)
        #expect(try await store.strictWriterHeads(projectUUID: f.otherProject).count == 1)
    }

    // MARK: - Old-reader compatibility

    @Test func noOpPublicationLeavesFieldsANewerWriterAddedUntouched() async throws {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        try await store.advanceHead(a)
        _ = try await store.ensureRetentionLedger(project: f.project)
        // A newer build's extra key, which this build decodes away. A pure re-validation must not
        // strip it by re-encoding a file whose meaning did not change.
        var object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: f.headsURL)) as? [[String: Any]])
        object[0]["futureField"] = "kept"
        let edited = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try edited.write(to: f.headsURL, options: .atomic)
        _ = try await store.ensureRetentionLedger(project: f.project)
        _ = try await store.reconcileRetentionLedger(project: f.project)
        await #expect(throws: HydrangeaStoreError.self) { try await store.advanceHead(a) }
        #expect(try Data(contentsOf: f.headsURL) == edited)
        // And what this build does write is plain JSON any older reader decodes.
        let t = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        _ = await store.publishHeads([.advance(t)])
        let decoded = try JSONDecoder().decode([HydrangeaHead].self, from: Data(contentsOf: f.headsURL))
        #expect(Set(decoded) == [a, t])
        _ = try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: Data(contentsOf: f.ledgerURL))
    }
}

// MARK: - Shared fixture (used by the recovery suite too)

/// One store root holding sealed manifests for a project, plus helpers to read the durable
/// metadata back the way an old reader would: plain `JSONDecoder`, no store involved.
struct ShardMetadataFixture {
    let project = UUID(uuidString: "5A1E0000-0000-4000-8000-00000000D00D")!
    let otherProject = UUID(uuidString: "5A1E0000-0000-4000-8000-00000000BEEF")!
    let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8(31 - $0) }))
    let root: URL

    var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }
    var projectDir: URL { root.appendingPathComponent(project.uuidString, isDirectory: true) }
    var headsURL: URL { projectDir.appendingPathComponent("heads.json") }
    var ledgerURL: URL { projectDir.appendingPathComponent("retention-roots.json") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private init(root: URL) { self.root = root }

    /// An independent store root with byte-identical contents (so identical manifest IDs).
    func copy() throws -> ShardMetadataFixture {
        let other = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: root, to: other)
        return ShardMetadataFixture(root: other)
    }

    func store(
        keyKnown: Bool = true,
        writeHeads: (@Sendable (Data, URL) throws -> Void)? = nil
    ) -> HydrangeaShardStore {
        let held = keyKnown ? key : nil
        if let writeHeads {
            return HydrangeaShardStore(root: root, keyProvider: { _ in held }, writeHeads: writeHeads)
        }
        return HydrangeaShardStore(root: root, keyProvider: { _ in held })
    }

    /// Seal and store a manifest; returns its plain head.
    func put(
        _ store: HydrangeaShardStore, stream: HydrangeaStreamKind, sessionID: String?,
        owner: String = "host-A", gen: UInt64 = 1, seq: UInt64, parent: String? = nil,
        project: UUID? = nil
    ) async throws -> HydrangeaHead {
        let project = project ?? self.project
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: stream, sessionID: sessionID,
            ownerDeviceID: owner, ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: [],
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        return manifest.head(manifestID: sealed.id)
    }

    /// A paired, parentless project-content checkpoint for `owner` (history + root).
    func projectContentPair(
        _ store: HydrangeaShardStore, owner: String, seq: UInt64
    ) async throws -> (history: HydrangeaHead, root: HydrangeaHead) {
        let tip = String(repeating: "c", count: 40)
        let history = HydrangeaManifest(
            project: .init(uuid: project), stream: .history, sessionID: nil,
            branch: "refs/heads/main", ownerDeviceID: owner, ownerGeneration: 1,
            snapshotSeq: seq, parentManifest: nil, branchTipSHA: tip,
            payloadKind: .gitPack, shards: [], createdAtMs: 1_752_000_100_000 + seq,
            historySegment: HydrangeaHistorySegment(
                captureID: "CAPTURE-\(owner)-\(seq)", index: 0, count: 1, coverage: .full))
        let sealedHistory = try history.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedHistory.ciphertext, expectedID: sealedHistory.id, projectUUID: project)
        let rootManifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .worktreeSnapshot, sessionID: nil,
            branch: "main", ownerDeviceID: owner, ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: nil, branchTipSHA: tip, payloadKind: .gitPack, shards: [],
            createdAtMs: 1_752_000_200_000 + seq)
        let sealedRoot = try rootManifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedRoot.ciphertext, expectedID: sealedRoot.id, projectUUID: project)
        return (
            history.head(manifestID: sealedHistory.id),
            checkpoint(rootManifest.head(manifestID: sealedRoot.id), retaining: []))
    }

    func checkpoint(
        _ head: HydrangeaHead, retaining roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, keyMissing: head.keyMissing,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots),
            ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
    }

    func bare(_ head: HydrangeaHead) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, ownerDeviceID: head.ownerDeviceID,
            keyGeneration: head.keyGeneration)
    }

    func retained(_ head: HydrangeaHead, successor: String) -> HydrangeaRetainedRestoreRoot {
        HydrangeaRetainedRestoreRoot(
            manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, successorCheckpointManifestID: successor)
    }

    // MARK: Durable observation

    struct FileIdentity: Equatable {
        let inode: UInt64
        let size: UInt64
    }

    func identity(_ url: URL) throws -> FileIdentity? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return FileIdentity(
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0)
    }

    /// Both files' identities: every write this store makes is a rename, which changes the inode.
    func metadataIdentity() throws -> [FileIdentity?] {
        [try identity(headsURL), try identity(ledgerURL)]
    }

    /// The durable meaning of both files: heads as a set, ledger canonicalized. Equal values mean
    /// every reader — this build's strict loader or an older plain decoder — sees the same state.
    struct DurableSemantics: Equatable, CustomStringConvertible {
        var heads: Set<HydrangeaHead>
        var ledger: HydrangeaRetentionLedger?
        var unreadable: [String] = []

        var description: String {
            "heads: \(heads.count) ledger: \(ledger?.streams.count ?? -1) unreadable: \(unreadable)"
        }
    }

    func durable() throws -> DurableSemantics {
        var semantics = DurableSemantics(heads: [], ledger: nil)
        if FileManager.default.fileExists(atPath: headsURL.path) {
            do {
                semantics.heads = Set(try JSONDecoder().decode(
                    [HydrangeaHead].self, from: Data(contentsOf: headsURL)))
            } catch { semantics.unreadable.append("heads") }
        }
        if FileManager.default.fileExists(atPath: ledgerURL.path) {
            do {
                semantics.ledger = try JSONDecoder().decode(
                    HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL)).normalized()
            } catch { semantics.unreadable.append("ledger") }
        }
        return semantics
    }

    // MARK: Differential scenario

    struct Script {
        var publications: [HydrangeaHeadPublication]
    }

    /// One publication sequence that walks every retained-root state (active, retirement
    /// eligible, legacy preserved by adoption), the legacy writer gap, rehydration, writer
    /// lanes, a project-content pair, and every refusal (stale, invalid, unknown root, severed
    /// root undeclared, missing assertion). Manifests are sealed once here, so every copy of
    /// this fixture holds byte-identical blobs.
    func differentialScript() async throws -> Script {
        let store = self.store()
        let s1a = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        let s1b = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 2, parent: s1a.manifestID)
        let s1c = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 3)
        let s1d = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 4, parent: s1c.manifestID)
        let s1e = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 5)
        let s1f = try await put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 6, parent: s1e.manifestID)
        let t1 = try await put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        let t2 = try await put(store, stream: .nativeTranscript, sessionID: "s1", seq: 2, parent: t1.manifestID)
        let rootA1 = try await put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 1)
        let rootA2 = try await put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: 2)
        let rootB1 = try await put(store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-B", seq: 1)
        let histA1 = try await put(store, stream: .history, sessionID: nil, owner: "writer-A", seq: 1)
        let histB1 = try await put(store, stream: .history, sessionID: nil, owner: "writer-B", seq: 1)
        let pair = try await projectContentPair(store, owner: "writer-P", seq: 1)
        let unknownRoot = HydrangeaRetainedRestoreRoot(
            manifestID: String(repeating: "d", count: 64), ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: s1e.manifestID)
        let s1cRetention = [retained(s1b, successor: s1c.manifestID)]
        return Script(publications: [
            .advance(s1a),
            .advance(s1b),
            .advance(s1b),  // the identical head again: stale
            .advance(t1),
            .checkpoint(checkpoint(s1c, retaining: s1cRetention)),  // adopts; s1b active
            .advance(bare(s1c)),  // stale (same position) even without the field
            .advance(checkpoint(s1d, retaining: s1cRetention)),  // wire truth carried forward
            .advance(t2),
            .checkpoint(checkpoint(s1e, retaining: [
                retained(s1d, successor: s1e.manifestID), unknownRoot,
            ])),  // retentionRootUnknown
            .checkpoint(checkpoint(s1e, retaining: [])),  // severedRootUndeclared
            .checkpoint(checkpoint(s1e, retaining: [retained(s1d, successor: s1e.manifestID)])),  // s1b eligible
            .advance(histA1),
            .advance(histB1),
            .checkpoint(checkpoint(rootA1, retaining: [])),
            .advance(bare(rootB1)),
            .checkpoint(checkpoint(rootA2, retaining: [retained(rootA1, successor: rootA2.manifestID)])),
            .advance(HydrangeaHead(key: t2.key, manifestID: "", ownerGeneration: 1, snapshotSeq: 9)),  // invalid
            .checkpoint(bare(s1f)),  // retentionRequired
            .projectContentPair(history: pair.history, root: pair.root),
            .advance(bare(s1f)),  // newer than the stamp with no assertion: legacy writer gap
        ])
    }

    static func singleCallOutcome(
        _ publication: HydrangeaHeadPublication, on store: HydrangeaShardStore
    ) async -> String {
        do {
            switch publication {
            case .advance(let head): try await store.advanceHead(head)
            case .checkpoint(let head): try await store.advanceHeadWithRetention(head)
            case .projectContentPair(let history, let root):
                try await store.advanceProjectContentHeads(history: history, root: root)
            }
            return "published"
        } catch {
            return "rejected: \(error)"
        }
    }

    static func describe(_ result: HydrangeaHeadPublicationResult) -> String {
        switch result {
        case .published: "published"
        case .rejected(let error): "rejected: \(error)"
        case .failed(let error): "failed: \(error)"
        case .notAttempted: "notAttempted"
        }
    }
}
