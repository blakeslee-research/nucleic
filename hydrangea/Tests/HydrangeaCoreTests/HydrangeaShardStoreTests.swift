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
        gen: UInt64, seq: UInt64, parent: String? = nil, shards: [HydrangeaManifest.ShardRef]
    ) async throws -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream, sessionID: sessionID,
            ownerDeviceID: "host-A", ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: shards,
            createdAtMs: 1_752_000_000_000 + seq)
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

    /// The tally is rate-limited so a polling viewer can't rewalk tens of thousands of blobs
    /// every tick — but each refresh is a fresh walk, so the numbers can't drift from disk.
    @Test func usageIsRateLimitedButNeverDrifts() async throws {
        let store = makeStore(root: try tempRoot())
        let t0 = Date()
        _ = try await putShard(store, payload: "first")
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)

        _ = try await putShard(store, payload: "second")
        // Inside the TTL: the cached tally is served, so the new shard isn't visible yet.
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)
        // Past it: rewalked from the filesystem, which is the only source of truth.
        let later = t0.addingTimeInterval(HydrangeaShardStore.usageCacheTTL + 1)
        #expect(await store.usage(project: projectUUID, now: later).shardCount == 2)
    }

    @Test func evictClearsTheUsageTally() async throws {
        let store = makeStore(root: try tempRoot())
        let t0 = Date()
        _ = try await putShard(store, payload: "evict me")
        #expect(await store.usage(project: projectUUID, now: t0).shardCount == 1)
        try await store.evict(project: projectUUID)
        // Same instant, so only invalidation (not the TTL) can make this honest.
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
        try await store.evict(project: projectUUID)
        #expect(await store.shard(id: ref.id, projectUUID: projectUUID) == nil)
        #expect(
            !FileManager.default.fileExists(
                atPath: root.appendingPathComponent(projectUUID.uuidString).path))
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

    func failNextWrite() {
        lock.lock()
        failNext = true
        lock.unlock()
    }

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        let shouldFail = failNext
        failNext = false
        lock.unlock()
        if shouldFail { throw Refusal() }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
