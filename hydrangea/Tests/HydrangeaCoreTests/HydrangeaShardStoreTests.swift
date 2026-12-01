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

    @Test func putAndGetRoundTrip() async throws {
        let store = makeStore(root: try tempRoot())
        let ref = try await putShard(store, payload: "hello shards")
        let blob = await store.shard(id: ref.id, projectUUID: projectUUID)
        #expect(blob != nil)
        #expect(try crypto.open(blob!) == Data("hello shards".utf8))
        #expect(await store.hasShard(id: ref.id, projectUUID: projectUUID))
    }

    @Test func putIsIdempotent() async throws {
        let store = makeStore(root: try tempRoot())
        let sealed = try crypto.seal(Data("twice".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        // Second put of the same ID: no throw, still readable.
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        #expect(await store.shard(id: sealed.id, projectUUID: projectUUID) != nil)
    }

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

    @Test func projectContentHeadsAreIndependentWriterLanesWithNonArbitraryProjection() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let headA = HydrangeaHead(
            key: streamKey, manifestID: "writer-a-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A", keyGeneration: 2)
        let headB = HydrangeaHead(
            key: streamKey, manifestID: "writer-b-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-B", keyGeneration: 3)
        try await store.advanceHead(headA)
        #expect(await store.heads(projectUUID: projectUUID)[streamKey] == headA)
        try await store.advanceHead(headB)

        let keyA = HydrangeaStoredHeadKey(head: headA)
        let keyB = HydrangeaStoredHeadKey(head: headB)
        var writerHeads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(writerHeads == [keyA: headA, keyB: headB])
        #expect(await store.heads(projectUUID: projectUUID)[streamKey] == nil)
        #expect(try await store.strictHeads(projectUUID: projectUUID)[streamKey] == nil)
        let suppliedDigest = try await store.writerHeadsDigest(of: writerHeads)
        let durableDigest = try await store.headsDigest(project: projectUUID)
        #expect(suppliedDigest == durableDigest)
        #expect(try await store.writerHeadsDigest(of: [keyB: headB, keyA: headA])
            == suppliedDigest)
        #expect(try await store.writerHeadsDigest(of: [keyA: headA]) != suppliedDigest)
        let durableHeads = try JSONDecoder().decode(
            [HydrangeaHead].self,
            from: Data(contentsOf: root.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json")))
        #expect(durableHeads.map(\.ownerDeviceID) == ["writer-A", "writer-B"])
        #expect(try await makeStore(root: root).strictWriterHeads(
            projectUUID: projectUUID).count == 2)

        let headA2 = HydrangeaHead(
            key: streamKey, manifestID: "writer-a-2", ownerGeneration: 1, snapshotSeq: 2,
            ownerDeviceID: "writer-A", keyGeneration: 2)
        try await store.advanceHead(headA2)
        let conflictA2 = HydrangeaHead(
            key: streamKey, manifestID: "writer-a-conflict", ownerGeneration: 1, snapshotSeq: 2,
            ownerDeviceID: "writer-A", keyGeneration: 2)
        await #expect(throws: (any Error).self) { try await store.advanceHead(conflictA2) }
        writerHeads = await store.writerHeads(projectUUID: projectUUID)
        #expect(writerHeads[keyA] == headA2)
        #expect(writerHeads[keyB] == headB)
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

    @Test func projectContentHeadPairCommitsInOneHeadMapReplacement() async throws {
        let root = try tempRoot()
        let writer = HydrangeaHeadsWriteProbe()
        let store = HydrangeaShardStore(
            root: root, keyProvider: { [key] _ in key },
            writeHeads: { try writer.write($0, to: $1) })
        let pair = try await projectContentPair(store, seq: 1, token: "a")

        try await store.advanceProjectContentHeads(history: pair.history, root: pair.root)

        #expect(writer.writeCount == 1)
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[HydrangeaStoredHeadKey(head: pair.history)] == pair.history)
        #expect(heads[HydrangeaStoredHeadKey(head: pair.root)] == pair.root)
        let replacement = try #require(writer.lastWrite)
        let durable = try Data(contentsOf: headsURL(root: root))
        #expect(replacement == durable)
        #expect(try JSONDecoder().decode([HydrangeaHead].self, from: durable).count == 2)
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

    @Test func aFailureAfterRetentionWriteCanOnlyOverRetainAndPublishesNeitherHead() async throws {
        let root = try tempRoot()
        let writer = HydrangeaHeadsWriteProbe()
        let store = HydrangeaShardStore(
            root: root, keyProvider: { [key] _ in key },
            writeHeads: { try writer.write($0, to: $1) })
        let old = try await projectContentPair(store, seq: 1, token: "a")
        try await store.advanceProjectContentHeads(history: old.history, root: old.root)
        let before = try Data(contentsOf: headsURL(root: root))
        let next = try await projectContentPair(
            store, seq: 2, token: "b", retaining: old.root)

        writer.failNextWrite()
        await #expect(throws: HydrangeaHeadsWriteProbe.Refusal.self) {
            try await store.advanceProjectContentHeads(history: next.history, root: next.root)
        }

        #expect(try Data(contentsOf: headsURL(root: root)) == before)
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[HydrangeaStoredHeadKey(head: old.history)] == old.history)
        #expect(heads[HydrangeaStoredHeadKey(head: old.root)] == old.root)
        let ledger = try #require(await store.readRetentionLedger(project: projectUUID))
        #expect(ledger[HydrangeaStoredHeadKey(head: old.root)]?.ledger.contains(where: {
            $0.root.manifestID == old.root.manifestID
        }) == true)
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

    @Test func failedLegacyMigrationHeadWriteLeavesOnlyTheWriterLedgerAhead() async throws {
        let root = try tempRoot()
        let writer = HydrangeaHeadsWriteProbe()
        let store = HydrangeaShardStore(
            root: root, keyProvider: { [key] _ in key },
            writeHeads: { try writer.write($0, to: $1) })
        let shard = try await putShard(store, payload: "migration transaction")
        let (manifestID, manifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: nil,
            ownerDeviceID: "writer-A", gen: 1, seq: 1, shards: [shard])
        let legacy = HydrangeaHead(
            key: manifest.head(manifestID: manifestID).key, manifestID: manifestID,
            ownerGeneration: 1, snapshotSeq: 1)
        let projectDir = root.appendingPathComponent(projectUUID.uuidString)
        let headsURL = projectDir.appendingPathComponent("heads.json")
        let legacyBytes = try JSONEncoder().encode([legacy])
        try legacyBytes.write(to: headsURL)
        let page = HydrangeaRetentionStreamLedger(
            key: legacy.key, head: HydrangeaRetentionHeadStamp(legacy))
        let ledgerURL = projectDir.appendingPathComponent("retention-roots.json")
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [page])).write(to: ledgerURL)

        writer.failNextWrite()
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }
        #expect(try Data(contentsOf: headsURL) == legacyBytes)
        let aheadLedger = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL))
        #expect(aheadLedger.streams.first?.writerDeviceID == "writer-A")

        // The failed write leaves exactly the crash window the additive order is designed around:
        // ledger ahead, heads behind. Recovery is not a repair pass — the next strict load
        // recomputes the whole migration from the durable heads file and writes both files again,
        // so the tear converges instead of persisting. (The prospective head a mutation hands to
        // the load participates in that computation but is never itself persisted here, which is
        // why replaying the load twice is stable.)
        let namedKey = HydrangeaStoredHeadKey(streamKey: legacy.key, writerDeviceID: "writer-A")
        let recovered = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(recovered.count == 1)
        #expect(recovered[namedKey]?.ownerDeviceID == "writer-A")
        #expect(recovered[namedKey]?.manifestID == manifestID)
        #expect(try JSONDecoder().decode([HydrangeaHead].self, from: Data(contentsOf: headsURL))
            .map(\.ownerDeviceID) == ["writer-A"])
        let settled = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL))
        #expect(settled.streams.count == 1)
        #expect(settled.streams.first?.writerDeviceID == "writer-A")

        // A store that opens the settled files cold has nothing left to migrate and agrees.
        let reopened = makeStore(root: root)
        #expect(try await reopened.strictWriterHeads(projectUUID: projectUUID) == recovered)
        #expect(try Data(contentsOf: headsURL) != legacyBytes)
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

    @Test func keylessLegacyProjectHeadStaysAnUnknownLaneWithoutRewrite() async throws {
        let root = try tempRoot()
        let writer = makeStore(root: root)
        let shard = try await putShard(writer, payload: "unknown writer root")
        let (manifestID, manifest) = try await putManifest(
            writer, stream: .history, sessionID: nil, gen: 1, seq: 1, shards: [shard])
        let legacy = HydrangeaHead(
            key: manifest.head(manifestID: manifestID).key, manifestID: manifestID,
            ownerGeneration: 1, snapshotSeq: 1)
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let bytes = try JSONEncoder().encode([legacy])
        try bytes.write(to: headsURL)

        let keyless = makeStore(root: root, keyKnown: false)
        let held = await keyless.writerHeads(projectUUID: projectUUID)
        #expect(held[HydrangeaStoredHeadKey(streamKey: legacy.key)] == legacy)
        #expect(try Data(contentsOf: headsURL) == bytes)
        let named = HydrangeaHead(
            key: legacy.key, manifestID: "named-writer", ownerGeneration: 1,
            snapshotSeq: 1, ownerDeviceID: "writer-B")
        try await keyless.advanceHead(named)
        let both = await keyless.writerHeads(projectUUID: projectUUID)
        #expect(both.count == 2)
        #expect(both[HydrangeaStoredHeadKey(streamKey: legacy.key)] == legacy)
        #expect(both[HydrangeaStoredHeadKey(head: named)] == named)
        #expect(await keyless.heads(projectUUID: projectUUID)[legacy.key] == nil)
        let report = await keyless.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .skippedKeyMissing)
        #expect(await keyless.manifestBlob(id: manifestID, projectUUID: projectUUID) != nil)
    }

    @Test func ambiguousLegacyWriterMigrationBlocksAdvanceAndGarbageCollection() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let firstShard = try await putShard(store, payload: "ambiguous first")
        let (firstID, firstManifest) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 1, shards: [firstShard])
        let secondShard = try await putShard(store, payload: "ambiguous second")
        let (secondID, secondManifest) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 2, shards: [secondShard])
        let legacyHeads = [
            HydrangeaHead(
                key: firstManifest.head(manifestID: firstID).key, manifestID: firstID,
                ownerGeneration: 1, snapshotSeq: 1),
            HydrangeaHead(
                key: secondManifest.head(manifestID: secondID).key, manifestID: secondID,
                ownerGeneration: 1, snapshotSeq: 2),
        ]
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let bytes = try JSONEncoder().encode(legacyHeads)
        try bytes.write(to: headsURL)
        let attempted = HydrangeaHead(
            key: legacyHeads[0].key, manifestID: "new-writer", ownerGeneration: 1,
            snapshotSeq: 1, ownerDeviceID: "writer-B")

        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }
        await #expect(throws: (any Error).self) { try await store.advanceHead(attempted) }
        #expect(try Data(contentsOf: headsURL) == bytes)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .blockedHeadsUnreadable)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
    }

    /// A writer-less project head is resolved to the lane its manifest seals *before* anything
    /// durable keys off it. Left unresolved, one pass persists `(streamKey, nil)` and
    /// `(streamKey, "writer-A")` side by side for a single manifest owner — and that pair is
    /// permanent: the next strict load migrates the keyless entry onto the named one, collides on
    /// the duplicate key, and throws for the rest of the file's life, after which
    /// ``HydrangeaShardStore/writerHeads(projectUUID:)`` swallows the error and serves nothing.
    @Test func writerlessProjectHeadAdvancesIntoTheLaneItsManifestProves() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "lane resolved before the key is taken")
        let (manifestID, manifest) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 2, seq: 5, shards: [shard], keyGeneration: 1)
        let streamKey = manifest.head(manifestID: manifestID).key
        try await store.advanceHead(HydrangeaHead(
            key: streamKey, manifestID: manifestID, ownerGeneration: 2, snapshotSeq: 5))

        let named = HydrangeaStoredHeadKey(streamKey: streamKey, writerDeviceID: "writer-A")
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads.count == 1)
        #expect(heads[named]?.ownerDeviceID == "writer-A")
        // Both stamps come from the manifest, not from the advertisement: the head arrived with
        // neither field set.
        #expect(heads[named]?.keyGeneration == 1)
        #expect(heads[HydrangeaStoredHeadKey(streamKey: streamKey)] == nil)
        // Cold read of the same file — the whole point is that it still loads.
        #expect(try await makeStore(root: root).strictWriterHeads(
            projectUUID: projectUUID).count == 1)

        // With the key in hand an unresolvable head can only ever become a durable keyless lane
        // beside a named one, so it is refused at the door instead: no local manifest to prove it…
        await #expect(throws: (any Error).self) {
            try await store.advanceHead(HydrangeaHead(
                key: streamKey, manifestID: String(repeating: "a", count: 64),
                ownerGeneration: 2, snapshotSeq: 6))
        }
        // …and a manifest that does not describe the position claimed proves nothing either.
        let other = try await putShard(store, payload: "different position")
        let (otherID, _) = try await putManifest(
            store, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 2, seq: 7, shards: [other], keyGeneration: 1)
        await #expect(throws: (any Error).self) {
            try await store.advanceHead(HydrangeaHead(
                key: streamKey, manifestID: otherID, ownerGeneration: 2, snapshotSeq: 6))
        }
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID).count == 1)
    }

    /// The same rule seen from a member that cannot resolve anything: with no project key there is
    /// no manifest to open, so a writer-less head may still take the unknown lane — but only where
    /// it is genuinely a separately rooted fact. Once a named lane holds that very manifest, a
    /// keyless copy of it beside that lane is exactly the pair that bricks the file, so it is
    /// refused as stale rather than rooted a second time.
    @Test func unknownLaneIsRefusedWhenANamedLaneAlreadyHoldsThatManifest() async throws {
        let keyless = makeStore(root: try tempRoot(), keyKnown: false)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let named = HydrangeaHead(
            key: streamKey, manifestID: "writer-a-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A")
        try await keyless.advanceHead(named)

        await #expect(throws: (any Error).self) {
            try await keyless.advanceHead(HydrangeaHead(
                key: streamKey, manifestID: "writer-a-1", ownerGeneration: 1, snapshotSeq: 1))
        }
        #expect(await keyless.writerHeads(projectUUID: projectUUID)
            == [HydrangeaStoredHeadKey(head: named): named])

        // A head this store has no other account of stays a separately rooted fact.
        let independent = HydrangeaHead(
            key: streamKey, manifestID: "writer-b-1", ownerGeneration: 1, snapshotSeq: 1)
        try await keyless.advanceHead(independent)
        let both = await keyless.writerHeads(projectUUID: projectUUID)
        #expect(both.count == 2)
        #expect(both[HydrangeaStoredHeadKey(streamKey: streamKey)] == independent)
    }

    /// A legacy retention page's lane comes from a manifest or from nowhere. Counting lanes is not
    /// proof: "the only head on this stream right now" says nothing about who wrote the page, so a
    /// headless page is resolved from the roots it actually pins, and a page nothing proves stays
    /// in the unknown lane rather than being adopted by the lane standing next to it. Over-pinning
    /// a root is the safe direction; guessing an owner is not.
    @Test func headlessLegacyRetentionPageTakesItsLaneFromItsRootsOrStaysUnknown() async throws {
        let root = try tempRoot()
        let seed = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let liveShard = try await putShard(seed, payload: "live tip")
        let (liveID, _) = try await putManifest(
            seed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 2, shards: [liveShard])
        let rootShard = try await putShard(seed, payload: "severed root")
        let (rootID, _) = try await putManifest(
            seed, stream: .history, sessionID: nil, ownerDeviceID: "writer-B",
            gen: 1, seq: 1, shards: [rootShard])
        let projectDir = root.appendingPathComponent(projectUUID.uuidString)
        try JSONEncoder().encode([
            HydrangeaHead(
                key: streamKey, manifestID: liveID, ownerGeneration: 1, snapshotSeq: 2,
                ownerDeviceID: "writer-A")
        ]).write(to: projectDir.appendingPathComponent("heads.json"))
        let ledgerURL = projectDir.appendingPathComponent("retention-roots.json")
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey,
                ledger: [
                    .init(
                        root: .init(
                            manifestID: rootID, ownerGeneration: 1, snapshotSeq: 1,
                            successorCheckpointManifestID: liveID),
                        state: .active)
                ])
        ])).write(to: ledgerURL)

        // "writer-A" is the only lane on this stream, and the old count-the-candidates rule would
        // have handed it the page. The root the page pins was sealed by writer-B.
        _ = try await makeStore(root: root).strictWriterHeads(projectUUID: projectUUID)
        let migrated = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL))
        #expect(migrated.streams.count == 1)
        let provenPage = try #require(migrated.streams.first)
        #expect(provenPage.writerDeviceID == "writer-B")

        // A page whose roots this member no longer holds proves nothing, and the one lane beside
        // it is not evidence: it stays exactly where it is, still pinning what it pinned.
        let orphanRoot = try tempRoot()
        let orphanSeed = makeStore(root: orphanRoot)
        let orphanShard = try await putShard(orphanSeed, payload: "orphan tip")
        let (orphanLiveID, _) = try await putManifest(
            orphanSeed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 2, shards: [orphanShard])
        let orphanDir = orphanRoot.appendingPathComponent(projectUUID.uuidString)
        try JSONEncoder().encode([
            HydrangeaHead(
                key: streamKey, manifestID: orphanLiveID, ownerGeneration: 1, snapshotSeq: 2,
                ownerDeviceID: "writer-A")
        ]).write(to: orphanDir.appendingPathComponent("heads.json"))
        let orphanLedgerURL = orphanDir.appendingPathComponent("retention-roots.json")
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey,
                ledger: [
                    .init(
                        root: .init(
                            manifestID: String(repeating: "b", count: 64), ownerGeneration: 1,
                            snapshotSeq: 1, successorCheckpointManifestID: orphanLiveID),
                        state: .active)
                ])
        ])).write(to: orphanLedgerURL)

        _ = try await makeStore(root: orphanRoot).strictWriterHeads(projectUUID: projectUUID)
        let unresolved = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: orphanLedgerURL))
        let page = try #require(unresolved.streams.first)
        #expect(page.writerDeviceID == nil)
        #expect(page.ledger.count == 1)
    }

    /// A stamped page's own manifest — the head it was written against — can be absent from this
    /// member's store (a shard it never received) without proving anything about the writer, so it
    /// stays in the unknown lane and the rest of the project still loads. A manifest that IS
    /// present but corrupt is a different fact entirely and still fails the whole load closed.
    @Test func stampedLegacyRetentionPageWithAbsentManifestStaysUnknownButCorruptOneBlocks()
        async throws
    {
        let root = try tempRoot()
        let seed = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let liveShard = try await putShard(seed, payload: "live tip")
        let (liveID, _) = try await putManifest(
            seed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 1, shards: [liveShard])
        let projectDir = root.appendingPathComponent(projectUUID.uuidString)
        try JSONEncoder().encode([
            HydrangeaHead(
                key: streamKey, manifestID: liveID, ownerGeneration: 1, snapshotSeq: 1,
                ownerDeviceID: "writer-A")
        ]).write(to: projectDir.appendingPathComponent("heads.json"))
        let ledgerURL = projectDir.appendingPathComponent("retention-roots.json")
        let missingManifestID = String(repeating: "e", count: 64)
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey,
                head: HydrangeaRetentionHeadStamp(
                    manifestID: missingManifestID, ownerGeneration: 1, snapshotSeq: 9))
        ])).write(to: ledgerURL)

        // Absent stamped manifest: the page stays in the unknown lane, the project still loads.
        let heads = try await makeStore(root: root).strictWriterHeads(projectUUID: projectUUID)
        #expect(heads.count == 1)
        let migrated = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: ledgerURL))
        let page = try #require(migrated.streams.first)
        #expect(page.writerDeviceID == nil)

        // Present but corrupt: the same shape, now stamped against a manifest that IS on disk but
        // bit-rotted, still fails closed instead of silently adopting the unknown lane.
        let corruptRoot = try tempRoot()
        let corruptSeed = makeStore(root: corruptRoot)
        let corruptShard = try await putShard(corruptSeed, payload: "corrupt tip")
        let (corruptID, _) = try await putManifest(
            corruptSeed, stream: .history, sessionID: nil, ownerDeviceID: "writer-A",
            gen: 1, seq: 9, shards: [corruptShard])
        let corruptDir = corruptRoot.appendingPathComponent(projectUUID.uuidString)
        try JSONEncoder().encode([
            HydrangeaHead(
                key: streamKey, manifestID: liveID, ownerGeneration: 1, snapshotSeq: 1,
                ownerDeviceID: "writer-A")
        ]).write(to: corruptDir.appendingPathComponent("heads.json"))
        let corruptLedgerURL = corruptDir.appendingPathComponent("retention-roots.json")
        try JSONEncoder().encode(HydrangeaRetentionLedger(streams: [
            HydrangeaRetentionStreamLedger(
                key: streamKey,
                head: HydrangeaRetentionHeadStamp(
                    manifestID: corruptID, ownerGeneration: 1, snapshotSeq: 9))
        ])).write(to: corruptLedgerURL)
        let manifestFile = corruptDir
            .appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent(String(corruptID.prefix(2)), isDirectory: true)
            .appendingPathComponent(corruptID)
        var bytes = try Data(contentsOf: manifestFile)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: manifestFile)

        await #expect(throws: (any Error).self) {
            _ = try await makeStore(root: corruptRoot).strictWriterHeads(projectUUID: projectUUID)
        }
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

    @Test func writerEpochsPersistPerWriterAndRejectInvalidFilesAndOverflow() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        #expect(try await store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-A") == nil)
        #expect(try await store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-A", updatedAtMs: 10)
            .ownerGeneration == 1)
        #expect(try await store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-A", atLeast: 4,
            updatedAtMs: 11).ownerGeneration == 4)
        #expect(try await store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-A", atLeast: 2,
            updatedAtMs: 12).ownerGeneration == 4)
        #expect(try await store.incrementWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-B", updatedAtMs: 20)
            .ownerGeneration == 1)
        let reopened = makeStore(root: root)
        #expect(try await reopened.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-A")?.ownerGeneration == 4)
        #expect(try await reopened.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "writer-B")?.updatedAtMs == 20)

        let epochsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent(HydrangeaWriterEpochRecord.fileName)
        let invalidRecords = [
            HydrangeaWriterEpochRecord(
                projectUUID: UUID(), writerDeviceID: "writer-A",
                ownerGeneration: 1, updatedAtMs: 1),
            HydrangeaWriterEpochRecord(
                projectUUID: projectUUID, writerDeviceID: "",
                ownerGeneration: 1, updatedAtMs: 1),
            HydrangeaWriterEpochRecord(
                projectUUID: projectUUID, writerDeviceID: "writer-A",
                ownerGeneration: 0, updatedAtMs: 1),
        ]
        for invalid in invalidRecords {
            try JSONEncoder().encode([invalid]).write(to: epochsURL)
            await #expect(throws: (any Error).self) {
                _ = try await reopened.writerEpoch(
                    projectUUID: projectUUID, writerDeviceID: "writer-A")
            }
        }
        let duplicate = [
            HydrangeaWriterEpochRecord(
                projectUUID: projectUUID, writerDeviceID: "writer-A",
                ownerGeneration: 1, updatedAtMs: 1),
            HydrangeaWriterEpochRecord(
                projectUUID: projectUUID, writerDeviceID: "writer-A",
                ownerGeneration: 2, updatedAtMs: 2),
        ]
        try JSONEncoder().encode(duplicate).write(to: epochsURL)
        await #expect(throws: (any Error).self) {
            _ = try await reopened.writerEpoch(
                projectUUID: projectUUID, writerDeviceID: "writer-A")
        }
        let overflow = [HydrangeaWriterEpochRecord(
            projectUUID: projectUUID, writerDeviceID: "writer-A",
            ownerGeneration: .max, updatedAtMs: 3)]
        try JSONEncoder().encode(overflow).write(to: epochsURL)
        await #expect(throws: (any Error).self) {
            _ = try await reopened.incrementWriterEpoch(
                projectUUID: projectUUID, writerDeviceID: "writer-A", updatedAtMs: 4)
        }
        try Data("{".utf8).write(to: epochsURL)
        await #expect(throws: (any Error).self) {
            _ = try await reopened.writerEpoch(
                projectUUID: projectUUID, writerDeviceID: "writer-A")
        }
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

    @Test func headAdvanceCreatesFirstHeadsFileWhenGenuinelyAbsent() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        #expect(!FileManager.default.fileExists(atPath: headsURL.path))
        let first = HydrangeaHead(
            key: .init(projectUUID: projectUUID, stream: .history, sessionID: "first"),
            manifestID: "first-manifest", ownerGeneration: 1, snapshotSeq: 1)

        try await store.advanceHead(first)

        #expect(FileManager.default.fileExists(atPath: headsURL.path))
        let reopened = makeStore(root: root)
        #expect(await reopened.heads(projectUUID: projectUUID) == [first.key: first])
    }

    @Test func missingShardsListsExactlyTheAbsent() async throws {
        let store = makeStore(root: try tempRoot())
        let held = try await putShard(store, payload: "held")
        let absent = HydrangeaManifest.ShardRef(id: String(repeating: "a", count: 64), byteCount: 9)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, ownerDeviceID: "h",
            ownerGeneration: 1, snapshotSeq: 1, payloadKind: .gitPack,
            shards: [held, absent], createdAtMs: 0)
        #expect(await store.missingShards(for: manifest) == [absent.id])
    }

    @Test func manifestDecodeRequiresKey() async throws {
        let root = try tempRoot()
        let writer = makeStore(root: root)
        let shard = try await putShard(writer, payload: "payload")
        let (id, original) = try await putManifest(
            writer, stream: .history, sessionID: nil, gen: 1, seq: 1, shards: [shard])

        // Keyed store decodes; keyless store serves the blob but throws on decode.
        #expect(try await writer.manifest(id: id, projectUUID: projectUUID) == original)
        let keyless = makeStore(root: root, keyKnown: false)
        #expect(await keyless.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        await #expect(throws: (any Error).self) {
            _ = try await keyless.manifest(id: id, projectUUID: projectUUID)
        }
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

    @Test func gcWithoutKeyRetainsEverything() async throws {
        let root = try tempRoot()
        let writer = makeStore(root: root)
        let shard = try await putShard(writer, payload: "opaque")
        try await putManifest(writer, stream: .history, sessionID: "s1", gen: 1, seq: 1, shards: [shard])

        let keyless = makeStore(root: root, keyKnown: false)
        let report = await keyless.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)
        #expect(report.outcome == .skippedKeyMissing)
        #expect(report.blockedReason == .init(code: .keyMissing))
        #expect(await keyless.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcStrictHeadsReadCannotBePoisonedByTheOrdinaryCache() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let rootedShard = try await putShard(store, payload: "rooted after heads recovery")
        let (rootedID, rootedManifest) = try await putManifest(
            store, stream: .history, sessionID: "rooted", gen: 1, seq: 1,
            shards: [rootedShard])
        let orphanShard = try await putShard(store, payload: "actual orphan")
        let (orphanID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
            shards: [orphanShard])
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")

        // An ordinary malformed read retains its historical empty result, but must not memoize it.
        try Data("{".utf8).write(to: headsURL)
        #expect(await store.heads(projectUUID: projectUUID).isEmpty)
        let head = rootedManifest.head(manifestID: rootedID)
        try JSONEncoder().encode([head]).write(to: headsURL, options: .atomic)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        // GC reads the recovered durable file directly, independent of the ordinary heads cache.
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved == 1)
        #expect(await store.manifestBlob(id: rootedID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: rootedShard.id, projectUUID: projectUUID) != nil)
        #expect(await store.manifestBlob(id: orphanID, projectUUID: projectUUID) == nil)
        #expect(await store.heads(projectUUID: projectUUID)[head.key] == head)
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

    @Test func gcEnumerationFailuresBlockBeforePlanning() async throws {
        enum Fault: CaseIterable { case liveRoot, liveFanout, quarantine }
        for fault in Fault.allCases {
            let root = try tempRoot()
            let store = makeStore(root: root)
            let orphan = try await putShard(store, payload: "survives \(fault)")
            try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
            let manifests = root.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("manifests")
            switch fault {
            case .liveRoot:
                try Data("not-a-directory".utf8).write(to: manifests)
            case .liveFanout:
                try FileManager.default.createDirectory(
                    at: manifests, withIntermediateDirectories: true)
                try Data("not-a-directory".utf8).write(
                    to: manifests.appendingPathComponent("aa"))
            case .quarantine:
                try FileManager.default.createDirectory(
                    at: manifests, withIntermediateDirectories: true)
                try Data("not-a-directory".utf8).write(
                    to: manifests.appendingPathComponent("quarantine"))
            }

            let report = await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
                mode: .orphanOnly)

            #expect(report.outcome == .blockedStoreUnreadable)
            #expect(report.blockedReason == .init(code: .storeUnreadable))
            #expect(report.manifestFilesRemoved == 0)
            #expect(report.shardFilesRemoved == 0)
            #expect(await store.shard(id: orphan.id, projectUUID: projectUUID) != nil)
        }
    }

    @Test func gcArchivedSessionGraphIsPreservedWhileItsTrueOrphanIsReclaimed() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let ended = try await putShard(store, payload: "ended-session")
        let (endedID, endedManifest) = try await putManifest(
            store, stream: .history, sessionID: "gone", gen: 1, seq: 1, shards: [ended])
        try await store.advanceHead(endedManifest.head(manifestID: endedID))
        let live = try await putShard(store, payload: "live-session")
        try await putManifest(store, stream: .history, sessionID: "live", gen: 1, seq: 1, shards: [live])

        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(droppedSessionIDs: ["gone"], sweepMinAge: 0),
            mode: .orphanOnly)
        #expect(report.manifestFilesRemoved == 1)
        #expect(await store.shard(id: ended.id, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: live.id, projectUUID: projectUUID) == nil)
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

    @Test func gcUnretainedProjectSweepsAll() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "ex-replica data")
        try await putManifest(store, stream: .history, sessionID: "s1", gen: 1, seq: 1, shards: [shard])

        // Age the blobs off the wall clock before sweeping. `sweepMinAge: 0` puts the floor at
        // "now", so whether a just-written blob sits below it depends on the filesystem's mtime
        // agreeing with this process's `Date()` — and it need not: on a host-shared mount
        // (virtiofs, NFS) the mtime is stamped by the *host's* clock, which can run a millisecond
        // or two ahead, leaving every blob permanently above the floor. Backdating leaves
        // retention, not clock skew, as the only thing the sweep gets to decide.
        // `subpathsOfDirectory` rather than `enumerator(at:)`: the latter's NSEnumerator is
        // non-Sendable on Darwin, so iterating it from this async test is unavailable there.
        let fm = FileManager.default
        let stamp = Date().addingTimeInterval(-3600)
        for sub in try fm.subpathsOfDirectory(atPath: root.path) {
            let path = root.appendingPathComponent(sub).path
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { continue }
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        }

        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(projectUnretained: true, sweepMinAge: 0),
            mode: .orphanOnly)
        #expect(report.manifestFilesRemoved == 1)
        #expect(report.shardFilesRemoved == 1)
    }

    @Test func gcReportOnlyPlansButChangesNothing() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "report-only orphan")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1, shards: [shard])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(sweepMinAge: 60),
            mode: .reportOnly,
            now: now)

        #expect(report.outcome == .reportOnly)
        #expect(report.manifestFilesEligible == 1)
        #expect(report.shardFilesEligible == 1)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.manifestBlob(id: manifestID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcUnknownLifecycleHeadIsPreservedWhileTrueOrphanIsReclaimed() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let unknown = try await putShard(store, payload: "unknown lifecycle")
        let (unknownID, unknownManifest) = try await putManifest(
            store, stream: .history, sessionID: "not-in-inventory", gen: 1, seq: 1,
            shards: [unknown])
        try await store.advanceHead(unknownManifest.head(manifestID: unknownID))
        let orphan = try await putShard(store, payload: "actual orphan")
        try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1, shards: [orphan])
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.manifestFilesRemoved == 1)
        #expect(await store.shard(id: unknown.id, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: orphan.id, projectUUID: projectUUID) == nil)
    }

    @Test func gcUnreadableManifestBlocksTheWholeProject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "protected by corrupt manifest")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1, shards: [shard])
        let manifestURL = blobURL(root: root, kind: "manifests", id: manifestID)
        try Data("corrupt".utf8).write(to: manifestURL)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason == .init(code: .unreadableManifest, manifestID: manifestID))
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcUndecryptableManifestBlocksTheWholeProject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "protected by undecryptable manifest")
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "orphan",
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: 1,
            payloadKind: .gitPack, shards: [shard], createdAtMs: 1)
        let wrongKey = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xA5, count: 32))
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: wrongKey))
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason == .init(code: .unreadableManifest, manifestID: sealed.id))
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcIncompleteHeadClosureBlocksTheWholeProject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let orphan = try await putShard(store, payload: "must survive incomplete head")
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let missingID = String(repeating: "d", count: 64)
        try await store.advanceHead(HydrangeaHead(
            key: .init(projectUUID: projectUUID, stream: .history, sessionID: "missing"),
            manifestID: missingID, ownerGeneration: 1, snapshotSeq: 1))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .blockedIncompleteHead)
        #expect(report.blockedReason == .init(code: .incompleteHead, manifestID: missingID))
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.shard(id: orphan.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcCorruptReachableShardBlocksTheWholeProject() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let rootedShard = try await putShard(store, payload: "will truncate")
        let (rootedID, rootedManifest) = try await putManifest(
            store, stream: .history, sessionID: "rooted", gen: 1, seq: 1,
            shards: [rootedShard])
        try await store.advanceHead(rootedManifest.head(manifestID: rootedID))
        let orphanShard = try await putShard(store, payload: "must survive blocked pass")
        let (orphanID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
            shards: [orphanShard])
        let rootedShardURL = blobURL(root: root, kind: "objects", id: rootedShard.id)
        try Data("truncated".utf8).write(to: rootedShardURL)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .blockedIncompleteHead)
        #expect(report.blockedReason == .init(code: .incompleteHead, manifestID: rootedID))
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(FileManager.default.fileExists(atPath: rootedShardURL.path))
        #expect(await store.manifestBlob(id: orphanID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: orphanShard.id, projectUUID: projectUUID) != nil)
    }

    /// The mark proves a reachable shard is present from metadata alone. It used to read and
    /// re-hash every reachable shard, so each hourly pass re-read the whole object store — 117 GB
    /// an hour on one real replica. A shard whose bytes cannot be read at all, but which is the
    /// declared size, must therefore not stop the pass; reading it is the verified read path's
    /// job, which quarantines a mismatch.
    @Test func gcMarkNeverReadsReachableShardContent() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let rootedShard = try await putShard(store, payload: "reachable, never read by gc")
        let (rootedID, rootedManifest) = try await putManifest(
            store, stream: .history, sessionID: "rooted", gen: 1, seq: 1,
            shards: [rootedShard])
        try await store.advanceHead(rootedManifest.head(manifestID: rootedID))
        let orphan = try await putShard(store, payload: "unreachable, reclaimed")
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let rootedShardURL = blobURL(root: root, kind: "objects", id: rootedShard.id)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: rootedShardURL.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: rootedShardURL.path)
        }

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.outcome == .completed)
        #expect(report.shardFilesRemoved == 1)
        #expect(FileManager.default.fileExists(atPath: rootedShardURL.path))
        #expect(!FileManager.default.fileExists(
            atPath: blobURL(root: root, kind: "objects", id: orphan.id).path))
    }

    @Test func gcFullModeBlocksUntilRetentionCapabilityExists() async throws {
        let store = makeStore(root: try tempRoot())
        let report = await store.collectGarbage(project: projectUUID, mode: .full)
        #expect(report.outcome == .blockedRetentionCapability)
        #expect(report.blockedReason?.code == .retentionCapabilityUnavailable)
    }

    @Test func gcManifestDeletionFailureIsCountedAndProtectsItsShards() async throws {
        struct Refusal: Error {}
        let root = try tempRoot()
        let store = HydrangeaShardStore(
            root: root,
            keyProvider: { [key] _ in key },
            removeItem: { url in
                if url.path.contains("/manifests/") { throw Refusal() }
                try FileManager.default.removeItem(at: url)
            })
        let shard = try await putShard(store, payload: "protected after delete failure")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1, shards: [shard])
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.deletionFailures == 1)
        #expect(report.deletionFailureSamples.count == 1)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesEligible == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(await store.manifestBlob(id: manifestID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcDeletionFailureSamplesAreBounded() async throws {
        struct Refusal: Error {}
        let root = try tempRoot()
        let store = HydrangeaShardStore(
            root: root,
            keyProvider: { [key] _ in key },
            removeItem: { _ in throw Refusal() })
        for index in 0..<12 {
            _ = try await putShard(store, payload: "refused-\(index)")
        }
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .orphanOnly)

        #expect(report.deletionFailures == 12)
        #expect(report.deletionFailureSamples.count == HydrangeaGCProjectReport.maximumFailureSamples)
        #expect(report.shardFilesRemoved == 0)
    }

    @Test func gcSuccessfulDeletionInvalidatesUsageCache() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let shard = try await putShard(store, payload: "cached orphan")
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(await store.usage(project: projectUUID, now: instant).shardCount == 1)
        try backdateFiles(in: root, to: instant.addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 60),
            mode: .orphanOnly, now: instant)

        #expect(report.shardFilesRemoved == 1)
        #expect(await store.usage(project: projectUUID, now: instant).shardCount == 0)
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) == nil)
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

    @Test func gcMtimeBoundaryDeletesOnlyStrictlyOlderFiles() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let older = try await putShard(store, payload: "older")
        let equal = try await putShard(store, payload: "equal")
        let future = try await putShard(store, payload: "future")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = now.addingTimeInterval(-48 * 3600)
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff.addingTimeInterval(-1)],
            ofItemAtPath: blobURL(root: root, kind: "objects", id: older.id).path)
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff],
            ofItemAtPath: blobURL(root: root, kind: "objects", id: equal.id).path)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(1)],
            ofItemAtPath: blobURL(root: root, kind: "objects", id: future.id).path)

        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(sweepMinAge: 48 * 3600),
            mode: .orphanOnly,
            now: now)

        #expect(report.shardFilesRemoved == 1)
        #expect(await store.shard(id: older.id, projectUUID: projectUUID) == nil)
        #expect(await store.shard(id: equal.id, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: future.id, projectUUID: projectUUID) != nil)
    }

    @Test func gcSkipsEveryAdmittedProducerPersistenceStage() async throws {
        enum Stage: CaseIterable { case afterShards, afterManifest, beforeHead }
        for stage in Stage.allCases {
            let root = try tempRoot()
            let store = makeStore(root: root)
            let gate = HydrangeaGCTestGate()
            let projectUUID = self.projectUUID
            let crypto = self.crypto
            let producer = Task {
                try await store.withProjectActivity(project: projectUUID) {
                    let sealedShard = try crypto.seal(Data("leased-\(stage)".utf8))
                    try await store.putShard(
                        ciphertext: sealedShard.ciphertext, expectedID: sealedShard.id,
                        projectUUID: projectUUID)
                    if stage == .afterShards { await gate.park() }
                    let manifest = HydrangeaManifest(
                        project: .init(uuid: projectUUID), stream: .history,
                        sessionID: "leased", ownerDeviceID: "host-A", ownerGeneration: 1,
                        snapshotSeq: 1, payloadKind: .gitPack,
                        shards: [.init(
                            id: sealedShard.id, byteCount: UInt64(sealedShard.ciphertext.count))],
                        createdAtMs: 1)
                    let sealedManifest = try manifest.sealed(with: crypto)
                    try await store.putManifest(
                        ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
                        projectUUID: projectUUID)
                    if stage == .afterManifest { await gate.park() }
                    if stage == .beforeHead { await gate.park() }
                    try await store.advanceHead(manifest.head(manifestID: sealedManifest.id))
                }
            }
            await gate.waitUntilParked()
            let report = await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
                mode: .orphanOnly)
            #expect(report.outcome == .skippedBusy)
            await gate.release()
            try await producer.value
        }
    }

    @Test func gcCompletesBeforeAWaitingProducerAcquiresActivity() async throws {
        let root = try tempRoot()
        let deletionGate = HydrangeaGCSynchronousGate()
        let store = HydrangeaShardStore(
            root: root,
            keyProvider: { [key] _ in key },
            removeItem: { url in
                deletionGate.blockOnce()
                try FileManager.default.removeItem(at: url)
            })
        _ = try await putShard(store, payload: "gc wins admission")
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let collection = Task {
            await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
                mode: .orphanOnly)
        }
        await deletionGate.waitUntilBlocked()
        let producerEntered = HydrangeaGCTestSignal()
        let producer = Task {
            await store.withProjectActivity(project: projectUUID) {
                await producerEntered.record()
            }
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(await producerEntered.value() == 0)

        deletionGate.release()
        #expect(await collection.value.shardFilesRemoved == 1)
        await producer.value
        #expect(await producerEntered.value() == 1)
    }

    // MARK: - Usage (§12 — what the Hydrangea Viewer reports)

    @Test func usageCountsHeldBlobsAndBytes() async throws {
        let store = makeStore(root: try tempRoot())
        let a = try await putShard(store, payload: "shard one")
        let b = try await putShard(store, payload: "shard two")
        try await putManifest(
            store, stream: .history, sessionID: "s1", gen: 1, seq: 1, shards: [a, b])

        let usage = await store.usage(project: projectUUID)
        #expect(usage.shardCount == 2)
        #expect(usage.manifestCount == 1)
        #expect(usage.quarantinedCount == 0)
        #expect(!usage.isEmpty)
        // Bytes cover shards + manifest, and exclude `heads.json` (bookkeeping, not content).
        #expect(usage.bytes >= a.byteCount + b.byteCount)
    }

    /// A fresh store over the same directory measures from scratch — the ground truth an
    /// incrementally maintained account has to agree with.
    private func expectAccountMatchesFreshWalk(
        _ store: HydrangeaShardStore, root: URL,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let fresh = makeStore(root: root)
        let accounted = await store.usage(project: projectUUID)
        let walked = await fresh.usage(project: projectUUID)
        #expect(accounted == walked, sourceLocation: sourceLocation)
        let accountedTotal = try await store.strictTotalUsage()
        let walkedTotal = try await fresh.strictTotalUsage()
        #expect(accountedTotal == walkedTotal, sourceLocation: sourceLocation)
    }

    /// Usage is measured once and then moved by exactly what each store mutation changed. A
    /// polled store used to be re-walked every few seconds, which on a replica holding hundreds of
    /// thousands of blobs read terabytes of filesystem metadata a day; this pins both halves —
    /// the figures stay exact, and no further walk happens.
    @Test func usageAccountFollowsEveryMutationWithoutRewalking() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        _ = await store.usage(project: projectUUID)
        #expect(await store.usageMeasurementCount == 1)

        let a = try await putShard(store, payload: "account one")
        let b = try await putShard(store, payload: "account two")
        try await putManifest(
            store, stream: .history, sessionID: nil, gen: 1, seq: 1, shards: [a, b])
        #expect(await store.usage(project: projectUUID).shardCount == 2)
        #expect(await store.usage(project: projectUUID).manifestCount == 1)
        try await expectAccountMatchesFreshWalk(store, root: root)

        // Same-size corruption, so the only change on disk is the store's own quarantine move.
        let file = blobURL(root: root, kind: "objects", id: a.id)
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: file)
        #expect(await store.shard(id: a.id, projectUUID: projectUUID) == nil)
        #expect(await store.usage(project: projectUUID).quarantinedCount == 1)
        try await expectAccountMatchesFreshWalk(store, root: root)

        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 60),
            mode: .orphanOnly)
        #expect(report.shardFilesRemoved + report.manifestFilesRemoved
            + report.quarantineFilesRemoved > 0)
        try await expectAccountMatchesFreshWalk(store, root: root)

        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1")
        try await store.advanceHead(HydrangeaHead(
            key: streamKey, manifestID: "m-1-1", ownerGeneration: 1, snapshotSeq: 1))
        try await store.advanceHead(HydrangeaHead(
            key: streamKey, manifestID: "m-1-2-longer", ownerGeneration: 1, snapshotSeq: 2))
        try await store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .replica, updatedAt: Date()))
        try await expectAccountMatchesFreshWalk(store, root: root)

        #expect(await store.usageMeasurementCount == 1)
    }

    /// The account only sees the store's own mutations; a periodic re-measure bounds how long an
    /// edit made behind its back can go unseen.
    @Test func usageAccountReconcilesExternalEditsOnItsInterval() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let t0 = Date()
        _ = try await putShard(store, payload: "measured")
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)

        let stray = blobURL(root: root, kind: "objects", id: String(repeating: "ab", count: 32))
        try FileManager.default.createDirectory(
            at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stray".utf8).write(to: stray)
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)

        let later = t0.addingTimeInterval(HydrangeaShardStore.usageReconcileInterval + 1)
        #expect(await store.usage(project: projectUUID, now: later).shardCount == 2)
        #expect(await store.usageMeasurementCount == 2)
    }

    /// A walk that fails must not turn into a walk on every query: the failure is remembered
    /// for the retry interval, and the viewer gets the lenient tally meanwhile.
    @Test func failedUsageMeasurementIsNotRetriedOnEveryQuery() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        _ = try await putShard(store, payload: "beside a dangling link")
        let link = root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: root.appendingPathComponent("nowhere"))

        let t0 = Date()
        await #expect(throws: (any Error).self) { _ = try await store.strictTotalUsage(now: t0) }
        await #expect(throws: (any Error).self) {
            _ = try await store.strictTotalUsage(now: t0.addingTimeInterval(1))
        }
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)
        #expect(await store.usageMeasurementCount == 1)

        try FileManager.default.removeItem(at: link)
        let later = t0.addingTimeInterval(HydrangeaShardStore.usageMeasurementRetryInterval + 1)
        #expect(try await store.strictTotalUsage(now: later).bytesTotal > 0)
        #expect(await store.usageMeasurementCount == 2)
    }

    /// Lock fences and presence cards poll `strictWriterHeads` several times a second; each call
    /// used to re-decode heads.json and re-run the retention-ledger migration, which on a project
    /// with thousands of heads pinned a core. The load is remembered only for as long as both
    /// files it read are byte-for-byte the files it read — a store mutation of either file, a
    /// removed or quarantined manifest, or any edit made behind the store's back, reloads. A
    /// committed head publication seeds the memo itself, and a write the load cannot depend on (a
    /// shard object, or a NEW immutable manifest against a load that opened none) leaves it alone.
    @Test func strictHeadLoadIsMemoisedUntilAFileOrAnExistingManifestItDependsOnChanges() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let headA = HydrangeaHead(
            key: streamKey, manifestID: "writer-a-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A", keyGeneration: 2)
        try await store.advanceHead(headA)
        let keyA = HydrangeaStoredHeadKey(head: headA)

        // The publication above seeded the memo: neither read decodes heads.json.
        let before = await store.strictHeadsDecodeCount
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == before)

        // Same bytes, new inode: the store cannot tell it is the same file without reading it.
        let headsFile = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        try Data(contentsOf: headsFile).write(to: headsFile, options: .atomic)
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == before + 1)
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == before + 1)

        // A real edit behind the store's back is seen, not answered from memory.
        try Data("[]".utf8).write(to: headsFile, options: .atomic)
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID).isEmpty)
        #expect(await store.strictHeadsDecodeCount == before + 2)

        // The store's own head write replaces the memo with what it wrote: still no decode.
        try await store.advanceHead(headA)
        let afterAdvance = await store.strictHeadsDecodeCount
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == afterAdvance)

        // A shard object is never read by the metadata load, so storing one leaves the memo alone.
        _ = try await putShard(store, payload: "does not invalidate the memo")
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == afterAdvance)

        // A NEW manifest is not: the memo's load opened no manifest (no keyless page or head), and
        // manifests are immutable, so one appearing changes nothing the load read.
        let put = try await putManifest(
            store, stream: .history, sessionID: nil, gen: 1, seq: 7, shards: [])
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == afterAdvance)

        // An existing manifest that is quarantined is: the move changes what the manifests
        // directory holds, so the memo is dropped and the next read decodes (once).
        let blobFile = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("manifests").appendingPathComponent(String(put.id.prefix(2)))
            .appendingPathComponent(put.id)
        try Data("not the manifest".utf8).write(to: blobFile, options: .atomic)
        #expect(await store.manifestBlob(id: put.id, projectUUID: projectUUID) == nil)
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID) == [keyA: headA])
        #expect(await store.strictHeadsDecodeCount == afterAdvance + 1)
    }

    /// A load that fails is never remembered: every poll keeps failing closed until the file is
    /// readable again, rather than one success or failure standing in for later loads.
    @Test func failedStrictHeadLoadIsNotMemoised() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let headA = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "writer-a-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A", keyGeneration: 2)
        try await store.advanceHead(headA)
        let headsFile = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let good = try Data(contentsOf: headsFile)

        try Data("not json".utf8).write(to: headsFile, options: .atomic)
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }
        await #expect(throws: (any Error).self) {
            _ = try await store.strictWriterHeads(projectUUID: projectUUID)
        }

        try good.write(to: headsFile, options: .atomic)
        #expect(try await store.strictWriterHeads(projectUUID: projectUUID).count == 1)
    }

    @Test func evictClearsTheUsageTally() async throws {
        let store = makeStore(root: try tempRoot())
        let t0 = Date()
        _ = try await putShard(store, payload: "evict me")
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)
        try await store.evict(project: projectUUID)
        // Same instant, so only dropping the account (not its reconcile interval) is honest.
        #expect(await store.usage(project: projectUUID, now: t0).isEmpty)
    }

    @Test func usageOfUnknownProjectIsEmpty() async throws {
        let store = makeStore(root: try tempRoot())
        let usage = await store.usage(project: UUID())
        #expect(usage.isEmpty)
        #expect(usage.bytes == 0)
    }

    /// A quarantined blob is still bytes on disk, but this holder has stopped claiming it —
    /// it must not inflate `shardCount` (§7.2), or the viewer would report copies that the
    /// store will honestly answer `notHeld` for.
    @Test func usageSplitsQuarantinedFromHeld() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let ref = try await putShard(store, payload: "rots on disk")
        let file = root
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(ref.id.prefix(2)), isDirectory: true)
            .appendingPathComponent(ref.id)
        try Data("corrupted".utf8).write(to: file)
        _ = await store.shard(id: ref.id, projectUUID: projectUUID)  // verify-on-read quarantines

        let usage = await store.usage(project: projectUUID)
        #expect(usage.shardCount == 0)
        #expect(usage.quarantinedCount == 1)
        #expect(usage.bytes > 0)
    }

    @Test func evictIsADirectoryDrop() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let ref = try await putShard(store, payload: "evict me")
        _ = try await store.ensureRetentionLedger(project: projectUUID)
        #expect(await store.retentionLedger(project: projectUUID) != nil)
        try await store.evict(project: projectUUID)
        #expect(await store.shard(id: ref.id, projectUUID: projectUUID) == nil)
        #expect(await store.retentionLedger(project: projectUUID) == nil)
        #expect(
            !FileManager.default.fileExists(
                atPath: root.appendingPathComponent(projectUUID.uuidString).path))
    }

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

    @Test func retentionCheckpointWritesBothFilesAndRecordsTheSeveredRoot() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)

        let ledger = try #require(await made.store.retentionLedger(project: projectUUID))
        let stream = try #require(ledger[made.head.key])
        #expect(ledger.v == HydrangeaRetentionLedger.version)
        #expect(stream.advertisedRoots == [made.oldTip])
        #expect(stream.ledger.map(\.root.manifestID) == [made.oldTip])
        #expect(stream.ledger.allSatisfy { $0.state == .active })
        #expect(stream.head?.matches(made.head) == true)
        #expect(!stream.legacyWriterGap)

        // Both files are durable, and the head kept the assertion it was written with.
        #expect(FileManager.default.fileExists(atPath: retentionLedgerURL(root: root).path))
        let reopened = makeStore(root: root)
        let heads = await reopened.heads(projectUUID: projectUUID)
        #expect(heads[made.head.key]?.retention?.retainedRestoreRoots.map(\.manifestID)
            == [made.oldTip])
        #expect(await reopened.retentionLedger(project: projectUUID) == ledger)
    }

    @Test func retentionBearingAdvancePropagatesAdoptionFailureButLegacyAdvanceStillCommits()
        async throws
    {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let firstShard = try await putShard(store, payload: "first live worktree")
        let (firstID, firstManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [firstShard])
        try await store.advanceHead(firstManifest.head(manifestID: firstID))

        let rotShard = try await putShard(store, payload: "orphan that bit-rots")
        let (rotID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
            shards: [rotShard])
        try Data("bit-rotted manifest".utf8).write(
            to: blobURL(root: root, kind: "manifests", id: rotID))

        let secondShard = try await putShard(store, payload: "retention-bearing advance")
        let (secondID, secondManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2,
            parent: firstID, shards: [secondShard])
        let retained = HydrangeaHead(
            key: secondManifest.head(manifestID: secondID).key, manifestID: secondID,
            ownerGeneration: 1, snapshotSeq: 2,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let headsBefore = try Data(contentsOf: headsURL(root: root))

        await #expect(throws: (any Error).self) {
            try await store.advanceHead(retained)
        }
        #expect(try Data(contentsOf: headsURL(root: root)) == headsBefore)
        #expect(!FileManager.default.fileExists(atPath: retentionLedgerURL(root: root).path))
        #expect(await store.heads(projectUUID: projectUUID)[retained.key]?.manifestID == firstID)

        let thirdShard = try await putShard(store, payload: "legacy advance")
        let (thirdID, thirdManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 3,
            parent: secondID, shards: [thirdShard])
        let legacy = thirdManifest.head(manifestID: thirdID)
        try await store.advanceHead(legacy)
        #expect(await store.heads(projectUUID: projectUUID)[legacy.key] == legacy)
        #expect(!FileManager.default.fileExists(atPath: retentionLedgerURL(root: root).path))
    }

    @Test func retentionCheckpointRefusesAHeadWithNoAssertion() async throws {
        let store = makeStore(root: try tempRoot())
        let bare = HydrangeaHead(
            key: .init(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1"),
            manifestID: String(repeating: "a", count: 64), ownerGeneration: 1, snapshotSeq: 1)
        await #expect(throws: (any Error).self) {
            try await store.advanceHeadWithRetention(bare)
        }
        // An unrecognised vocabulary is *unknown*, not empty, so it is refused just the same.
        let futureDialect = HydrangeaHead(
            key: bare.key, manifestID: bare.manifestID, ownerGeneration: 1, snapshotSeq: 1,
            retention: HydrangeaHeadRetention(v: 99, retainedRestoreRoots: []))
        await #expect(throws: (any Error).self) {
            try await store.advanceHeadWithRetention(futureDialect)
        }
        #expect(await store.retentionLedger(project: projectUUID) == nil)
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

    /// A root with no provenance — never recorded here, never advertised by the head being
    /// displaced — is a promise this member could not serve and would nonetheless have gossiped as
    /// its own. Naming the severed root correctly in the same assertion buys the rest of it
    /// nothing.
    @Test func retentionCheckpointRefusesADeclaredRootItHasNeverHeardOf() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let nextShard = try await putShard(made.store, payload: "second checkpoint")
        let (nextID, nextManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 4,
            shards: [nextShard])
        let ledgerBefore = try #require(await made.store.retentionLedger(project: projectUUID))
        let stranger = String(repeating: "d", count: 64)

        await #expect(throws: (any Error).self) {
            try await made.store.advanceHeadWithRetention(
                checkpointHead(
                    nextManifest.head(manifestID: nextID),
                    retaining: [
                        retainedRoot(made.head, successor: nextID),
                        HydrangeaRetainedRestoreRoot(
                            manifestID: stranger, ownerGeneration: 1, snapshotSeq: 3,
                            successorCheckpointManifestID: nextID),
                    ]))
        }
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

    /// Adoption's permanent pins sit outside the lifecycle entirely: no head ever asked for a
    /// `legacyPreserved` root, so no head's omission can withdraw it either.
    @Test func omissionNeverMovesALegacyPreservedRoot() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let strandedShard = try await putShard(store, payload: "legacy stranded")
        let (strandedID, _) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [strandedShard])
        // A build with no retention vocabulary severed the chain: the head is parentless.
        let liveShard = try await putShard(store, payload: "post-severance head")
        let (liveID, liveManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2,
            shards: [liveShard])
        let live = liveManifest.head(manifestID: liveID)
        try await store.advanceHead(live)
        let adopted = try await store.ensureRetentionLedger(project: projectUUID)
        #expect(adopted[live.key]?.ledger.map(\.state) == [.legacyPreserved])

        let nextShard = try await putShard(store, payload: "first real checkpoint")
        let (nextID, nextManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 3,
            shards: [nextShard])
        let page = try await store.advanceHeadWithRetention(
            checkpointHead(
                nextManifest.head(manifestID: nextID),
                retaining: [retainedRoot(live, successor: nextID)]))

        #expect(page.advertisedRoots == [liveID])
        #expect(page.ledger.first { $0.root.manifestID == strandedID }?.state == .legacyPreserved)
        #expect(page.ledger.first { $0.root.manifestID == liveID }?.state == .active)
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

    @Test func missingRetentionLedgerBehindARetentionHeadBlocksEveryMode() async throws {
        let root = try tempRoot()
        let writer = makeStore(root: root)
        let shard = try await putShard(writer, payload: "must survive impossible transaction")
        let (id, manifest) = try await putManifest(
            writer, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [shard])
        let head = HydrangeaHead(
            key: manifest.head(manifestID: id).key, manifestID: id,
            ownerGeneration: 1, snapshotSeq: 1,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([head]).write(to: headsURL(root: root), options: .atomic)
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let store = makeStore(root: root)
        for mode in [HydrangeaGCMode.reportOnly, .orphanOnly] {
            let report = await store.collectGarbage(
                project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: mode)
            #expect(report.outcome == .blockedRetentionLedgerMissing)
            #expect(report.blockedReason == .init(code: .retentionLedgerMissing))
            #expect(report.manifestFilesRemoved == 0)
            #expect(report.shardFilesRemoved == 0)
        }
        #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
    }

    @Test func strictLedgerReaderAllowsTheSameRootInDifferentStreams() async throws {
        let root = try tempRoot()
        let projectDir = root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let rootID = String(repeating: "a", count: 64)
        let pinned = HydrangeaRetainedRestoreRoot(
            manifestID: rootID, ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: "checkpoint")
        let pages = ["s1", "s2"].map { sessionID in
            HydrangeaRetentionStreamLedger(
                key: .init(
                    projectUUID: projectUUID, stream: .worktreeSnapshot,
                    sessionID: sessionID),
                advertisedRoots: [rootID],
                ledger: [.init(root: pinned, state: .active)])
        }
        let encoded = try JSONEncoder().encode(HydrangeaRetentionLedger(streams: pages))
        try encoded.write(to: retentionLedgerURL(root: root), options: .atomic)

        let loaded = try #require(
            try await makeStore(root: root).readRetentionLedger(project: projectUUID))
        #expect(loaded.streams.count == 2)
        #expect(loaded.streams.allSatisfy { $0.ledger.map(\.root.manifestID) == [rootID] })
    }

    /// The whole point of the ledger: a root it declares — and everything that root reaches — is
    /// no longer a candidate, while a genuine orphan is still reclaimed around it.
    @Test func declaredRootsAndTheirClosuresAreNeverCandidates() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let orphanShard = try await putShard(made.store, payload: "genuinely unreachable")
        let (orphanID, _) = try await putManifest(
            made.store, stream: .history, sessionID: "orphan", gen: 1, seq: 1,
            shards: [orphanShard])
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await made.store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)

        #expect(report.outcome == .completed)
        // The severed tip *and* its parent survive: retention marks a root's whole closure.
        for id in [made.oldTip, made.oldBase, made.checkpoint] {
            #expect(await made.store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
        for shard in made.shards {
            #expect(await made.store.shard(id: shard.id, projectUUID: projectUUID) != nil)
        }
        #expect(await made.store.manifestBlob(id: orphanID, projectUUID: projectUUID) == nil)
        #expect(await made.store.shard(id: orphanShard.id, projectUUID: projectUUID) == nil)
    }

    /// A root the ledger swears it keeps, whose graph has a hole, is the loss Stage 2a exists to
    /// prevent — so the pass stops instead of reclaiming the rest of that segment. The hole is
    /// punched under a *real* pinned root: a fabricated one can no longer be recorded at all, now
    /// that the checkpoint seam refuses roots it has no provenance for.
    @Test func incompleteRetainedRootBlocksTheWholeProject() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let orphanShard = try await putShard(made.store, payload: "must survive blocked pass")
        try FileManager.default.removeItem(
            at: blobURL(root: root, kind: "manifests", id: made.oldTip))
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await made.store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)

        #expect(report.outcome == .blockedIncompleteRetainedRoot)
        #expect(report.blockedReason
            == .init(code: .incompleteRetainedRoot, manifestID: made.oldTip))
        #expect(report.shardFilesRemoved == 0)
        #expect(await made.store.shard(id: orphanShard.id, projectUUID: projectUUID) != nil)
    }

    /// A store that has never checkpointed has no ledger, and plans exactly the Stage-1 pass:
    /// same head closure kept, same orphan reclaimed, no ledger conjured into existence by GC.
    @Test func storesWithoutALedgerPlanTheStageOneCandidateSet() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let liveShard = try await putShard(store, payload: "reachable")
        let (liveID, liveManifest) = try await putManifest(
            store, stream: .history, sessionID: "s1", gen: 1, seq: 1, shards: [liveShard])
        try await store.advanceHead(liveManifest.head(manifestID: liveID))
        let orphanShard = try await putShard(store, payload: "unreachable")
        let (orphanID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", gen: 1, seq: 1, shards: [orphanShard])
        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)

        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved == 1)
        #expect(await store.manifestBlob(id: liveID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: liveShard.id, projectUUID: projectUUID) != nil)
        #expect(await store.manifestBlob(id: orphanID, projectUUID: projectUUID) == nil)
        #expect(await store.shard(id: orphanShard.id, projectUUID: projectUUID) == nil)
        // GC neither creates nor mutates a ledger — a reporting pass has no side effects at all.
        #expect(await store.retentionLedger(project: projectUUID) == nil)
        #expect(!FileManager.default.fileExists(atPath: retentionLedgerURL(root: root).path))
    }

    /// Ledger first, heads second, caches last. A crash between the two files must leave the
    /// store retaining *more* than its heads reach — never a head whose severed root is unnamed.
    @Test func failedHeadWriteLeavesOverRetentionAndPublishesNoCache() async throws {
        let root = try tempRoot()
        let writer = HydrangeaHeadsWriteProbe()
        let store = HydrangeaShardStore(
            root: root,
            keyProvider: { [key] _ in key },
            writeHeads: { try writer.write($0, to: $1) })
        let firstShard = try await putShard(store, payload: "committed head")
        let (firstID, firstManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [firstShard])
        let first = firstManifest.head(manifestID: firstID)
        let key0 = first.key
        try await store.advanceHead(first)
        let durableBefore = try Data(
            contentsOf: root.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json"))

        let secondShard = try await putShard(store, payload: "severing checkpoint")
        let (secondID, secondManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2,
            shards: [secondShard])
        let checkpoint = checkpointHead(
            secondManifest.head(manifestID: secondID),
            retaining: [retainedRoot(first, successor: secondID)])
        writer.failNextWrite()
        await #expect(throws: (any Error).self) {
            try await store.advanceHeadWithRetention(checkpoint)
        }

        // heads.json is untouched and the cache still answers the committed head...
        #expect(try Data(
            contentsOf: root.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json")) == durableBefore)
        #expect(await store.heads(projectUUID: projectUUID)[key0]?.manifestID == first.manifestID)
        // ...while the ledger already pins the root the failed checkpoint would have severed.
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(ledger[key0]?.ledger.map(\.root.manifestID) == [first.manifestID])
    }

    /// An old writer that round-trips `heads.json` drops the retention key it does not know.
    /// Same head, so the ledger is still true and may be put back verbatim.
    @Test func oldWriterRoundTripDropIsRehydratedFromTheLedger() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let headsURL = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        let stripped = HydrangeaHead(
            key: made.head.key, manifestID: made.head.manifestID,
            ownerGeneration: made.head.ownerGeneration, snapshotSeq: made.head.snapshotSeq)
        try JSONEncoder().encode([stripped]).write(to: headsURL)

        let reopened = makeStore(root: root)
        let reconciled = try #require(await reopened.reconcileRetentionLedger(project: projectUUID))

        #expect(reconciled[made.head.key]?.legacyWriterGap == false)
        #expect(await reopened.heads(projectUUID: projectUUID)[made.head.key]?
            .retention?.retainedRestoreRoots.map(\.manifestID) == [made.oldTip])
        // Durable, not just cached.
        #expect(try JSONDecoder().decode([HydrangeaHead].self, from: Data(contentsOf: headsURL))
            .first?.retention?.retainedRestoreRoots.map(\.manifestID) == [made.oldTip])
    }

    @Test func anEmptyLedgerAdvertisementNeverRehydratesAnExplicitEmptyAssertion() {
        let page = HydrangeaRetentionStreamLedger(
            key: .init(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1"))
        #expect(page.rehydratedRetention() == nil)
        let encoded = try! JSONEncoder().encode(page)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("writerDeviceID"))
    }

    /// A *newer* bare head is a writer that cannot speak retention moving the stream on. What it
    /// keeps is unknowable, so the stream is flagged permanently — and never read as "keeps
    /// nothing": every recorded root stays marked.
    @Test func newerBareHeadSetsStickyLegacyWriterGapAndKeepsEveryRoot() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let bareAdvance = HydrangeaHead(
            key: made.head.key, manifestID: String(repeating: "9", count: 64),
            ownerGeneration: 1, snapshotSeq: 9)
        try await made.store.advanceHead(bareAdvance)

        let ledger = try #require(await made.store.retentionLedger(project: projectUUID))
        let stream = try #require(ledger[made.head.key])
        #expect(stream.legacyWriterGap)
        #expect(stream.ledger.map(\.root.manifestID) == [made.oldTip])
        #expect(stream.head?.matches(bareAdvance) == true)
        // Sticky: reconciling again, and re-dropping the field, never clears it or rehydrates.
        let reopened = makeStore(root: root)
        let reconciled = try #require(await reopened.reconcileRetentionLedger(project: projectUUID))
        #expect(reconciled[made.head.key]?.legacyWriterGap == true)
        #expect(await reopened.heads(projectUUID: projectUUID)[made.head.key]?.retention == nil)
    }

    @Test func duplicateRootsInOneFoldAreDroppedAndRaiseTheWriterGap() async throws {
        let root = try tempRoot()
        let made = try await makeCheckpointedStore(root: root)
        let nextShard = try await putShard(made.store, payload: "peer duplicate")
        let (nextID, nextManifest) = try await putManifest(
            made.store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 4,
            parent: made.checkpoint, shards: [nextShard])
        let declared = HydrangeaRetainedRestoreRoot(
            manifestID: made.oldTip, ownerGeneration: 1, snapshotSeq: 2,
            successorCheckpointManifestID: made.checkpoint)
        let duplicated = HydrangeaHead(
            key: nextManifest.head(manifestID: nextID).key, manifestID: nextID,
            ownerGeneration: 1, snapshotSeq: 4,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: [declared, declared]))

        try await made.store.advanceHead(duplicated)

        let stored = try #require(await made.store.heads(projectUUID: projectUUID)[duplicated.key])
        #expect(stored.retention?.retainedRestoreRoots == [declared])
        let ledger = try #require(
            try await makeStore(root: root).readRetentionLedger(project: projectUUID))
        let page = try #require(ledger[duplicated.key])
        #expect(page.legacyWriterGap)
        #expect(page.advertisedRoots == [made.oldTip])
        #expect(page.ledger.filter { $0.root.manifestID == made.oldTip }.count == 1)
    }

    /// First ledger for a store that predates the vocabulary: the maximal tip of every segment
    /// the heads no longer reach is pinned permanently, its ancestors ride along in its closure,
    /// and running adoption twice changes nothing.
    @Test func legacyAdoptionPreservesDisconnectedTipsIdempotently() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let baseShard = try await putShard(store, payload: "legacy base")
        let (baseID, _) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [baseShard])
        let tipShard = try await putShard(store, payload: "legacy tip")
        let (tipID, _) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2, parent: baseID,
            shards: [tipShard])
        // A build with no retention vocabulary severed the chain: the head is parentless.
        let liveShard = try await putShard(store, payload: "post-severance head")
        let (liveID, liveManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 3,
            shards: [liveShard])
        try await store.advanceHead(liveManifest.head(manifestID: liveID))

        let adopted = try await store.ensureRetentionLedger(project: projectUUID)
        let stream = try #require(adopted[liveManifest.head(manifestID: liveID).key])
        // Only the tip is recorded — its parent is reached through it, not pinned separately.
        #expect(stream.ledger.map(\.root.manifestID) == [tipID])
        #expect(stream.ledger.allSatisfy { $0.state == .legacyPreserved })
        // A legacy tip is kept, never advertised: this member cannot claim it was asked to.
        #expect(stream.advertisedRoots.isEmpty)

        let again = try await store.ensureRetentionLedger(project: projectUUID)
        #expect(again == adopted)

        try backdateFiles(in: root, to: Date().addingTimeInterval(-3600))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .completed)
        for id in [baseID, tipID, liveID] {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
        for shard in [baseShard, tipShard, liveShard] {
            #expect(await store.shard(id: shard.id, projectUUID: projectUUID) != nil)
        }
    }

    /// An audit that cannot decode every manifest cannot enumerate what a severance left behind,
    /// so it writes no ledger at all — an incomplete one would under-retain forever, while none
    /// only means the next pass tries again.
    @Test func legacyAdoptionWritesNoLedgerWhenTheAuditCannotComplete() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let liveShard = try await putShard(store, payload: "reachable")
        let (liveID, liveManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [liveShard])
        try await store.advanceHead(liveManifest.head(manifestID: liveID))
        let strandedShard = try await putShard(store, payload: "stranded")
        let (strandedID, _) = try await putManifest(
            store, stream: .history, sessionID: "s2", gen: 1, seq: 1, shards: [strandedShard])
        try Data("truncated".utf8).write(
            to: blobURL(root: root, kind: "manifests", id: strandedID))

        await #expect(throws: (any Error).self) {
            try await store.ensureRetentionLedger(project: projectUUID)
        }
        #expect(!FileManager.default.fileExists(atPath: retentionLedgerURL(root: root).path))
        #expect(await store.retentionLedger(project: projectUUID) == nil)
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

    @Test func retentionPagesAndProjectRootLifecycleStayWriterDiscriminated() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let writerA = try await makeSegmentedWorktreeStream(
            store, sessionID: nil, ownerDeviceID: "host-A", segments: [4, 4, 4])
        let writerB = try await makeSegmentedWorktreeStream(
            store, sessionID: nil, ownerDeviceID: "host-B", segments: [4, 1])
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        let keyA = HydrangeaStoredHeadKey(head: writerA.head)
        let keyB = HydrangeaStoredHeadKey(head: writerB.head)

        #expect(ledger.streams.count == 2)
        #expect(ledger[keyA]?.writerDeviceID == "host-A")
        #expect(ledger[keyA]?.ledger.map(\.root.manifestID) == writerA.boundaryRoots)
        #expect(ledger[keyB]?.writerDeviceID == "host-B")
        #expect(ledger[keyB]?.ledger.map(\.root.manifestID) == [writerB.boundaryRoots[0]])
        #expect(ledger[writerA.head.key] == nil)

        let active = fullModePolicy(k: 1)
        #expect(active.lifecycle(of: keyA) == .projectRootSnapshot)
        #expect(fullModePolicy(project: .archived).lifecycle(of: keyA) == .archived)
        #expect(fullModePolicy(project: .unknown).lifecycle(of: keyA) == .unknown)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .full, now: now, fullModePolicy: active)
        #expect(report.outcome == .completed)
        let retired = try #require(await store.retentionLedger(project: projectUUID))
        #expect(retired[keyA]?.ledger.first {
            $0.root.manifestID == writerA.boundaryRoots[0]
        }?.state == .retired)
        #expect(retired[keyA]?.ledger.first {
            $0.root.manifestID == writerA.boundaryRoots[1]
        }?.state != .retired)
        #expect(retired[keyB]?.ledger.first {
            $0.root.manifestID == writerB.boundaryRoots[0]
        }?.state != .retired)
    }

    @Test func projectRootSnapshotUsesFixedRetentionKOfEight() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let stream = try await makeSegmentedWorktreeStream(
            store, sessionID: nil, ownerDeviceID: "host-A", segments: [4, 4, 4])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .full, now: now, fullModePolicy: fullModePolicy(k: 1))

        #expect(report.outcome == .completed)
        #expect(report.fullMode?.kProtectedManifests == 8)
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        let page = try #require(ledger[HydrangeaStoredHeadKey(head: stream.head)])
        #expect(page.ledger.first {
            $0.root.manifestID == stream.boundaryRoots[0]
        }?.state == .retired)
        #expect(page.ledger.first {
            $0.root.manifestID == stream.boundaryRoots[1]
        }?.state != .retired)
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

    /// The ex-replica rule stays blocked pending authoritative replica-set membership. A caller
    /// asserting `projectUnretained` under `.full` is asserting a fact nothing in this build can
    /// confirm, so the pass declines rather than quietly demote the assertion to an ordinary one.
    @Test func gcFullModeRefusesAnAssertedReplicaDropAndDeletesNothing() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        try await makeSegmentedWorktreeStream(store, segments: [2, 2, 2, 2])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let dropped = HydrangeaRetention(projectUnretained: true, sweepMinAge: 3600)
        let blobsBefore = try storedBlobIDs(root: root)
        let ledgerBefore = try #require(await store.retentionLedger(project: projectUUID))

        let report = await store.collectGarbage(
            project: projectUUID, policy: dropped, mode: .full, now: now,
            fullModePolicy: fullModePolicy())
        #expect(report.outcome == .blockedRetentionMetadata)
        #expect(report.blockedReason?.code == .retentionReplicaStateUnavailable)
        #expect(report.fullMode?.status == .blockedReplicaState)
        #expect(report.manifestFilesRemoved == 0)
        #expect(try storedBlobIDs(root: root) == blobsBefore)
        #expect(await store.retentionLedger(project: projectUUID) == ledgerBefore)

        // Under the shipping modes the same flag stays what it has always been: ignored.
        let ignored = await store.collectGarbage(
            project: projectUUID, policy: dropped, mode: .orphanOnly, now: now)
        #expect(ignored.outcome == .completed)
        #expect(ignored.manifestFilesRemoved == 0)
        #expect(try storedBlobIDs(root: root) == blobsBefore)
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

    /// K larger than the live segment walks whole checkpoint segments newest-first. A two-manifest
    /// live segment needs two three-manifest predecessors to cover K = 7; the two-manifest oldest
    /// segment is outside the bound and is released. Counting each boundary root as one manifest
    /// would incorrectly keep every segment in this fixture.
    @Test func gcFullModeCoverageReachesBackAcrossSeveralSegments() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let built = try await makeSegmentedWorktreeStream(
            store, segments: [2, 3, 3, 2])
        #expect(built.boundaryRoots.count == 3)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy(k: 7))
        #expect(report.outcome == .completed)
        let detail = try #require(report.fullMode)
        #expect(detail.status == .ready)
        #expect(detail.kProtectedManifests == 7)
        #expect(detail.checkpointSegments == 3)
        #expect(report.manifestFilesRemoved == 2)

        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        let page = try #require(ledger[built.head.key])
        #expect(Set(page.ledger.filter { $0.state == .retired }.map(\.root.manifestID))
            == Set(built.boundaryRoots.prefix(1)))
        #expect(Set(page.advertisedRoots) == Set(built.boundaryRoots.suffix(2)))
        for id in built.segments.prefix(1).flatMap({ $0 }) {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) == nil)
        }
        for id in built.segments.suffix(3).flatMap({ $0 }) {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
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

    /// Peer assertions are untrusted input. If two claimed boundary roots share one parent chain,
    /// a manifest already counted through the newer root contributes zero through the older one.
    @Test func gcFullModeCountsSharedBoundaryAncestorsOnlyOnceTowardK() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        func node(_ label: String, seq: UInt64, parent: String? = nil) async throws
            -> (String, HydrangeaManifest)
        {
            let shard = try await putShard(store, payload: label)
            return try await putManifest(
                store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: seq,
                parent: parent, shards: [shard])
        }
        let oldest = try await node("oldest-independent", seq: 1)
        let sharedAncestor = try await node("shared-ancestor", seq: 2)
        let chainedRoot = try await node(
            "malicious-boundary", seq: 3, parent: sharedAncestor.0)
        let live = try await node("live", seq: 4)
        let roots = [oldest, sharedAncestor, chainedRoot].map { entry in
            HydrangeaRetainedRestoreRoot(
                manifestID: entry.0, ownerGeneration: 1,
                snapshotSeq: entry.1.snapshotSeq,
                successorCheckpointManifestID: live.0)
        }
        let head = checkpointHead(live.1.head(manifestID: live.0), retaining: roots)
        let page = HydrangeaRetentionStreamLedger(
            key: head.key, head: HydrangeaRetentionHeadStamp(head),
            advertisedRoots: roots.map(\.manifestID),
            ledger: roots.map { .init(root: $0, state: .active) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([head]).write(to: headsURL(root: root), options: .atomic)
        try encoder.encode(HydrangeaRetentionLedger(streams: [page]).normalized()).write(
            to: retentionLedgerURL(root: root), options: .atomic)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy(k: 4))

        #expect(report.outcome == .completed)
        #expect(report.fullMode?.kProtectedManifests == 4)
        #expect(report.fullMode?.checkpointSegments == 4)
        #expect(report.manifestFilesRemoved == 0)
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(try #require(ledger[head.key]).ledger.allSatisfy { $0.state != .retired })
    }

    /// A legacy-writer gap is a per-stream retirement block. With no independently orphaned
    /// content, the full pass completes as an orphan sweep but reports the exact partial block and
    /// changes neither the ledger nor a byte in the store.
    @Test func gcFullModeGapOnlyStreamIsAnExactZeroDeletionBlock() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let built = try await makeSegmentedWorktreeStream(
            store, sessionID: "gapped", segments: [2, 2, 2, 8])
        let bareShard = try await putShard(store, payload: "legacy writer")
        let (bareID, bareManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "gapped", gen: 1, seq: 99,
            parent: built.head.manifestID, shards: [bareShard])
        try await store.advanceHead(bareManifest.head(manifestID: bareID))
        let before = try storedBlobIDs(root: root)
        let ledgerBefore = try #require(await store.retentionLedger(project: projectUUID))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))

        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now,
            fullModePolicy: fullModePolicy(sessions: ["gapped": .active]))
        #expect(report.outcome == .completed)
        #expect(report.blockedReason == nil)
        #expect(report.fullMode?.status == .blockedLegacyWriterGap)
        #expect(report.fullMode?.permanentRoots == 3)
        #expect(report.manifestFilesEligible == 0)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesEligible == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(try storedBlobIDs(root: root) == before)
        #expect(await store.retentionLedger(project: projectUUID) == ledgerBefore)
    }

    /// A stream a legacy writer has moved retires nothing: this member can no longer establish
    /// what that writer keeps. The gap is per stream, so the project's other streams still plan.
    @Test func gcFullModeFreezesAGappedStreamAndStillPlansTheOthers() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let gapped = try await makeSegmentedWorktreeStream(
            store, sessionID: "gapped", segments: [2, 2, 2, 8])
        let clean = try await makeSegmentedWorktreeStream(
            store, sessionID: "clean", segments: [2, 2, 2, 8])

        // A writer that cannot speak retention advances the first stream. The gap is sticky.
        let bareShard = try await putShard(store, payload: "legacy writer")
        let (bareID, bareManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "gapped", gen: 1, seq: 99,
            parent: gapped.head.manifestID, shards: [bareShard])
        try await store.advanceHead(bareManifest.head(manifestID: bareID))
        let afterGap = try #require(await store.retentionLedger(project: projectUUID))
        #expect(afterGap[gapped.head.key]?.legacyWriterGap == true)
        #expect(afterGap[clean.head.key]?.legacyWriterGap == false)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now,
            fullModePolicy: fullModePolicy(sessions: ["gapped": .active, "clean": .active]))
        #expect(report.outcome == .completed)
        #expect(report.fullMode?.status == .partiallyBlocked)
        // One stream planned; the gapped one was never measured.
        #expect(report.fullMode?.checkpointSegments == 1)

        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(try #require(ledger[gapped.head.key]).ledger.allSatisfy { $0.state != .retired })
        for id in gapped.segments.flatMap({ $0 }) + [bareID] {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
        // The clean stream's live segment already holds K = 8, so all three of its roots go.
        #expect(Set(try #require(ledger[clean.head.key]).ledger
            .filter { $0.state == .retired }.map(\.root.manifestID))
            == Set(clean.boundaryRoots))
        #expect(report.manifestFilesRemoved == 6)
        for id in clean.segments.prefix(3).flatMap({ $0 }) {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) == nil)
        }
        for id in clean.segments[3] {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
    }

    /// Two things a local K bound has no standing to shorten: an archived session's chain, which
    /// §7.3 preserves indefinitely, and a root from an owner generation the current head has left
    /// behind, which is another device's history to release, not ours.
    @Test func gcFullModeNeverRetiresArchivedSessionsOrOlderGenerations() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        let archived = try await makeSegmentedWorktreeStream(
            store, sessionID: "archived", segments: [2, 2, 2, 8])
        let handed = try await makeSegmentedWorktreeStream(
            store, sessionID: "handed", segments: [2, 2, 2, 8])

        // A generation handover: a parentless generation-2 checkpoint severs the generation-1
        // head, so every root on that page now names a generation this head has left behind.
        let takeoverShard = try await putShard(store, payload: "generation 2 takeover")
        let (takeoverID, takeoverManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "handed", gen: 2, seq: 1,
            shards: [takeoverShard])
        var carried = handed.head.retention?.retainedRestoreRoots ?? []
        carried.append(retainedRoot(handed.head, successor: takeoverID))
        try await store.advanceHeadWithRetention(
            checkpointHead(takeoverManifest.head(manifestID: takeoverID), retaining: carried))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now,
            fullModePolicy: fullModePolicy(sessions: ["archived": .archived, "handed": .active]))
        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        // The archived session is declined by name; the handed-over page is planned and simply
        // finds nothing it is entitled to touch.
        #expect(report.fullMode?.status == .partiallyBlocked)
        #expect(report.fullMode?.checkpointSegments == 1)
        #expect(report.fullMode?.retainedRestoreRoots == 7)
        #expect(report.fullMode?.permanentRoots == 7)

        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(ledger.streams.allSatisfy { $0.ledger.allSatisfy { $0.state != .retired } })
        for id in (archived.segments + handed.segments).flatMap({ $0 }) + [takeoverID] {
            #expect(await store.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
    }

    /// `legacyPreserved` is permanent by construction: nothing on this member can establish that
    /// such a segment became unwanted rather than merely unaccounted for, so no amount of
    /// coverage arithmetic may release it.
    @Test func gcFullModeNeverRetiresALegacyPreservedRoot() async throws {
        let root = try tempRoot()
        let store = makeStore(root: root)
        // A pre-Stage-2a store: a live chain, plus a severed segment nothing can account for.
        let strandedShard = try await putShard(store, payload: "severed by an older build")
        let (strandedID, _) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 1,
            shards: [strandedShard])
        let liveShard = try await putShard(store, payload: "live tip")
        let (liveID, liveManifest) = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "s1", gen: 1, seq: 2,
            shards: [liveShard])
        try await store.advanceHead(liveManifest.head(manifestID: liveID))
        let adopted = try await store.ensureRetentionLedger(project: projectUUID)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1")
        #expect(try #require(adopted[key]).ledger
            .first { $0.root.manifestID == strandedID }?.state == .legacyPreserved)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600),
            mode: .full, now: now, fullModePolicy: fullModePolicy())
        #expect(report.outcome == .completed)
        // This adopted legacy head has no recognised assertion, so the store's own vocabulary
        // rule blocks retirement for the page even though the legacy-preserved classification
        // independently makes its only root permanent.
        #expect(report.fullMode?.status == .blockedHeadVocabulary)
        #expect(report.fullMode?.permanentRoots == 1)
        #expect(report.manifestFilesRemoved == 0)
        #expect(await store.manifestBlob(id: strandedID, projectUUID: projectUUID) != nil)
        #expect(await store.shard(id: strandedShard.id, projectUUID: projectUUID) != nil)

        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(try #require(ledger[key]).ledger.allSatisfy { $0.state == .legacyPreserved })
    }

    /// The transitions are persisted before the candidate set is recomputed, so a process killed
    /// between the two leaves roots marked retired whose bytes are still on disk. That is
    /// over-retention, and the next pass simply collects it. The reverse order would leave a root
    /// still claiming to be retained whose segment this pass had already unlinked — the one loss
    /// the ledger exists to prevent.
    @Test func gcFullModeResumesAfterDeletionFailureFollowingCommittedRetirement() async throws {
        struct Killed: Error {}
        let root = try tempRoot()
        let built = try await makeSegmentedWorktreeStream(
            makeStore(root: root), segments: [2, 2, 2, 8])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
        let retention = HydrangeaRetention(sweepMinAge: 3600)
        let stranded = built.segments.prefix(3).flatMap { $0 }

        // Pass one commits the ledger and then unlinks precisely nothing.
        let held = key
        let dying = HydrangeaShardStore(
            root: root, keyProvider: { _ in held }, removeItem: { _ in throw Killed() })
        let first = await dying.collectGarbage(
            project: projectUUID, policy: retention, mode: .full, now: now,
            fullModePolicy: fullModePolicy())
        #expect(first.outcome == .completed)
        #expect(first.manifestFilesRemoved == 0)
        #expect(first.deletionFailures > 0)
        let ledgerAfterCrash = try #require(await dying.retentionLedger(project: projectUUID))
        #expect(Set(try #require(ledgerAfterCrash[built.head.key]).ledger
            .filter { $0.state == .retired }.map(\.root.manifestID)) == Set(built.boundaryRoots))
        for id in stranded {
            #expect(await dying.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }

        // The next pass reopens the same directory and finishes the job. Nothing reachable was
        // lost on the way through, and no root is left claiming to be retained.
        let reopened = makeStore(root: root)
        let second = await reopened.collectGarbage(
            project: projectUUID, policy: retention, mode: .full, now: now,
            fullModePolicy: fullModePolicy())
        #expect(second.outcome == .completed)
        #expect(second.deletionFailures == 0)
        #expect(second.manifestFilesRemoved == stranded.count)
        for id in stranded {
            #expect(await reopened.manifestBlob(id: id, projectUUID: projectUUID) == nil)
        }
        for id in built.segments[3] {
            #expect(await reopened.manifestBlob(id: id, projectUUID: projectUUID) != nil)
        }
        #expect(
            await reopened.manifestBlob(id: built.head.manifestID, projectUUID: projectUUID) != nil)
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

    /// The shipping modes ignore the policy entirely: same fixture, same floor, same report —
    /// with a full-mode policy in hand and without one. This is the Stage 2a regression guard.
    @Test func gcFullModePolicyChangesNothingUnderReportOnlyOrOrphanOnly() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func fixture() async throws -> (root: URL, store: HydrangeaShardStore) {
            let root = try tempRoot()
            let store = makeStore(root: root)
            try await makeSegmentedWorktreeStream(store, segments: [2, 2, 2, 8])
            // An orphan the shipping modes are entitled to reclaim, so this is not a comparison
            // between two passes that both did nothing.
            let orphanShard = try await putShard(store, payload: "orphan")
            try await putManifest(
                store, stream: .history, sessionID: "detached", gen: 1, seq: 1,
                shards: [orphanShard])
            try backdateFiles(in: root, to: now.addingTimeInterval(-86_400))
            return (root, store)
        }
        let retention = HydrangeaRetention(sweepMinAge: 3600)
        // The report's one measurement, not a policy outcome: the process's sampled memory
        // footprint over the pass, which anything else allocating in the test process moves.
        // Every other field (the timestamps are `now`) is compared exactly.
        func outcome(_ report: HydrangeaGCProjectReport) -> HydrangeaGCProjectReport {
            var normalized = report
            normalized.peakFootprintDeltaBytes = nil
            return normalized
        }

        let plain = try await fixture()
        let policied = try await fixture()
        let withoutPolicy = outcome(await plain.store.collectGarbage(
            project: projectUUID, policy: retention, mode: .reportOnly, now: now))
        let withPolicy = outcome(await policied.store.collectGarbage(
            project: projectUUID, policy: retention, mode: .reportOnly, now: now,
            fullModePolicy: fullModePolicy()))
        #expect(withoutPolicy == withPolicy)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(withoutPolicy) == encoder.encode(withPolicy))
        #expect(withPolicy.fullMode == nil)
        #expect(withPolicy.manifestFilesEligible == 1)
        #expect(withPolicy.manifestFilesRemoved == 0)

        let plainSweep = try await fixture()
        let policiedSweep = try await fixture()
        let sweptWithout = outcome(await plainSweep.store.collectGarbage(
            project: projectUUID, policy: retention, mode: .orphanOnly, now: now))
        let sweptWith = outcome(await policiedSweep.store.collectGarbage(
            project: projectUUID, policy: retention, mode: .orphanOnly, now: now,
            fullModePolicy: fullModePolicy()))
        #expect(sweptWithout == sweptWith)
        #expect(try encoder.encode(sweptWithout) == encoder.encode(sweptWith))
        #expect(sweptWith.fullMode == nil)
        #expect(sweptWith.manifestFilesRemoved == 1)
        // No boundary root moved: retirement is `.full`'s business and nobody else's.
        let ledger = try #require(await policiedSweep.store.retentionLedger(project: projectUUID))
        #expect(ledger.streams.allSatisfy { $0.ledger.allSatisfy { $0.state != .retired } })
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

private actor HydrangeaGCTestGate {
    private var parked = false
    private var released = false
    private var parkWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func park() async {
        parked = true
        let waiters = parkWaiters
        parkWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilParked() async {
        guard !parked else { return }
        await withCheckedContinuation { parkWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private actor HydrangeaGCTestSignal {
    private var count = 0

    func record() { count += 1 }
    func value() -> Int { count }
}

private final class HydrangeaGCSynchronousGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var blocked = false
    private var released = false

    func blockOnce() {
        condition.lock()
        guard !blocked else {
            condition.unlock()
            return
        }
        blocked = true
        condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
    }

    func waitUntilBlocked() async {
        while !isBlocked() { await Task.yield() }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    private func isBlocked() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return blocked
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

    var lastWrite: Data? {
        lock.lock()
        defer { lock.unlock() }
        return writes.last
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

    @Test func strictUsageCountsEveryProjectFile() async throws {
        let root = try tempRoot()
        let first = UUID(uuidString: "45103E77-58C7-4C20-8217-EA624AF60F0C")!
        let second = UUID(uuidString: "EA4C681F-BF13-47CC-A8CB-7B014FA00BAA")!
        let files: [(UUID, String, Int)] = [
            (first, "objects/quarantine/q", 3),
            (first, "manifests/aa/m", 5),
            (first, "heads.json", 7),
            (first, "holding-ledger.json", 11),
            (first, "retention-roots.json", 13),
            (second, "objects/bb/s", 17),
        ]
        for (project, path, count) in files {
            let url = root.appendingPathComponent(project.uuidString).appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0xA5, count: count).write(to: url)
        }

        let inventory = try await store(root).strictTotalUsage()
        #expect(inventory.bytesByProject[first] == 39)
        #expect(inventory.bytesByProject[second] == 17)
        #expect(inventory.bytesTotal == 56)
    }

    @Test func strictKnownProjectsThrowsWhenRootCannotBeEnumerated() async throws {
        let root = try tempRoot()
        try FileManager.default.removeItem(at: root)
        try Data("not a directory".utf8).write(to: root)
        await #expect(throws: (any Error).self) {
            _ = try await store(root).strictKnownProjects()
        }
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
