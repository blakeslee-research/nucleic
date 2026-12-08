import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1039, atlas: GC of project 39E59D6F (275,190 manifests) never completed in any build.
/// The standby's converge-follow opened an activity lease every ~2.5 minutes for at least two
/// seconds, and every pass stopped in its warm phase two seconds after the lease opened —
/// `gc pass: project=39E59D6F outcome=skippedBusy abortedBusy=true busy=activityLease
/// leaseHolder=HydrangeaProjectMaterialization.swift:1108 leaseAgeMs=2000 … abortedAt=warm`,
/// 38 times in 76 minutes, 8-17 s and up to 537 MB each, nothing collected.
///
/// 1040: the warm phase only reads, so it runs beside activity and is never stopped by a lease;
/// it is resumable (what it walked is kept across passes) and bounded (one fan-out per batch).
/// The exclusive tail waits, bounded, for the leases to close, and then runs without suspending.
@Suite("Hydrangea shard store GC: warm beside activity, exclusive tail")
struct HydrangeaGCBesideActivityTests {
    private let projectUUID = UUID(uuidString: "3E59D6F0-1040-4C55-A518-A4DE26EF8313")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 ^ 0x5A) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    private actor Latch {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }

    // MARK: - Fixture plumbing

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-gc-beside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every stamp (manifest and fan-out directory) counts as settled at once, so the cache's
    /// hits do not depend on how freshly the fixture was written; no unchanged mark is recorded,
    /// so no pass is skipped as unchanged.
    private func prepare(_ store: HydrangeaShardStore) async {
        let held = key
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        await store.setGCTailLeaseWait(.seconds(10), poll: .milliseconds(5))
    }

    private func makeStore(root: URL) async -> HydrangeaShardStore {
        let held = key
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in held })
        await prepare(store)
        return store
    }

    private func putShard(
        _ store: HydrangeaShardStore, payload: String
    ) async throws -> HydrangeaManifest.ShardRef {
        let sealed = try crypto.seal(Data(payload.utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return .init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))
    }

    @discardableResult
    private func putManifest(
        _ store: HydrangeaShardStore, sessionID: String, seq: UInt64,
        shards: [HydrangeaManifest.ShardRef] = []
    ) async throws -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: sessionID,
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: nil, payloadKind: .gitPack, shards: shards,
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return (sealed.id, manifest)
    }

    private func shardPath(_ root: URL, _ id: String) -> String {
        root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id).path
    }

    private func backdate(_ path: String) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: path)
    }

    private func waitUntilTailWaiting(_ store: HydrangeaShardStore) async throws {
        for _ in 0..<2_000 {
            if await store.gcTailWaiting(project: projectUUID) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the pass never reached its tail's door")
    }

    // MARK: - The warm phase runs beside activity

    // MARK: - The tail wait runs out

    // MARK: - The tail's delta

    // MARK: - Safety of the exclusive tail

    /// A publication that starts while the pass waits at its tail's door takes its own lease, so
    /// the pass keeps waiting while the publication's shard is not yet referenced, and sweeps
    /// only after the head names it. An old orphan is swept to show the sweep ran, and `now` is
    /// set an hour ahead so no blob is protected by age: only the lease protects the new shard.
    @Test func aBlobReferencedByAPublicationThatStartsDuringTheTailWaitIsNotSwept() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let kept = try await putShard(store, payload: "kept")
        let head = try await putManifest(store, sessionID: "head", seq: 1, shards: [kept])
        try await store.advanceHead(head.manifest.head(manifestID: head.id))
        let orphan = try await putShard(store, payload: "orphan")
        try backdate(shardPath(root, orphan.id))

        // A lease opens during the warm phase and stays until the publication has begun.
        let once = Once()
        let acquired = Latch()
        let releaseFirst = Latch()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in
            guard once.claim() else { return }
            Task {
                await store.withProjectActivity(project: project) {
                    await acquired.open()
                    await releaseFirst.wait()
                }
            }
            await acquired.wait()
        }
        let policy = HydrangeaRetention(sweepMinAge: 0)
        let future = Date().addingTimeInterval(3600)
        let pass = Task {
            await store.collectGarbage(
                project: project, policy: policy, mode: .orphanOnly, now: future)
        }
        try await waitUntilTailWaiting(store)

        // The publication: shard first (unreferenced), then manifest, then head.
        let shardPut = Latch()
        let finish = Latch()
        let sealedShard = try crypto.seal(Data("published-during-tail".utf8))
        let published = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "published",
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: 1,
            parentManifest: nil, payloadKind: .gitPack,
            shards: [.init(id: sealedShard.id, byteCount: UInt64(sealedShard.ciphertext.count))],
            createdAtMs: 1_752_000_000_100)
        let sealedManifest = try published.sealed(with: crypto)
        let publication = Task {
            try await store.withProjectActivity(project: project) {
                try await store.putShard(
                    ciphertext: sealedShard.ciphertext, expectedID: sealedShard.id,
                    projectUUID: project)
                await shardPut.open()
                await finish.wait()
                try await store.putManifest(
                    ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
                    projectUUID: project)
                try await store.advanceHead(published.head(manifestID: sealedManifest.id))
            }
        }
        await shardPut.wait()
        // The first lease closes; the publication's is still open over its unreferenced shard.
        await releaseFirst.open()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await store.gcTailWaiting(project: projectUUID))
        #expect(await store.garbageCollectionPassStats(project: projectUUID) == nil)
        #expect(FileManager.default.fileExists(atPath: shardPath(root, sealedShard.id)))

        await finish.open()
        try await publication.value
        let report = await pass.value

        #expect(report.outcome == .completed)
        #expect(report.shardFilesRemoved == 1)
        #expect(!FileManager.default.fileExists(atPath: shardPath(root, orphan.id)))
        #expect(FileManager.default.fileExists(atPath: shardPath(root, sealedShard.id)))
        #expect(FileManager.default.fileExists(atPath: shardPath(root, kept.id)))
        #expect(await store.shard(id: sealedShard.id, projectUUID: projectUUID) != nil)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedAt == nil)
        #expect(stats.tailWaitMs >= 100)
        await store.setGarbageCollectionWarmHook(nil)
    }

    // MARK: - Bounded memory (1041)
    //
    // Canary 1040, octopus: the first pass after a relaunch over 39E59D6F (292,342 manifests)
    // peaked 2.5 GB over its start, 1.33 GB of it in the tail, which listed every manifest and
    // shard as URLs and checked every reachable shard through `resourceValues` in one actor turn.
    // The tail now streams one fan-out at a time and names an unchanged fan-out from the graph.

    // MARK: - The tail's breakdown (1043)

    /// A field of a `gc pass` line, by name: tests read the line this way, never by position.
    private static func field(_ name: String, in line: String) -> String? {
        for part in line.split(separator: " ") {
            let pieces = part.split(separator: "=", maxSplits: 1)
            if pieces.count == 2, pieces[0] == name { return String(pieces[1]) }
        }
        return nil
    }

}
