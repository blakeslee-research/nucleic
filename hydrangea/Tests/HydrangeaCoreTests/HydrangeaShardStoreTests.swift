import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §16 "Store": idempotent put, verify-on-write/read + quarantine, head
/// fencing, GC that never collects anything reachable, eviction as a directory drop.
@Suite("Hydrangea shard store")
struct HydrangeaShardStoreTests {
    private let projectUUID = UUID(uuidString: "0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    @Test func shippingGarbageCollectionModeIsOrphanOnlyByOwnerActivation() {
        // This pin makes any future mode change a deliberate, test-visible event.
        #expect(HydrangeaGarbageCollectionActivation.shippingMode == .orphanOnly)
    }

    private func makeStore(root: URL, keyKnown: Bool = true) -> HydrangeaShardStore {
        let held = keyKnown ? key : nil
        return HydrangeaShardStore(root: root, keyProvider: { _ in held })
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func backdateFiles(in root: URL, to stamp: Date) throws {
        let fm = FileManager.default
        for sub in try fm.subpathsOfDirectory(atPath: root.path) {
            let path = root.appendingPathComponent(sub).path
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { continue }
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        }
    }

    private func blobURL(root: URL, kind: String, id: String) -> URL {
        root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id)
    }

    /// Seal + put a payload as one shard; returns its ref.
    private func putShard(
        _ store: HydrangeaShardStore, payload: String
    ) async throws -> HydrangeaManifest.ShardRef {
        let sealed = try crypto.seal(Data(payload.utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return .init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))
    }

    /// Build, seal, and put a manifest; returns (id, manifest).
    @discardableResult
    private func putManifest(
        _ store: HydrangeaShardStore, stream: HydrangeaStreamKind, sessionID: String?,
        ownerDeviceID: String = "host-A", gen: UInt64, seq: UInt64,
        parent: String? = nil, shards: [HydrangeaManifest.ShardRef],
        keyGeneration: UInt64? = nil
    ) async throws -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream, sessionID: sessionID,
            ownerDeviceID: ownerDeviceID, ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: shards,
            createdAtMs: 1_752_000_000_000 + seq, keyGeneration: keyGeneration)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return (sealed.id, manifest)
    }

    // MARK: - Blob IO

    @Test func putRejectsIDMismatchAndStoresNothing() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let sealed = try crypto.seal(Data("mismatch".utf8))
        let wrongID = String(repeating: "0", count: 64)
        await #expect(throws: (any Error).self) {
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: wrongID, projectUUID: projectUUID)
        }
        #expect(await store.shard(id: wrongID, projectUUID: projectUUID) == nil)
        #expect(await store.shard(id: sealed.id, projectUUID: projectUUID) == nil)
    }

    @Test func corruptBlobIsQuarantinedOnRead() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let ref = try await putShard(store, payload: "will rot on disk")
        // Corrupt the stored file directly — a bit-rotted mirror.
        let file = root
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(ref.id.prefix(2)), isDirectory: true)
            .appendingPathComponent(ref.id)
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: file)

        // Read degrades to "doesn't have it" and moves the blob aside.
        #expect(await store.shard(id: ref.id, projectUUID: projectUUID) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let quarantined = root
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent("quarantine", isDirectory: true)
            .appendingPathComponent(ref.id)
        #expect(FileManager.default.fileExists(atPath: quarantined.path))
    }

    // MARK: - Heads

    @Test func headAdvanceEnforcesFencingAndPersists() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1")
        let head = { (gen: UInt64, seq: UInt64) in
            HydrangeaHead(key: streamKey, manifestID: "m-\(gen)-\(seq)", ownerGeneration: gen, snapshotSeq: seq)
        }
        try await store.advanceHead(head(1, 1))
        try await store.advanceHead(head(1, 2))  // same gen, higher seq: ok
        try await store.advanceHead(head(2, 1))  // higher gen, seq resets: ok

        // §10 rule — no exceptions: lower gen, equal (gen, seq), lower seq all refuse.
        for stale in [head(1, 99), head(2, 1), head(2, 0)] {
            await #expect(throws: (any Error).self) { try await store.advanceHead(stale) }
        }
        #expect(await store.heads(projectUUID: projectUUID)[streamKey]?.manifestID == "m-2-1")

        // Heads survive a store re-init (heads.json).
        let reopened = makeStore(root: root)
        #expect(await reopened.heads(projectUUID: projectUUID)[streamKey]?.snapshotSeq == 1)
        #expect(await reopened.heads(projectUUID: projectUUID)[streamKey]?.ownerGeneration == 2)
    }

    private func projectContentPair(
        _ store: HydrangeaShardStore, seq: UInt64, token: String,
        retaining previousRoot: HydrangeaHead? = nil
    ) async throws -> (history: HydrangeaHead, root: HydrangeaHead) {
        let tip = String(repeating: token.first ?? "a", count: 40)
        let historyManifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: nil,
            branch: "refs/heads/main", ownerDeviceID: "host-A", ownerGeneration: 1,
            snapshotSeq: seq, parentManifest: nil, branchTipSHA: tip,
            payloadKind: .gitPack, shards: [], createdAtMs: 1_752_000_100_000 + seq,
            historySegment: HydrangeaHistorySegment(
                captureID: "CAPTURE-\(token)", index: 0, count: 1, coverage: .full))
        let sealedHistory = try historyManifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedHistory.ciphertext, expectedID: sealedHistory.id,
            projectUUID: projectUUID)
        let history = historyManifest.head(manifestID: sealedHistory.id)

        let rootManifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .worktreeSnapshot, sessionID: nil,
            branch: "main", ownerDeviceID: "host-A", ownerGeneration: 1,
            snapshotSeq: seq, parentManifest: nil, branchTipSHA: tip,
            payloadKind: .gitPack, shards: [], createdAtMs: 1_752_000_200_000 + seq)
        let sealedRoot = try rootManifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedRoot.ciphertext, expectedID: sealedRoot.id,
            projectUUID: projectUUID)
        let bareRoot = rootManifest.head(manifestID: sealedRoot.id)
        let roots = previousRoot.map {
            [retainedRoot($0, successor: sealedRoot.id)]
        } ?? []
        return (history, checkpointHead(bareRoot, retaining: roots))
    }

    @Test func aStaleOrInvalidSecondHeadLeavesBothOldHeadsByteIdentical() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let old = try await projectContentPair(store, seq: 1, token: "a")
        try await store.advanceProjectContentHeads(history: old.history, root: old.root)
        let before = try Data(contentsOf: headsURL(root: root))
        let next = try await projectContentPair(
            store, seq: 2, token: "b", retaining: old.root)

        await #expect(throws: (any Error).self) {
            try await store.advanceProjectContentHeads(history: next.history, root: old.root)
        }
        #expect(try Data(contentsOf: headsURL(root: root)) == before)

        let invalidRoot = HydrangeaHead(
            key: next.root.key, manifestID: next.root.manifestID,
            ownerGeneration: next.root.ownerGeneration, snapshotSeq: next.root.snapshotSeq,
            retention: next.root.retention, ownerDeviceID: "host-B",
            keyGeneration: next.root.keyGeneration)
        await #expect(throws: (any Error).self) {
            try await store.advanceProjectContentHeads(
                history: next.history, root: invalidRoot)
        }
        #expect(try Data(contentsOf: headsURL(root: root)) == before)
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[HydrangeaStoredHeadKey(head: old.history)] == old.history)
        #expect(heads[HydrangeaStoredHeadKey(head: old.root)] == old.root)
    }

    @Test func concurrentProjectContentReadersSeeOnlyTheOldPairOrTheNewPair() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let old = try await projectContentPair(store, seq: 1, token: "a")
        try await store.advanceProjectContentHeads(history: old.history, root: old.root)
        let next = try await projectContentPair(
            store, seq: 2, token: "b", retaining: old.root)
        let oldMap = try await store.strictWriterHeads(projectUUID: projectUUID)

        async let commit: Void = store.advanceProjectContentHeads(
            history: next.history, root: next.root)
        async let firstRead = store.writerHeads(projectUUID: projectUUID)
        async let secondRead = store.writerHeads(projectUUID: projectUUID)
        let observations = await [firstRead, secondRead]
        try await commit
        let newMap = try await store.strictWriterHeads(projectUUID: projectUUID)

        for observed in [oldMap] + observations + [newMap] {
            #expect(observed == oldMap || observed == newMap)
            let history = observed[HydrangeaStoredHeadKey(head: old.history)]
            let root = observed[HydrangeaStoredHeadKey(head: old.root)]
            #expect((history == old.history) == (root == old.root))
            #expect((history == next.history) == (root == next.root))
        }
    }

    @Test func legacyProjectHeadAndRetentionPageMigrateAtomicallyToManifestWriter() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "legacy named migration")
        let (manifestID, manifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: nil,
            ownerDeviceID: "writer-A", gen: 4, seq: 7, shards: [shard], keyGeneration: 3)
        let legacy = HydrangeaHead(
            key: manifest.head(manifestID: manifestID).key, manifestID: manifestID,
            ownerGeneration: 4, snapshotSeq: 7, keyGeneration: 3)
        let projectDir = root.appendingPathComponent(projectUUID.uuidString)
        let headsURL = projectDir.appendingPathComponent("heads.json")
        try JSONEncoder().encode([legacy]).write(to: headsURL)
        var page = HydrangeaRetentionStreamLedger(key: legacy.key)
        page.head = HydrangeaRetentionHeadStamp(legacy)
        let ledgerURL = projectDir.appendingPathComponent("retention-roots.json")
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [page])).write(to: ledgerURL)

        let migrated = try await store.strictWriterHeads(projectUUID: projectUUID)
        let storedKey = HydrangeaStoredHeadKey(
            streamKey: legacy.key, writerDeviceID: "writer-A")
        #expect(migrated[storedKey]?.ownerDeviceID == "writer-A")
        #expect(migrated[storedKey]?.keyGeneration == 3)
        let durableHeads = try JSONDecoder().decode(
            [HydrangeaHead].self, from: Data(contentsOf: headsURL))
        #expect(durableHeads.map(\.ownerDeviceID) == ["writer-A"])
        let durableLedger = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL))
        #expect(durableLedger.streams.first?.writerDeviceID == "writer-A")
        #expect(durableLedger[storedKey]?.head?.manifestID == manifestID)
    }

    @Test func corruptLegacyWriterManifestBlocksMigrationAndLeavesHeadsUntouched() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "corrupt migration")
        let (manifestID, manifest) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 1, shards: [shard])
        let legacy = HydrangeaHead(
            key: manifest.head(manifestID: manifestID).key, manifestID: manifestID,
            ownerGeneration: 1, snapshotSeq: 1)
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let headsBytes = try JSONEncoder().encode([legacy])
        try headsBytes.write(to: headsURL)
        try Data("corrupt".utf8).write(
            to: blobURL(root: root, kind: "manifests", id: manifestID))

        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }
        await #expect(throws: (any Error).self) {
            try await store.advanceHead(HydrangeaHead(
                key: legacy.key, manifestID: "writer-b", ownerGeneration: 1,
                snapshotSeq: 1, ownerDeviceID: "writer-B"))
        }
        #expect(try Data(contentsOf: headsURL) == headsBytes)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
    }

    /// The fail-closed edge of the same migration, and the property that makes fail-closed
    /// survivable: it must be *reachable*, it must block mutation and collection rather than
    /// letting either proceed on a guess, and it must never rewrite the file it refused — a store
    /// that rewrote on the way out would destroy the evidence a later build needs to recover.
    /// Two named lanes on one stream, a headless page whose roots this member no longer holds:
    /// nothing proves the lane, and picking one would silently repoint a live pin.
    @Test func unprovableLegacyRetentionPageBlocksMutationAndCollectionWithoutRewriting()
        async throws
    {
        let root = try tempRoot()
        let seed = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let aShard = try await putShard(seed, payload: "fork A")
        let (aID, _) = try await putManifest(
            seed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 1, shards: [aShard])
        let bShard = try await putShard(seed, payload: "fork B")
        let (bID, _) = try await putManifest(
            seed, stream: .history, sessionID: nil, ownerDeviceID: "writer-B",
            gen: 1, seq: 1, shards: [bShard])
        let projectDir = root.appendingPathComponent(projectUUID.uuidString)
        let headsURL = projectDir.appendingPathComponent("heads.json")
        let headsBytes = try JSONEncoder().encode([
            HydrangeaHead(
                key: streamKey, manifestID: aID, ownerGeneration: 1, snapshotSeq: 1,
                ownerDeviceID: "writer-A"),
            HydrangeaHead(
                key: streamKey, manifestID: bID, ownerGeneration: 1, snapshotSeq: 1,
                ownerDeviceID: "writer-B"),
        ])
        try headsBytes.write(to: headsURL)
        let ledgerURL = projectDir.appendingPathComponent("retention-roots.json")
        let ledgerBytes = try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey,
                ledger: [
                    .init(
                        root: .init(
                            manifestID: String(repeating: "c", count: 64), ownerGeneration: 1,
                            snapshotSeq: 1, successorCheckpointManifestID: aID),
                        state: .active)
                ])
        ]))
        try ledgerBytes.write(to: ledgerURL)

        let store = makeStore(root: root)
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }
        await #expect(throws: (any Error).self) {
            try await store.advanceHead(HydrangeaHead(
                key: streamKey, manifestID: aID, ownerGeneration: 1, snapshotSeq: 2,
                ownerDeviceID: "writer-A"))
        }
        #expect(try Data(contentsOf: headsURL) == headsBytes)
        #expect(try Data(contentsOf: ledgerURL) == ledgerBytes)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .blockedHeadsUnreadable)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(try Data(contentsOf: ledgerURL) == ledgerBytes)

        // The stamped-page edge of the same file: a page linked to a head that lives in a named
        // lane may not stay in the unknown one, and refusing that is likewise inert on disk.
        let linkedRoot = try tempRoot()
        let linkedSeed = makeStore(root: linkedRoot)
        let linkedShard = try await putShard(linkedSeed, payload: "linked tip")
        let (linkedID, _) = try await putManifest(
            linkedSeed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 1, shards: [linkedShard])
        let linkedDir = linkedRoot.appendingPathComponent(projectUUID.uuidString)
        let linkedHead = HydrangeaHead(
            key: streamKey, manifestID: linkedID, ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A")
        try JSONEncoder().encode([linkedHead, HydrangeaHead(
            key: streamKey, manifestID: bID, ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-B")])
            .write(to: linkedDir.appendingPathComponent("heads.json"))
        let linkedLedgerURL = linkedDir.appendingPathComponent("retention-roots.json")
        let linkedLedgerBytes = try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey, head: HydrangeaRetentionHeadStamp(linkedHead))
        ]))
        try linkedLedgerBytes.write(to: linkedLedgerURL)

        // No key: nothing can be opened, so the stamped page follows the one head it is stamped
        // against into that head's lane — a link, not an attribution.
        let keyless = makeStore(root: linkedRoot, keyKnown: false)
        #expect(try await keyless.strictWriterHeads(projectUUID: projectUUID).count == 2)
        let followed = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: linkedLedgerURL))
        let followedPage = try #require(followed.streams.first)
        #expect(followedPage.writerDeviceID == "writer-A")
    }

    @Test func headAdvanceRejectsMalformedDurableHeadsWithoutEndangeringChains() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shardA = try await putShard(store, payload: "durable head A")
        let (manifestAID, manifestA) = try await putManifest(
            store, stream: .history, sessionID: "A", gen: 1, seq: 1, shards: [shardA])
        try await store.advanceHead(manifestA.head(manifestID: manifestAID))
        let shardB = try await putShard(store, payload: "durable head B")
        let (manifestBID, manifestB) = try await putManifest(
            store, stream: .history, sessionID: "B", gen: 1, seq: 1, shards: [shardB])
        try await store.advanceHead(manifestB.head(manifestID: manifestBID))

        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let malformed = Data("{malformed-existing-heads".utf8)
        try malformed.write(to: headsURL)
        let attempted = HydrangeaHead(
            key: .init(projectUUID: projectUUID, stream: .history, sessionID: "C"),
            manifestID: "manifest-C", ownerGeneration: 1, snapshotSeq: 1)

        await #expect(throws: (any Error).self) {
            try await store.advanceHead(attempted)
        }
        #expect(try Data(contentsOf: headsURL) == malformed)

        try backdateFiles(in: root, to: Date().addingTimeInterval(-49 * 3600))
        let report = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly)
        #expect(report.outcome == .blockedHeadsUnreadable)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.manifestBlob(id: manifestAID, projectUUID: projectUUID) != nil)
        #expect(await store.manifestBlob(id: manifestBID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: shardA.id, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: shardB.id, projectUUID: projectUUID) != nil)
    }

    @Test func failedHeadPersistenceDoesNotPublishUncommittedCacheState() async throws {
        let root = try tempRoot()
        let writer = HydrangeaHeadsWriteProbe()
        let store = HydrangeaShardStore(
            root: root,
            keyProvider: { [key] _ in key },
            writeHeads: { try writer.write($0, to: $1) })
        let makeHead = { (sessionID: String) in
            HydrangeaHead(
                key: .init(
                    projectUUID: projectUUID, stream: .history, sessionID: sessionID),
                manifestID: "manifest-\(sessionID)", ownerGeneration: 1, snapshotSeq: 1)
        }
        let headA = makeHead("A")
        let headB = makeHead("B")
        let uncommittedHead = makeHead("failed-C")
        let laterHead = makeHead("D")
        try await store.advanceHead(headA)
        try await store.advanceHead(headB)
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let durableBeforeFailure = try Data(contentsOf: headsURL)

        writer.failNextWrite()
        await #expect(throws: (any Error).self) {
            try await store.advanceHead(uncommittedHead)
        }
        #expect(try Data(contentsOf: headsURL) == durableBeforeFailure)
        let cachedAfterFailure = await store.heads(projectUUID: projectUUID)
        #expect(cachedAfterFailure[headA.key] == headA)
        #expect(cachedAfterFailure[headB.key] == headB)
        #expect(cachedAfterFailure[uncommittedHead.key] == nil)

        try await store.advanceHead(laterHead)
        let reopened = makeStore(root: root)
        let durableHeads = await reopened.heads(projectUUID: projectUUID)
        #expect(durableHeads.count == 3)
        #expect(durableHeads[headA.key] == headA)
        #expect(durableHeads[headB.key] == headB)
        #expect(durableHeads[laterHead.key] == laterHead)
        #expect(durableHeads[uncommittedHead.key] == nil)
    }

    // MARK: - GC

    /// A head roots its complete transitive chain. K retention is deliberately inactive in Stage 1.
    @Test func gcRetainsReachableAndSweepsTheRest() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shared = try await putShard(store, payload: "shared-across-manifests")

        var snapshotIDs: [String] = []
        var perManifestShards: [HydrangeaManifest.ShardRef] = []
        var parent: String?
        for seq in 1...12 {
            let own = try await putShard(store, payload: "snapshot-\(seq)")
            perManifestShards.append(own)
            let (id, manifest) = try await putManifest(
                store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: UInt64(seq),
                parent: parent, shards: [own, shared])
            snapshotIDs.append(id)
            parent = id
            if seq == 12 { try await store.advanceHead(manifest.head(manifestID: id)) }
        }
        let historyShard = try await putShard(store, payload: "history-pack")
        let (historyID, historyManifest) = try await putManifest(
            store, stream: .history, sessionID: "s1", gen: 1, seq: 1, shards: [historyShard])
        try await store.advanceHead(historyManifest.head(manifestID: historyID))

        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(snapshotManifestsPerChain: 8, sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        for id in snapshotIDs + [historyID] {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
        for ref in perManifestShards + [shared, historyShard] {
            #expect(await store.shard(id: ref.id, projectUUID: projectUUID) != nil)
        }
    }

    @Test func gcRootsEveryWriterLaneParentClosureAndSharedObject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shared = try await putShard(store, payload: "shared writer object")
        var allReachable: [(String, HydrangeaManifest.ShardRef)] = []
        for writer in ["writer-A", "writer-B"] {
            let baseShard = try await putShard(store, payload: "\(writer) base")
            let (baseID, _) = try await putManifest(
                store, stream: .history, sessionID: nil, ownerDeviceID: writer,
                gen: 1, seq: 1, shards: [baseShard, shared])
            let tipShard = try await putShard(store, payload: "\(writer) tip")
            let (tipID, tip) = try await putManifest(
                store, stream: .history, sessionID: nil, ownerDeviceID: writer,
                gen: 1, seq: 2, parent: baseID, shards: [tipShard, shared])
            try await store.advanceHead(tip.head(manifestID: tipID))
            allReachable.append(contentsOf: [(baseID, baseShard), (tipID, tipShard)])
        }
        let orphanShard = try await putShard(store, payload: "unreachable writer object")
        let (orphanID, _) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-C",
            gen: 1, seq: 1, shards: [orphanShard])
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)

        #expect(report.outcome == .completed)
        #expect((try await store.strictWriterHeads(projectUUID: projectUUID)).count == 2)
        for (manifestID, shard) in allReachable {
            #expect(await store.manifestBlob(id: manifestID, projectUUID: projectUUID) != nil)
            #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
        }
        #expect(await store.shard(id: shared.id, projectUUID: projectUUID) != nil)
        #expect(await store.manifestBlob(id: orphanID, projectUUID: projectUUID) == nil)
        #expect(await store.shard(id: orphanShard.id, projectUUID: projectUUID) == nil)
    }

    @Test func gcUnreadableHeadsBlockTheWholeProject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let orphan = try await putShard(store, payload: "survives unreadable heads")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
            shards: [orphan])
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        try Data("not-json".utf8).write(to: headsURL)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .blockedHeadsUnreadable)
        #expect(report.blockedReason == .init(code: .headsUnreadable))
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.manifestBlob(id: manifestID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: orphan.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcAgeFloorProtectsYoungBlobs() async throws {
        let store = makeStore(root: try tempRoot())
        // An orphan shard (no manifest references it) — but younger than the floor.
        let orphan = try await putShard(store, payload: "landed before its manifest")
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 48 * 3600),
            mode: .orphanOnly)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.shard(id: orphan.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcQuarantineUsesItsOwnFourteenDayFloor() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let old = try await putShard(store, payload: "old quarantine")
        let boundary = try await putShard(store, payload: "boundary quarantine")
        for ref in [old, boundary] {
            try Data("corrupt-\(ref.id)".utf8).write(
                to: blobURL(root: root, kind: "objects", id: ref.id))
            _ = await store.shard(id: ref.id, projectUUID: projectUUID)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = now.addingTimeInterval(-14 * 24 * 3600)
        let quarantine = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("objects/quarantine")
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff.addingTimeInterval(-1)],
            ofItemAtPath: quarantine.appendingPathComponent(old.id).path)
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff],
            ofItemAtPath: quarantine.appendingPathComponent(boundary.id).path)

        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(sweepMinAge: 0, quarantineMinAge: 14 * 24 * 3600),
            mode: .orphanOnly,
            now: now)

        #expect(report.quarantineFilesEligible == 1)
        #expect(report.quarantineFilesRemoved == 1)
        #expect(!FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(old.id).path))
        #expect(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(boundary.id).path))
    }

    // MARK: - Usage (§12 — what the Hydrangea Viewer reports)

    // MARK: - Retention shadow ledger (§10, Stage 2a)

    private func retentionLedgerURL(root: URL) -> URL {
        root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("retention-roots.json")
    }

    private func headsURL(root: URL) -> URL {
        root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("heads.json")
    }

    /// The head a checkpoint writes: the manifest's own head plus the assertion that it severed
    /// `roots` and still keeps them reachable.
    private func checkpointHead(
        _ head: HydrangeaHead, retaining roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, keyMissing: head.keyMissing,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots),
            ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
    }

    private func retainedRoot(
        _ head: HydrangeaHead, successor: String
    ) -> HydrangeaRetainedRestoreRoot {
        HydrangeaRetainedRestoreRoot(
            manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, successorCheckpointManifestID: successor)
    }

    /// A two-manifest chain plus a parentless checkpoint that severs it, with the checkpoint's
    /// retention naming the displaced head. Returns everything a retention test needs to assert on.
    private func makeCheckpointedStore(root: URL) async throws -> (
        store: HydrangeaShardStore, oldTip: String, oldBase: String, checkpoint: String,
        shards: [HydrangeaManifest.ShardRef], head: HydrangeaHead
    ) {
        let store = makeStore(root: root)
        let baseShard = try await putShard(store, payload: "severed base")
        let (baseID, _) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [baseShard])
        let tipShard = try await putShard(store, payload: "severed tip")
        let (tipID, tipManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2, parent: baseID,
            shards: [tipShard])
        try await store.advanceHead(tipManifest.head(manifestID: tipID))

        let checkpointShard = try await putShard(store, payload: "checkpoint payload")
        let (checkpointID, checkpointManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 3,
            shards: [checkpointShard])
        let head = checkpointHead(
            checkpointManifest.head(manifestID: checkpointID),
            retaining: [retainedRoot(tipManifest.head(manifestID: tipID), successor: checkpointID)])
        try await store.advanceHeadWithRetention(head)
        return (
            store, tipID, baseID, checkpointID, [baseShard, tipShard, checkpointShard], head
        )
    }

    /// The head *is* the licence, because it is the only part of a checkpoint another member ever
    /// sees. A checkpoint that pins the segment it severs in this member's ledger alone leaves
    /// every mirror free to reclaim it, so the transaction is refused rather than committed as a
    /// private promise.
    @Test func retentionCheckpointRefusesAnAssertionThatOmitsTheRootItSevers() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let nextShard = try await putShard(made.store, payload: "second checkpoint")
        let (nextID, nextManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 4,
            shards: [nextShard])
        let ledgerBefore = try #require(await made.store.retentionLedger(project: projectUUID))

        // Carries the first severed root forward, but says nothing about the head it displaces.
        await #expect(throws: (any Error).self) {
            try await made.store.advanceHeadWithRetention(
                checkpointHead(
                    nextManifest.head(manifestID: nextID),
                    retaining: [HydrangeaRetainedRestoreRoot(
                        manifestID: made.oldTip, ownerGeneration: 1, snapshotSeq: 2,
                        successorCheckpointManifestID: made.checkpoint)]))
        }
        // Nothing advanced and nothing was recorded: a refused transaction leaves no trace.
        #expect(await made.store.heads(projectUUID: projectUUID)[made.head.key] == made.head)
        #expect(await made.store.retentionLedger(project: projectUUID) == ledgerBefore)
    }

    /// The retirement lifecycle, which nothing but advertisement can start: a later head that
    /// stops naming a root has withdrawn the licence that pinned it, and one that names it again
    /// restores it. `advertisedRoots` is the head's declared set exactly — never a superset
    /// assembled locally, or what this member gossips and what it records would disagree about
    /// what it was asked to keep.
    @Test func aLaterHeadThatOmitsARootMakesItRetirementEligible() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let carried = HydrangeaRetainedRestoreRoot(
            manifestID: made.oldTip, ownerGeneration: 1, snapshotSeq: 2,
            successorCheckpointManifestID: made.checkpoint)

        // Checkpoint 2 carries the first root forward *and* names the head it severs.
        let secondShard = try await putShard(made.store, payload: "second checkpoint")
        let (secondID, secondManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 4,
            shards: [secondShard])
        let second = try await made.store.advanceHeadWithRetention(
            checkpointHead(
                secondManifest.head(manifestID: secondID),
                retaining: [carried, retainedRoot(made.head, successor: secondID)]))
        #expect(second.advertisedRoots == [made.oldTip, made.checkpoint])
        #expect(second.ledger.allSatisfy { $0.state == .active })

        // Checkpoint 3 drops both of them, keeping only what it severs itself.
        let thirdShard = try await putShard(made.store, payload: "third checkpoint")
        let (thirdID, thirdManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 5,
            shards: [thirdShard])
        let third = try await made.store.advanceHeadWithRetention(
            checkpointHead(
                thirdManifest.head(manifestID: thirdID),
                retaining: [
                    retainedRoot(secondManifest.head(manifestID: secondID), successor: thirdID)
                ]))
        #expect(third.advertisedRoots == [secondID])
        #expect(third.ledger.first { $0.root.manifestID == made.oldTip }?.state
            == .retirementEligible)
        #expect(third.ledger.first { $0.root.manifestID == made.checkpoint }?.state
            == .retirementEligible)
        #expect(third.ledger.first { $0.root.manifestID == secondID }?.state == .active)

        // Eligible is not collectable: Stage 2a still marks it, so nothing became a candidate.
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await made.store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)

        // Naming it again is newer evidence than the omission was.
        let fourthShard = try await putShard(made.store, payload: "fourth checkpoint")
        let (fourthID, fourthManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 6,
            shards: [fourthShard])
        let fourth = try await made.store.advanceHeadWithRetention(
            checkpointHead(
                fourthManifest.head(manifestID: fourthID),
                retaining: [
                    carried,
                    retainedRoot(thirdManifest.head(manifestID: thirdID), successor: fourthID),
                ]))
        #expect(fourth.advertisedRoots == [made.oldTip, thirdID])
        #expect(fourth.ledger.first { $0.root.manifestID == made.oldTip }?.state == .active)
        #expect(fourth.ledger.first { $0.root.manifestID == made.checkpoint }?.state
            == .retirementEligible)
    }

    /// A ledger this build cannot read is *unknown roots*, and unknown roots license nothing:
    /// every mode stops, and nothing on disk is touched.
    @Test func unreadableRetentionLedgerBlocksEveryModeWithZeroDeletions() async throws {
        let corpus: [(name: String, json: String)] = [
            ("malformed", "{not-json"),
            ("unknownVersion", #"{"v":99,"streams":[]}"#),
            (
                "duplicateStreamKey",
                """
                {"v":1,"streams":[\
                {"key":{"projectUUID":"0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0",\
                "stream":"history","sessionID":"s1"},"advertisedRoots":[],"ledger":[],\
                "legacyWriterGap":false},\
                {"key":{"projectUUID":"0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0",\
                "stream":"history","sessionID":"s1"},"advertisedRoots":[],"ledger":[],\
                "legacyWriterGap":false}]}
                """
            ),
            (
                "duplicateRoot",
                """
                {"v":1,"streams":[\
                {"key":{"projectUUID":"0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0",\
                "stream":"history","sessionID":"s1"},"advertisedRoots":[],"ledger":[\
                {"root":{"manifestID":"dup","ownerGeneration":1,"snapshotSeq":1,\
                "successorCheckpointManifestID":"c"},"state":"active"},\
                {"root":{"manifestID":"dup","ownerGeneration":1,"snapshotSeq":2,\
                "successorCheckpointManifestID":"c"},"state":"active"}],\
                "legacyWriterGap":false}]}
                """
            ),
            (
                "unknownRootState",
                """
                {"v":1,"streams":[\
                {"key":{"projectUUID":"0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0",\
                "stream":"history","sessionID":"s1"},"advertisedRoots":[],"ledger":[\
                {"root":{"manifestID":"r1","ownerGeneration":1,"snapshotSeq":1,\
                "successorCheckpointManifestID":"c"},"state":"someFutureState"}],\
                "legacyWriterGap":false}]}
                """
            ),
            (
                "foreignProject",
                """
                {"v":1,"streams":[\
                {"key":{"projectUUID":"11111111-2222-3333-4444-555555555555",\
                "stream":"history","sessionID":"s1"},"advertisedRoots":[],"ledger":[],\
                "legacyWriterGap":false}]}
                """
            ),
        ]

        for entry in corpus {
            let root = try tempRoot()
            let store = makeStore(root: root)
            let orphanShard = try await putShard(store, payload: "orphan under \(entry.name)")
            let (orphanID, _) = try await putManifest(
                store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
                shards: [orphanShard])
            try Data(entry.json.utf8).write(to: retentionLedgerURL(root: root))
            try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

            for mode in [HydrangeaGCMode.reportOnly, .orphanOnly] {
                let report = await store.collectGarbage(
                    project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: mode)
                #expect(
                    report.outcome == .blockedRetentionLedgerUnreadable,
                    "\(entry.name) in \(mode)")
                #expect(report.blockedReason == .init(code: .retentionLedgerUnreadable))
                #expect(report.manifestFilesRemoved == 0)
                #expect(report.shardFilesRemoved == 0)
            }
            #expect(await store.manifestBlob(id: orphanID, projectUUID: projectUUID) != nil)
            #expect(await store.shard(id: orphanShard.id, projectUUID: projectUUID) != nil)
            // The corrupt file is evidence, not garbage: nothing rewrote or removed it.
            #expect(try Data(contentsOf: retentionLedgerURL(root: root))
                == Data(entry.json.utf8))
        }
    }

    // MARK: - GC full mode (spec §7.3 rule 1, Stage 2b — capability-gated planner, ships dark)

    /// One node of the fixture graph, kept alongside the store so a test can state what the
    /// closure of a root *is* without asking the code under test.
    private struct GCGraphNode: Sendable {
        var parent: String?
        var shards: [String]
    }

    /// One worktree stream shaped the way the snapshotter shapes them: a run of checkpoint
    /// segments, oldest first, each severed from the last by a parentless checkpoint. Segment
    /// sizes stay far inside `HydrangeaSnapshotter.checkpointSegmentDepth` (32), so these are
    /// short versions of real chains rather than a different shape.
    private struct GCSegmentedStream: Sendable {
        /// Manifest ids, oldest segment first, oldest manifest first within each segment.
        var segments: [[String]]
        /// The severed tips, oldest first — exactly the roots the ledger pins.
        var boundaryRoots: [String]
        var head: HydrangeaHead
        var nodes: [String: GCGraphNode]
    }

    /// A deterministic LCG. `Date.now` and the system RNG are both off limits in the property
    /// test: it has to fail identically on every host and every run, and a Darwin-only source
    /// would not survive into the convergence twin.
    private struct GCSeededRandom {
        private var state: UInt64
        init(seed: UInt64) { state = seed | 1 }
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 17
        }
        mutating func int(_ range: ClosedRange<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
        mutating func bool(_ percent: Int) -> Bool { int(0...99) < percent }
    }

    private func fullModePolicy(
        version: Int = HydrangeaHeadRetention.version,
        k: Int = 8,
        devices: [String] = ["device-A"],
        localDeviceID: String = "host-A",
        fleetSnapshotAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        rosterDigest: String? = nil,
        project: HydrangeaGCFullModePolicy.Lifecycle = .active,
        sessions: [String: HydrangeaGCFullModePolicy.Lifecycle] = ["s1": .active]
    ) -> HydrangeaGCFullModePolicy {
        HydrangeaGCFullModePolicy(
            retainedRootFormatVersion: version,
            fleetSnapshotAt: fleetSnapshotAt,
            rosterDigest: rosterDigest
                ?? HydrangeaGCFullModePolicy.rosterDigest(for: devices),
            applicableDeviceIDs: devices,
            localDeviceID: localDeviceID,
            projectLifecycle: project,
            sessionLifecycles: sessions.keys.sorted().map {
                .init(sessionID: $0, lifecycle: sessions[$0] ?? .unknown)
            },
            snapshotManifestsPerChain: k)
    }

    /// The blob ids this project actually holds, by kind. A report's account of itself is only
    /// worth as much as the directory it claims to describe.
    private func storedIDs(root: URL, kind: String) throws -> Set<String> {
        let dir = root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent(kind, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return [] }
        var ids = Set<String>()
        for sub in try fm.subpathsOfDirectory(atPath: dir.path) {
            let path = dir.appendingPathComponent(sub).path
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { continue }
            ids.insert((sub as NSString).lastPathComponent)
        }
        return ids
    }

    private func storedBlobIDs(root: URL) throws -> Set<String> {
        try storedIDs(root: root, kind: "manifests").union(storedIDs(root: root, kind: "objects"))
    }

    /// Build a segmented worktree stream. Every segment after the first opens with a parentless
    /// checkpoint that severs the previous segment's tip and carries every earlier root forward,
    /// and every head inside a segment re-declares the same set — which is what a real producer
    /// does, and what keeps `legacyWriterGap` clear. A bare advance over a retention-bearing
    /// stamp is exactly the thing that raises the gap, so tests that want one raise it on purpose
    /// afterwards rather than getting one by accident here.
    @discardableResult
    private func makeSegmentedWorktreeStream(
        _ store: HydrangeaShardStore,
        sessionID: String? = "s1",
        ownerDeviceID: String = "host-A",
        gen: UInt64 = 1,
        segments sizes: [Int],
        firstSeq: UInt64 = 1,
        sharedShards: [HydrangeaManifest.ShardRef] = []
    ) async throws -> GCSegmentedStream {
        var seq = firstSeq
        var built: [[String]] = []
        var boundaries: [String] = []
        var carried: [HydrangeaRetainedRestoreRoot] = []
        var nodes: [String: GCGraphNode] = [:]
        var head: HydrangeaHead?
        for (segment, size) in sizes.enumerated() {
            var ids: [String] = []
            for position in 0..<size {
                var refs = [try await putShard(
                    store, payload: "\(sessionID ?? "project")/g\(gen)/s\(seq)")]
                refs.append(contentsOf: sharedShards)
                let parent = position == 0 ? nil : ids.last
                let (id, manifest) = try await putManifest(
                    store, stream: .worktreeSnapshot, sessionID: sessionID,
                    ownerDeviceID: ownerDeviceID, gen: gen, seq: seq, parent: parent,
                    shards: refs)
                nodes[id] = GCGraphNode(parent: parent, shards: refs.map(\.id))
                let plain = manifest.head(manifestID: id)
                if position == 0, segment > 0, let previous = head {
                    carried.append(retainedRoot(previous, successor: id))
                    boundaries.append(previous.manifestID)
                    let checkpoint = checkpointHead(plain, retaining: carried)
                    try await store.advanceHeadWithRetention(checkpoint)
                    head = checkpoint
                } else {
                    // Every head carries the assertion, including the empty one the first
                    // manifest of a stream makes. A *bare* advance over a stamped page is the
                    // legacy-writer signature and raises the sticky gap — which is what the gap
                    // test wants and what every other test here must not trip over by accident.
                    let carrying = checkpointHead(plain, retaining: carried)
                    try await store.advanceHead(carrying)
                    head = carrying
                }
                ids.append(id)
                seq += 1
            }
            built.append(ids)
        }
        return GCSegmentedStream(
            segments: built, boundaryRoots: boundaries, head: try #require(head), nodes: nodes)
    }

    /// Full mode's admission gate. Every refusal here is decided before a single blob is read, so
    /// each one is provably zero-deletion, and the unauthorized case keeps the exact outcome it
    /// carried before a planner existed at all.
    @Test func gcFullModeRefusesEveryPolicyItCannotActOnAsWritten() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        try await makeSegmentedWorktreeStream(store, segments: [2, 2, 2, 2])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let retention = HydrangeaRetention(sweepMinAge: 3600)
        let blobsBefore = try storedBlobIDs(root: root)
        let ledgerBefore = try #require(await store.retentionLedger(project: projectUUID))

        let unauthorized = await store.collectGarbage(
            project: projectUUID, policy: retention, mode: .full, now: now)
        #expect(unauthorized.outcome == .blockedRetentionCapability)
        #expect(unauthorized.blockedReason?.code == .retentionCapabilityUnavailable)
        #expect(unauthorized.fullMode?.status == .blockedFleetCapability)
        #expect(unauthorized.manifestFilesEligible == 0)

        let refusals: [(
            policy: HydrangeaGCFullModePolicy,
            code: HydrangeaGCBlockedReason.Code,
            status: HydrangeaGCFullModeDetail.Status
        )] = [
            (fullModePolicy(version: HydrangeaHeadRetention.version + 1),
             .retentionFormatVersionUnsupported, .blockedHeadVocabulary),
            (fullModePolicy(k: 0), .retentionCoverageUnsatisfiable, .blockedCheckpointCoverage),
            (fullModePolicy(devices: []), .retentionFleetScopeEmpty, .blockedFleetCapability),
            (fullModePolicy(rosterDigest: "not-the-roster"),
             .retentionFleetRosterDigestMismatch, .blockedFleetCapability),
            (fullModePolicy(fleetSnapshotAt: now.addingTimeInterval(
                -HydrangeaGCFullModePolicy.fullModePolicyMaxAge - 1)),
             .retentionFleetSnapshotStale, .blockedFleetCapability),
            (fullModePolicy(project: .archived), .retentionProjectLifecycleUnknown,
             .blockedLifecycle),
            (fullModePolicy(project: .unknown), .retentionProjectLifecycleUnknown,
             .blockedLifecycle),
        ]
        for refusal in refusals {
            let report = await store.collectGarbage(
                project: projectUUID, policy: retention, mode: .full, now: now,
                fullModePolicy: refusal.policy)
            #expect(report.outcome == .blockedRetentionMetadata)
            #expect(report.blockedReason?.code == refusal.code)
            #expect(report.fullMode?.status == refusal.status)
            #expect(report.manifestFilesEligible == 0)
            #expect(report.manifestFilesRemoved == 0)
            #expect(report.shardFilesRemoved == 0)
        }

        // A refused pass leaves the store exactly as it found it — nothing deleted, and no root
        // moved even one step towards being deletable.
        #expect(try storedBlobIDs(root: root) == blobsBefore)
        #expect(await store.retentionLedger(project: projectUUID) == ledgerBefore)
    }

    /// §7.3 rule 1 bounds *manifests per chain*, so the live segment's own manifests are restore
    /// points: a segment already holding K needs no boundary root at all, and a shorter one keeps
    /// boundary roots newest-first until K is covered. K = 8, three severed boundaries, and a
    /// live segment of 7, then 8, then 9.
    @Test func gcFullModeRetiresOnlyTheBoundaryRootsKCoverageReleases() async throws {
        for (liveDepth, survivingRoots) in [(7, 1), (8, 0), (9, 0)] {
            let root = try tempRoot()
            let store = makeStore(root: root)
            let built = try await makeSegmentedWorktreeStream(
                store, segments: [2, 2, 2, liveDepth])
            #expect(built.boundaryRoots.count == 3)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

            let report = await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
                mode: .full, now: now, fullModePolicy: fullModePolicy())
            #expect(report.outcome == .completed)
            let detail = try #require(report.fullMode)
            #expect(detail.status == .ready)
            #expect(detail.checkpointSegments == (liveDepth == 7 ? 2 : 1))
            #expect(detail.currentHeadRoots == 1)
            // Whatever the live segment cannot cover is made up out of boundary roots, so the
            // protected count lands on K exactly, at all three depths.
            #expect(detail.kProtectedManifests == 8)

            let retired = built.segments.prefix(3 - survivingRoots)
            let kept = built.segments.suffix(1 + survivingRoots)
            let ledger = try #require(await store.retentionLedger(project: projectUUID))
            let page = try #require(ledger[built.head.key])
            #expect(Set(page.ledger.filter { $0.state == .retired }.map(\.root.manifestID))
                == Set(built.boundaryRoots.prefix(3 - survivingRoots)))
            let expectedAdvertised = Set(built.boundaryRoots.suffix(survivingRoots))
            #expect(Set(page.advertisedRoots) == expectedAdvertised)
            let committedHead = try #require(
                await store.heads(projectUUID: projectUUID)[built.head.key])
            let committedRetention = try #require(committedHead.retention)
            #expect(Set(committedRetention.retainedRestoreRoots.map(\.manifestID))
                == expectedAdvertised)

            for id in retired.flatMap({ $0 }) {
                #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) == nil)
                for shard in built.nodes[id]?.shards ?? [] {
                    #expect(await store.shard(id: shard, projectUUID: projectUUID) == nil)
                }
            }
            for id in kept.flatMap({ $0 }) {
                #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
                for shard in built.nodes[id]?.shards ?? [] {
                    #expect(await store.shard(id: shard, projectUUID: projectUUID) != nil)
                }
            }
            let released = retired.reduce(0) { $0 + $1.count }
            #expect(report.manifestFilesRemoved == released)
            #expect(report.shardFilesRemoved == released)
            #expect(detail.fullManifestFilesEligible == released)
            #expect(detail.fullShardFilesEligible == released)
            #expect(detail.fullManifestBytesEligible > 0 || released == 0)
            #expect(detail.fullShardBytesEligible > 0 || released == 0)
        }
    }

    /// A folded peer head is immutable local evidence, not an assertion this device may shorten.
    /// Treating it as local would create different bytes for the same tuple on different members.
    @Test func gcFullModeNeverRetiresOrRewritesAPeerAuthoredWorktreeHead() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let built = try await makeSegmentedWorktreeStream(
            store, ownerDeviceID: "peer-B", segments: [2, 2, 2, 8])
        let headsBefore = try Data(contentsOf: headsURL(root: root))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy(localDeviceID: "host-A"))

        #expect(report.outcome == .completed)
        #expect(report.fullMode?.status == .ready)
        #expect(report.fullMode?.checkpointSegments == 0)
        #expect(report.fullMode?.permanentRoots == built.boundaryRoots.count)
        #expect(report.manifestFilesRemoved == 0)
        #expect(try Data(contentsOf: headsURL(root: root)) == headsBefore)
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(try #require(ledger[built.head.key]).ledger.allSatisfy { $0.state != .retired })
    }

    /// The actual two-file tear window: retirement writes heads first. A heads failure therefore
    /// cannot retire the ledger, both caches are invalidated, and the next pass derives the same
    /// plan from disk before completing it.
    @Test func gcFullModeHeadsFailureDuringRetirementLeavesOnlyOverRetention() async throws {
        struct Torn: Error {}
        let root = try tempRoot()
        let built = try await makeSegmentedWorktreeStream(
            makeStore(root: root), segments: [2, 2, 2, 8])
        let headsBefore = try Data(contentsOf: headsURL(root: root))
        let ledgerBefore = try Data(contentsOf: retentionLedgerURL(root: root))
        let held = key
        let tearing = HydrangeaShardStore(
            root: root, keyProvider: { _ in held }, writeHeads: { _, _ in throw Torn() })
        // Seed both caches so the failure has stale values it must actively discard.
        _ = await tearing.heads(projectUUID: projectUUID)
        _ = await tearing.retentionLedger(project: projectUUID)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

        let first = await tearing.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy())
        #expect(first.outcome == .blockedRetentionMetadata)
        #expect(first.blockedReason?.code == .retentionTransitionFailed)
        #expect(first.fullMode?.status == .blockedRetentionLedger)
        #expect(first.manifestFilesRemoved == 0)
        #expect(try Data(contentsOf: headsURL(root: root)) == headsBefore)
        #expect(try Data(contentsOf: retentionLedgerURL(root: root)) == ledgerBefore)
        let durableLedger = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self,
            from: Data(contentsOf: retentionLedgerURL(root: root)))
        #expect(try #require(durableLedger[built.head.key]).ledger
            .allSatisfy { $0.state != .retired })

        // Direct disk changes must be visible through both convenience APIs now. If either cache
        // survived the failed transaction, these reads would return the pre-transaction values.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var probeHeads = try JSONDecoder().decode([HydrangeaHead].self, from: headsBefore)
        probeHeads = probeHeads.map { head in
            HydrangeaHead(
                key: head.key, manifestID: head.manifestID,
                ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                keyMissing: true, retention: head.retention)
        }
        try encoder.encode(probeHeads).write(to: headsURL(root: root), options: .atomic)
        var probeLedger = durableLedger
        var probePage = try #require(probeLedger[built.head.key])
        probePage.legacyWriterGap = true
        probeLedger.upsert(probePage)
        try encoder.encode(probeLedger.normalized()).write(
            to: retentionLedgerURL(root: root), options: .atomic)
        #expect(await tearing.heads(projectUUID: projectUUID)[built.head.key]?.keyMissing == true)
        #expect(await tearing.retentionLedger(project: projectUUID)?[built.head.key]?
            .legacyWriterGap == true)
        try headsBefore.write(to: headsURL(root: root), options: .atomic)
        try ledgerBefore.write(to: retentionLedgerURL(root: root), options: .atomic)

        let reopened = makeStore(root: root)
        let second = await reopened.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy())
        #expect(second.outcome == .completed)
        #expect(second.manifestFilesRemoved == 6)
        #expect(second.fullMode?.checkpointSegments == first.fullMode?.checkpointSegments)
        #expect(second.fullMode?.kProtectedManifests == first.fullMode?.kProtectedManifests)
        #expect(second.fullMode?.retainedRestoreRoots == first.fullMode?.retainedRestoreRoots)
        let completedLedger = try #require(await reopened.retentionLedger(project: projectUUID))
        #expect(Set(try #require(completedLedger[built.head.key]).ledger
            .filter { $0.state == .retired }.map(\.root.manifestID))
            == Set(built.boundaryRoots))
    }

    /// Three hundred random graphs from a fixed seed: one or two sessions, chains of varying
    /// depth, checkpoint boundaries, generation handovers, a shard shared across a whole stream,
    /// archived and unknown lifecycles, legacy writer gaps, and loose orphans. The assertion is
    /// exact set equality in both directions, which is the only form that catches both failures at
    /// once: nothing in the closure of a head, permanent root, or coverage-required root may ever
    /// be released, and nothing structural retirement genuinely freed may survive — so the
    /// planner cannot buy safety by declining to collect.
    @Test func gcFullModeReleasesExactlyWhatStructuralRetirementFrees() async throws {
        var rng = GCSeededRandom(seed: 0x5EED_1234_ABCD_0001)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for iteration in 0..<300 {
            let root = try tempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = makeStore(root: root)
            let shippedShape = iteration.isMultiple(of: 10)
            let k = shippedShape ? 8 : rng.int(2...6)
            var lifecycles: [String: HydrangeaGCFullModePolicy.Lifecycle] = [:]
            var nodes: [String: GCGraphNode] = [:]
            var headIDs: [String] = []
            var survivingRootIDs: [String] = []
            var releasedRootIDs: [String] = []
            var orphanManifestIDs: [String] = []

            for index in 0..<rng.int(1...2) {
                let sessionID = "s\(iteration)-\(index)"
                let pool = [try await putShard(store, payload: "shared-\(sessionID)")]
                var sizes = (0..<rng.int(1...4)).map { _ in rng.int(1...3) }
                if shippedShape, index == 0 { sizes[sizes.count - 1] = rng.int(8...12) }
                let built = try await makeSegmentedWorktreeStream(
                    store, sessionID: sessionID, segments: sizes, sharedShards: pool)
                nodes.merge(built.nodes) { lhs, _ in lhs }
                headIDs.append(built.head.manifestID)

                let lifecycle: HydrangeaGCFullModePolicy.Lifecycle =
                    rng.bool(20) ? (rng.bool(50) ? .archived : .unknown) : .active
                lifecycles[sessionID] = lifecycle

                let handedOver = rng.bool(20)
                var gapped = false
                if handedOver {
                    // A parentless generation-2 checkpoint makes every generation-1 root
                    // permanent, including the displaced generation-1 head itself.
                    let takeover = try await putShard(store, payload: "takeover-\(sessionID)")
                    let (takeoverID, takeoverManifest) = try await putManifest(
                        store, stream: .worktreeSnapshot, sessionID: sessionID, gen: 2, seq: 1,
                        shards: [takeover])
                    var carried = built.head.retention?.retainedRestoreRoots ?? []
                    carried.append(retainedRoot(built.head, successor: takeoverID))
                    try await store.advanceHeadWithRetention(checkpointHead(
                        takeoverManifest.head(manifestID: takeoverID), retaining: carried))
                    nodes[takeoverID] = GCGraphNode(parent: nil, shards: [takeover.id])
                    headIDs[headIDs.count - 1] = takeoverID
                    survivingRootIDs.append(contentsOf: carried.map(\.manifestID))
                } else if rng.bool(15) {
                    let bare = try await putShard(store, payload: "legacy-\(sessionID)")
                    let (bareID, bareManifest) = try await putManifest(
                        store, stream: .worktreeSnapshot, sessionID: sessionID, gen: 1, seq: 900,
                        parent: built.head.manifestID, shards: [bare])
                    try await store.advanceHead(bareManifest.head(manifestID: bareID))
                    nodes[bareID] = GCGraphNode(
                        parent: built.head.manifestID, shards: [bare.id])
                    headIDs[headIDs.count - 1] = bareID
                    gapped = true
                }

                if handedOver {
                    // Already classified above: generation-1 roots never compete for generation
                    // 2's local K bound.
                } else if gapped || lifecycle != .active {
                    // Three separate reasons a stream plans nothing at all; all of them mean
                    // every root it owns stays exactly where it is.
                    survivingRootIDs.append(contentsOf: built.boundaryRoots)
                } else {
                    var needed = max(0, k - (sizes.last ?? 0))
                    var keep = 0
                    for segmentSize in sizes.dropLast().reversed() where needed > 0 {
                        keep += 1
                        needed = max(0, needed - segmentSize)
                    }
                    survivingRootIDs.append(contentsOf: built.boundaryRoots.suffix(keep))
                    releasedRootIDs.append(contentsOf:
                        built.boundaryRoots.prefix(built.boundaryRoots.count - keep))
                }
            }

            // Orphans are created after the ledger exists on purpose: a manifest present at the
            // moment of adoption would be pinned `legacyPreserved` forever, which is a different
            // property than the one under test.
            for orphan in 0..<rng.int(0...2) {
                let shard = try await putShard(store, payload: "orphan-\(iteration)-\(orphan)")
                let (id, _) = try await putManifest(
                    store, stream: .history, sessionID: "detached-\(orphan)", gen: 1, seq: 1,
                    shards: [shard])
                nodes[id] = GCGraphNode(parent: nil, shards: [shard.id])
                orphanManifestIDs.append(id)
            }

            func closure(_ id: String) -> Set<String> {
                var reached = Set<String>()
                var cursor: String? = id
                while let current = cursor, nodes[current] != nil,
                      reached.insert(current).inserted {
                    cursor = nodes[current]?.parent
                }
                return reached
            }
            var expectedManifests = Set<String>()
            for id in headIDs + survivingRootIDs { expectedManifests.formUnion(closure(id)) }
            var expectedShards = Set<String>()
            for id in expectedManifests { expectedShards.formUnion(nodes[id]?.shards ?? []) }
            var allowedRemovedManifests = Set(orphanManifestIDs)
            for id in releasedRootIDs { allowedRemovedManifests.formUnion(closure(id)) }
            let allManifests = Set(nodes.keys)
            #expect(allManifests.subtracting(expectedManifests) == allowedRemovedManifests)
            #expect(allowedRemovedManifests.isDisjoint(with: expectedManifests))
            var allShards = Set<String>()
            for node in nodes.values { allShards.formUnion(node.shards) }

            try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
            let report = await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
                mode: .full, now: now,
                fullModePolicy: fullModePolicy(k: k, sessions: lifecycles))
            #expect(report.outcome == .completed)
            #expect(report.deletionFailures == 0)
            let storedManifests = try storedIDs(root: root, kind: "manifests")
            let storedShards = try storedIDs(root: root, kind: "objects")
            #expect(storedManifests == expectedManifests)
            #expect(storedShards == expectedShards)
            #expect(allManifests.subtracting(storedManifests) == allowedRemovedManifests)
            #expect(allShards.subtracting(storedShards)
                == allShards.subtracting(expectedShards))
        }
    }
}

private final class HydrangeaHeadsWriteProbe: @unchecked Sendable {
    struct Refusal: Error {}

    private let lock = NSLock()
    private var failNext = false
    private var writes: [Data] = []

    var writeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writes.count
    }

    func failNextWrite() {
        lock.lock()
        failNext = true
        lock.unlock()
    }

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        let shouldFail = failNext
        failNext = false
        if shouldFail {
            lock.unlock()
            throw Refusal()
        }
        writes.append(data)
        lock.unlock()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

@Suite("Hydrangea strict store inventory and reservations")
struct HydrangeaShardStoreInventoryTests {
    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-inventory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func store(_ root: URL) -> HydrangeaShardStore {
        HydrangeaShardStore(root: root, keyProvider: { _ in nil })
    }

    @Test func reservationsAreCollectivelyAtomicAndBookkept() async throws {
        let store = store(try tempRoot())
        guard case .admitted(let zero) = await store.reserve(
            bytes: 0, capBytes: 1, countedBytes: 100)
        else {
            Issue.record("zero-byte reservation was deferred")
            return
        }
        #expect(await store.outstandingReservedBytes() == 0)

        guard case .admitted(let first) = await store.reserve(
            bytes: 30, capBytes: 100, countedBytes: 10),
              case .admitted(let second) = await store.reserve(
                  bytes: 40, capBytes: 100, countedBytes: 10)
        else {
            Issue.record("reservations within the collective cap were deferred")
            return
        }
        let third = await store.reserve(bytes: 25, capBytes: 100, countedBytes: 10)
        #expect(third == .deferredDiskCap(requiredBytes: 25, availableBytes: 20))
        #expect(await store.outstandingReservedBytes() == 70)

        await store.release(first)
        guard case .admitted(let retried) = await store.reserve(
            bytes: 25, capBytes: 100, countedBytes: 10)
        else {
            Issue.record("released capacity was not reusable")
            return
        }
        await store.commit(second)
        await store.release(retried)
        await store.release(zero)
        #expect(await store.outstandingReservedBytes() == 0)

        guard case .admitted(let unlimited) = await store.reserve(
            bytes: UInt64.max, capBytes: nil, countedBytes: UInt64.max)
        else {
            Issue.record("nil cap did not admit")
            return
        }
        #expect(await store.outstandingReservedBytes() == UInt64.max)
        await store.commit(unlimited)
        #expect(await store.outstandingReservedBytes() == 0)
    }
}
