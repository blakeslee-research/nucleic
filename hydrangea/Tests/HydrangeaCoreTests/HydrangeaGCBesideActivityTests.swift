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

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        @discardableResult
        func increment() -> Int { lock.withLock { count += 1; return count } }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }

    /// Blocks the thread that calls it (the store's, inside the synchronous tail) until released.
    private final class SynchronousGate: @unchecked Sendable {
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

    private func waitForLeasesToClose(_ store: HydrangeaShardStore) async throws {
        while await store.oldestActivityLease(project: projectUUID) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - The warm phase runs beside activity

    /// Short leases open and close again and again while the warm phase decodes — the
    /// converge-follow's shape on atlas, compressed — and one is still open when it finishes.
    /// No lease stops the warm phase; the pass waits at its tail's door for the gap and completes
    /// in it, having decoded every manifest exactly once.
    @Test func aLeaseOpeningRepeatedlyDuringTheWarmPhaseDoesNotAbortItAndThePassCompletesInAGap()
        async throws
    {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let total = 12
        for index in 0..<total {
            try await putManifest(store, sessionID: "busy-\(index)", seq: 1)
        }
        let leasesOpened = Count()
        let warmYields = Count()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            warmYields.increment()
            guard decoded % 3 == 0 else { return }
            leasesOpened.increment()
            // The last lease outlives the warm phase, so the tail has to wait for it.
            let holdMs = decoded == total ? 250 : 20
            let acquired = Latch()
            Task {
                await store.withProjectActivity(project: project) {
                    await acquired.open()
                    try? await Task.sleep(for: .milliseconds(holdMs))
                }
            }
            await acquired.wait()
        }

        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(report.outcome == .reportOnly)
        #expect(leasesOpened.value == total / 3)
        #expect(warmYields.value == total)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedAt == nil)
        #expect(stats.abortedBusy == false)
        #expect(stats.busy == nil)
        #expect(stats.manifests == total)
        #expect(stats.decodedThisPass == total)
        #expect(stats.tailWaitMs >= 50)
        #expect(stats.resumed == false)
        #expect(stats.line.contains(" tailWaitMs=\(stats.tailWaitMs) resumed=false decodedThisPass=\(total)"))
        #expect(await store.gcWanted(project: projectUUID) == false)
        #expect(await store.gcTailWaiting(project: projectUUID) == false)
        try await waitForLeasesToClose(store)
        await store.setGarbageCollectionWarmHook(nil)
    }

    // MARK: - The tail wait runs out

    /// A lease held through the whole tail wait ends the pass `skippedBusy abortedAt=tail`, with
    /// the warm phase's work kept. The next pass starts at the tail: it walks no fan-out, decodes
    /// nothing, and says it resumed.
    @Test func aLeaseHeldThroughTheTailWaitEndsAtTheTailAndTheNextPassDecodesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await store.setGCTailLeaseWait(.milliseconds(200), poll: .milliseconds(5))
        let total = 10
        for index in 0..<total {
            try await putManifest(store, sessionID: "held-\(index)", seq: 1)
        }
        let once = Once()
        let acquired = Latch()
        let release = Latch()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in
            guard once.claim() else { return }
            Task {
                await store.withProjectActivity(project: project) {
                    await acquired.open()
                    await release.wait()
                }
            }
            await acquired.wait()
        }

        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(skipped.outcome == .skippedBusy)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedAt == "tail")
        #expect(stats.abortedBusy == false)
        #expect(stats.busy == .activityLease)
        #expect(stats.leaseHolder?.contains("HydrangeaGCBesideActivityTests.swift:") == true)
        #expect((stats.leaseAgeMs ?? 0) >= 150)
        #expect(stats.tailWaitMs >= 150)
        #expect(stats.manifests == total)
        #expect(stats.decodedThisPass == total)
        #expect(stats.line.hasSuffix(" decodedThisPass=\(total) abortedAt=tail"))
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == total)
        let warm = try #require(await store.garbageCollectionWarmState(project: projectUUID))
        #expect(!warm.walked.isEmpty)
        #expect(warm.walked.values.reduce(0) { $0 + $1.manifests } == total)
        #expect(warm.pendingResume)
        #expect(await store.gcWanted(project: projectUUID))

        // The lease closes; the retry (the producer's busy backoff) starts at the tail.
        await release.open()
        try await waitForLeasesToClose(store)
        let yieldsBefore = Count()
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in yieldsBefore.increment() }
        let decodesBefore = await store.manifestDecodeCount
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(finished.outcome == .reportOnly)
        #expect(finished.manifestCount == total)
        let retry = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(retry.decodedThisPass == 0)
        #expect(retry.resumed)
        #expect(retry.abortedAt == nil)
        #expect(retry.tailWaitMs == 0)
        #expect(retry.line.contains(" resumed=true decodedThisPass=0"))
        // No fan-out walked again: the warm phase never yielded.
        #expect(yieldsBefore.value == 0)
        #expect(await store.manifestDecodeCount - decodesBefore == 0)
        #expect(await store.garbageCollectionWarmState(project: projectUUID)?.pendingResume == false)
        #expect(await store.gcWanted(project: projectUUID) == false)
        await store.setGarbageCollectionWarmHook(nil)
    }

    // MARK: - The tail's delta

    /// A manifest published while the warm phase runs — after the warm phase has listed the
    /// fan-outs, so it cannot walk it — is picked up by the tail: re-listed, decoded (the delta),
    /// and counted.
    @Test func aManifestAddedDuringTheWarmPhaseIsPickedUpByTheTailsDelta() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let total = 4
        for index in 0..<total {
            try await putManifest(store, sessionID: "early-\(index)", seq: 1)
        }
        let once = Once()
        let warmDecoded = Count()
        let added = Latch()
        let late = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "late",
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: 9,
            parentManifest: nil, payloadKind: .gitPack, shards: [],
            createdAtMs: 1_752_000_000_009)
        let sealedLate = try late.sealed(with: crypto)
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            warmDecoded.increment()
            // After the last listed manifest: every fan-out the warm phase listed is walked.
            guard decoded == total, once.claim() else { return }
            Task {
                try? await store.putManifest(
                    ciphertext: sealedLate.ciphertext, expectedID: sealedLate.id,
                    projectUUID: project)
                await added.open()
            }
            await added.wait()
        }

        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(report.outcome == .reportOnly)
        #expect(report.manifestCount == total + 1)
        // The warm phase decoded the four it listed; the tail decoded the fifth.
        #expect(warmDecoded.value == total)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.manifests == total + 1)
        #expect(stats.decodedThisPass == total + 1)
        let graph = try #require(await store.cachedManifestGraph(project: projectUUID))
        #expect(graph.presentCount == total + 1)
        #expect(graph.presentNode(sealedLate.id) != nil)
        await store.setGarbageCollectionWarmHook(nil)
    }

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

    /// Once the tail's door is passed nothing suspends: a publication that starts while the sweep
    /// is running cannot even take its lease until the pass has returned, so everything it puts
    /// lands after the sweep and survives it.
    @Test func aPublicationStartingWhileTheTailSweepsRunsAfterThePass() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = key
        let gate = SynchronousGate()
        let store = HydrangeaShardStore(
            root: root, keyProvider: { _ in held },
            removeItem: { url in
                gate.blockOnce()
                try FileManager.default.removeItem(at: url)
            })
        await prepare(store)
        let orphan = try await putShard(store, payload: "swept")
        try backdate(shardPath(root, orphan.id))
        let project = projectUUID
        let future = Date().addingTimeInterval(3600)

        let pass = Task {
            await store.collectGarbage(
                project: project, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly,
                now: future)
        }
        await gate.waitUntilBlocked()
        // The pass is inside its tail, blocked in the sweep's first removal.
        let entered = Count()
        let sealedShard = try crypto.seal(Data("published-during-sweep".utf8))
        let publication = Task {
            try await store.withProjectActivity(project: project) {
                entered.increment()
                try await store.putShard(
                    ciphertext: sealedShard.ciphertext, expectedID: sealedShard.id,
                    projectUUID: project)
            }
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(entered.value == 0)

        gate.release()
        let report = await pass.value
        try await publication.value

        #expect(report.shardFilesRemoved == 1)
        #expect(entered.value == 1)
        #expect(!FileManager.default.fileExists(atPath: shardPath(root, orphan.id)))
        #expect(FileManager.default.fileExists(atPath: shardPath(root, sealedShard.id)))
    }
}
