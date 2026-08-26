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
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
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
