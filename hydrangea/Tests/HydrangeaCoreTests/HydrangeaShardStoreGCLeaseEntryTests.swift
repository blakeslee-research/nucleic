import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1033, atlas: `gc project=39E59D6F … outcome=skippedBusy busy=activityLease` eleven times
/// in two hours, each attempt costing 8-69 s and a 340-507 MB footprint delta because the pass
/// listed, sorted and decoded the project's manifests before it looked at the lease that was
/// going to turn it away. An open lease now turns the pass away at entry, before any of that, and
/// the pass line says who holds the lease and for how long.
@Suite("Hydrangea shard store GC: lease checked at entry")
struct HydrangeaShardStoreGCLeaseEntryTests {
    private let projectUUID = UUID(uuidString: "6A1C2D3E-4F50-6172-8394-A5B6C7D8E9F2")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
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
        func increment() { lock.withLock { count += 1 } }
    }

    private final class Reliefs: @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [String] = []
        var seen: [String] { lock.withLock { reasons } }
        func record(_ reason: String) { lock.withLock { reasons.append(reason) } }
    }

    private func makeStore(root: URL) -> HydrangeaShardStore {
        let held = key
        return HydrangeaShardStore(root: root, keyProvider: { _ in held })
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-gc-lease-entry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func putManifest(_ store: HydrangeaShardStore, sessionID: String, seq: UInt64) async throws {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: sessionID,
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: nil, payloadKind: .gitPack, shards: [],
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
    }

    /// Opens a lease on `store` and returns once it is held, with the latch that ends it.
    private func holdLease(on store: HydrangeaShardStore) async -> (release: Latch, done: Task<Void, Never>) {
        let acquired = Latch()
        let release = Latch()
        let project = projectUUID
        let done = Task {
            await store.withProjectActivity(project: project) {
                await acquired.open()
                await release.wait()
            }
        }
        await acquired.wait()
        return (release, done)
    }

    @Test func aHeldLeaseSkipsThePassBeforeAnyManifestIsListedOrDecoded() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        for index in 0..<6 {
            try await putManifest(store, sessionID: "leased-\(index)", seq: 1)
        }
        let warmed = Count()
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in warmed.increment() }
        let reliefs = Reliefs()
        await store.setGarbageCollectionPressureRelief { reliefs.record($0) }

        let (release, leaseTask) = await holdLease(on: store)
        let decodesBefore = await store.manifestDecodeCount
        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(skipped.outcome == .skippedBusy)
        #expect(await store.manifestDecodeCount - decodesBefore == 0)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.outcome == .skippedBusy)
        #expect(stats.busy == .activityLease)
        // The warm phase's own decodes are not in `manifestDecodeCount`: the pass line's are.
        #expect(stats.manifestsDecoded == 0)
        #expect(stats.manifests == 0)
        #expect(warmed.value == 0)
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount ?? 0 == 0)
        // A pass that listed and decoded nothing allocated nothing worth a relief.
        try await Task.sleep(for: .milliseconds(100))
        #expect(reliefs.seen.isEmpty)

        await release.open()
        await leaseTask.value
        await store.setGarbageCollectionWarmHook(nil)
        // Lease gone: the very next pass runs.
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        let finishedStats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(finishedStats.busy == nil)
        #expect(finishedStats.leaseHolder == nil)
        #expect(finishedStats.manifests == 6)
    }

    @Test func theSkippedPassLineNamesTheLeaseHolderAndItsAge() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        try await putManifest(store, sessionID: "aged", seq: 1)

        let (release, leaseTask) = await holdLease(on: store)
        try await Task.sleep(for: .milliseconds(120))
        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(skipped.outcome == .skippedBusy)

        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        let holder = try #require(stats.leaseHolder)
        // The holder is the call site that took the lease: this file, by default.
        #expect(holder.contains("HydrangeaShardStoreGCLeaseEntryTests.swift:"))
        let age = try #require(stats.leaseAgeMs)
        #expect(age >= 100)
        let line = stats.line
        #expect(line.contains(" outcome=skippedBusy busy=activityLease leaseHolder=\(holder) leaseAgeMs=\(age) "))

        await release.open()
        await leaseTask.value
        // Closed: no lease to report.
        #expect(await store.oldestActivityLease(project: projectUUID) == nil)
    }

    @Test func theOldestOfSeveralLeasesIsTheOneReported() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        try await putManifest(store, sessionID: "two", seq: 1)

        let first = await holdLease(on: store)
        try await Task.sleep(for: .milliseconds(60))
        let second = await holdLease(on: store)
        let oldest = try #require(await store.oldestActivityLease(project: projectUUID))
        #expect(oldest.ageMs >= 50)

        // The older lease closing leaves the younger one as the report.
        await first.release.open()
        await first.done.value
        let remaining = try #require(await store.oldestActivityLease(project: projectUUID))
        #expect(remaining.ageMs < oldest.ageMs + 1_000)

        await second.release.open()
        await second.done.value
        #expect(await store.oldestActivityLease(project: projectUUID) == nil)
    }

    // MARK: - The GC window's signal (1036)

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        /// True for the first caller only.
        func claim() -> Bool {
            lock.withLock {
                defer { claimed = true }
                return !claimed
            }
        }
    }

    @Test func aLeaseTurnedPassWantsAWindowAndAPassThatGetsThroughEndsIt() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        try await putManifest(store, sessionID: "wanted", seq: 1)
        #expect(await store.gcWanted(project: projectUUID) == false)

        let (release, leaseTask) = await holdLease(on: store)
        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(skipped.outcome == .skippedBusy)
        #expect(await store.gcWanted(project: projectUUID))

        await release.open()
        await leaseTask.value
        // The lease is gone, but no pass has got through yet: still wanted.
        #expect(await store.gcWanted(project: projectUUID))
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        #expect(await store.gcWanted(project: projectUUID) == false)
    }

    @Test func aMarkedProjectIsClearedByAPassThatGetsThrough() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        try await putManifest(store, sessionID: "marked", seq: 1)

        await store.markGCWanted(project: projectUUID)
        #expect(await store.gcWanted(project: projectUUID))
        // The want is per project.
        #expect(await store.gcWanted(project: UUID()) == false)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.gcWanted(project: projectUUID) == false)
    }

    /// A lease that opens during the warm phase is still found at the post-warm check, as before:
    /// the pass is skipped, what the warm phase read stays cached, and a window is wanted.
    @Test func aLeaseOpeningMidWarmIsStillFoundPostWarmAndWantsAWindow() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        for index in 0..<6 {
            try await putManifest(store, sessionID: "warm-\(index)", seq: 1)
        }
        let once = Once()
        let acquired = Latch()
        let release = Latch()
        await store.setGarbageCollectionWarmHook(every: 1) { project, _ in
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
        #expect(stats.busy == .activityLease)
        #expect(stats.manifests == 6)
        #expect(stats.manifestsDecoded > 0)
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == 6)
        #expect(await store.gcWanted(project: projectUUID))

        await store.setGarbageCollectionWarmHook(nil)
        await release.open()
        while await store.oldestActivityLease(project: projectUUID) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        #expect(await store.gcWanted(project: projectUUID) == false)
    }
}
