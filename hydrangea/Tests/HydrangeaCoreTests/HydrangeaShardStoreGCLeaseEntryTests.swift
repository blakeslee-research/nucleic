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

    private func makeStore(root: URL) async -> HydrangeaShardStore {
        let held = key
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in held })
        // 1038 Q: record no unchanged mark here, so no later pass in these multi-pass tests is skipped.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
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
        let store = await makeStore(root: root)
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
        let store = await makeStore(root: root)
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
        let store = await makeStore(root: root)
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
        let store = await makeStore(root: root)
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
        let store = await makeStore(root: root)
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
        let store = await makeStore(root: root)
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

    // MARK: - Re-checked between decode batches (1037)
    //
    // Canary 1036, octopus: `gc pass: project=39E59D6F outcome=skippedBusy busy=activityLease
    // leaseAgeMs=541 … decoded=284800 … peakFootprintDeltaBytes=1093911008 elapsedMs=164354`. The
    // lease was taken during the warm phase; the pass found it only after the last manifest.

    private final class Ticker: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0
        func next() -> UInt64 { lock.withLock { value += 4096; return value } }
    }

    /// The entry check names its phase, reads nothing, and leaves the report's figures nil.
    @Test func aPassTurnedAwayAtEntryNamesTheEntryPhaseAndReadsNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        for index in 0..<4 {
            try await putManifest(store, sessionID: "entry-\(index)", seq: 1)
        }
        let warmed = Count()
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in warmed.increment() }

        let (release, leaseTask) = await holdLease(on: store)
        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(skipped.outcome == .skippedBusy)
        #expect(skipped.manifestCount == nil)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedAt == "entry")
        #expect(stats.manifestsDecoded == 0)
        #expect(warmed.value == 0)
        #expect(stats.line.hasSuffix(" abortedAt=entry"))

        await release.open()
        await leaseTask.value
        // A pass that was not turned away carries no phase.
        await store.setGarbageCollectionWarmHook(nil)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        let finished = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(finished.abortedAt == nil)
        #expect(finished.line.contains("abortedAt=") == false)
    }

    /// Superseded (1040): this case asserted the 1037 warm abort (`abortedAt=warm` at the first
    /// batch boundary once a lease was `gcWarmLeaseGrace` old, `decoded` short of the listing).
    /// On 1039 that abort was why atlas's 39E59D6F never finished. A lease opening mid-warm now
    /// leaves the warm phase to read on to the end, even with the retired grace at zero; the pass
    /// meets the lease at the tail's door, and the retry decodes nothing.
    @Test func aLeaseOpeningMidWarmNoLongerAbortsTheWarmPhase() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        let total = 12
        for index in 0..<total {
            try await putManifest(store, sessionID: "mid-\(index)", seq: 1)
        }
        // The retired seam: no effect any more.
        await store.setGCWarmLeaseGrace(.zero)
        await store.setGCTailLeaseWait(.milliseconds(50), poll: .milliseconds(5))
        let once = Once()
        let acquired = Latch()
        let release = Latch()
        await store.setGarbageCollectionWarmHook(every: 1) { project, decoded in
            guard decoded >= 3, once.claim() else { return }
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
        #expect(skipped.manifestCount == total)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.busy == .activityLease)
        #expect(stats.abortedAt == "tail")
        #expect(stats.abortedBusy == false)
        #expect(stats.leaseHolder?.contains("HydrangeaShardStoreGCLeaseEntryTests.swift:") == true)
        #expect(stats.manifests == total)
        // Read to the end in spite of the lease.
        #expect(stats.manifestsDecoded == total)
        #expect(stats.line.hasSuffix(" abortedAt=tail"))
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == total)
        #expect(await store.gcWanted(project: projectUUID))

        // Lease closed: the retry starts at the tail and reads nothing.
        await store.setGarbageCollectionWarmHook(nil)
        await release.open()
        while await store.oldestActivityLease(project: projectUUID) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        #expect(finished.manifestCount == total)
        let retry = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(retry.decodedThisPass == 0)
        #expect(retry.resumed)
        #expect(retry.abortedAt == nil)
    }

    /// Superseded label (1040): this case asserted `abortedAt=postWarm`. The check where the pass
    /// stops suspending is now the tail's door; a store with no tail wait configured (the
    /// default, as here) still turns the pass away at the first look, and says `tail`.
    @Test func aLeaseStillOpenAtTheTailDoorWithNoWaitEndsAtTheTail() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        for index in 0..<6 {
            try await putManifest(store, sessionID: "young-\(index)", seq: 1)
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
        #expect(stats.abortedAt == "tail")
        #expect(stats.abortedBusy == false)
        #expect(stats.tailWaitMs < 1_000)
        #expect(stats.manifestsDecoded == 6)
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == 6)

        await store.setGarbageCollectionWarmHook(nil)
        await release.open()
        while await store.oldestActivityLease(project: projectUUID) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The figures the node's adaptive schedule reads ride on the report.
    @Test func aCompletedPassReportsItsManifestCountAndPeakFootprint() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        for index in 0..<5 {
            try await putManifest(store, sessionID: "figures-\(index)", seq: 1)
        }
        let ticker = Ticker()
        await store.setGarbageCollectionFootprintReader { ticker.next() }

        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        #expect(report.outcome == .reportOnly)
        #expect(report.manifestCount == 5)
        #expect((report.peakFootprintDeltaBytes ?? 0) > 0)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(report.peakFootprintDeltaBytes == stats.peakFootprintDeltaBytes)
    }

    // MARK: - The tail wait (1040)

    /// The four new fields close the line, after `elapsedMs=` and before `abortedAt=`, and the
    /// keys before them keep their order.
    @Test func thePassLineAppendsTheWarmAndTailFieldsBeforeAbortedAt() {
        var stats = HydrangeaGCPassStats(projectUUID: projectUUID, outcome: .skippedBusy)
        stats.busy = .activityLease
        stats.leaseHolder = "HydrangeaCore/HydrangeaProjectMaterialization.swift:1108"
        stats.leaseAgeMs = 91_000
        stats.manifests = 275_190
        stats.manifestsDecoded = 0
        stats.elapsedSeconds = 90.25
        stats.warmMs = 12
        stats.tailWaitMs = 90_004
        stats.resumed = true
        stats.abortedAt = "tail"
        #expect(stats.line == "gc pass: project=6A1C2D3E outcome=skippedBusy busy=activityLease"
            + " leaseHolder=HydrangeaCore/HydrangeaProjectMaterialization.swift:1108 leaseAgeMs=91000"
            + " manifests=275190 decoded=0 shards=0 refs=0 graphBytes=0 bytesFreed=0"
            + " peakFootprintDeltaBytes=n/a elapsedMs=90250"
            + " warmMs=12 tailWaitMs=90004 resumed=true decodedThisPass=0"
            + " peakPhase=entry graphNodes=0 cacheSeeded=0"
            + " seedDeltaBytes=0 graphBytesAtPeak=0 tailMs=0 tailFanouts=0/0 tailStatMs=0"
            + " tailListMs=0 tailSweepMs=0 tailMarkMs=0 tailDecodeMs=0 abortedAt=tail")

        var completed = HydrangeaGCPassStats(projectUUID: projectUUID, outcome: .completed)
        completed.manifestsDecoded = 3
        #expect(completed.line.contains(
            " warmMs=0 tailWaitMs=0 resumed=false decodedThisPass=3 peakPhase=entry graphNodes=0 cacheSeeded=0 "))
    }

    /// A tail wait that runs out starts a run; the passes a lease then turns away at entry
    /// continue it. The notice goes out from the second attempt, at most once an hour per
    /// project, and a pass that gets through the tail's door ends the run.
    @Test func repeatedMissedGapsLogOneNoticePerProjectPerHour() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        for index in 0..<4 {
            try await putManifest(store, sessionID: "notice-\(index)", seq: 1)
        }
        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current = Date(timeIntervalSince1970: 1_800_000_000)
            var now: Date { lock.withLock { current } }
            func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
        }
        let clock = TestClock()
        await store.setGarbageCollectionClock { clock.now }
        await store.setGCTailLeaseWait(.milliseconds(40), poll: .milliseconds(5))

        // Attempt 1: the lease opens mid-warm and outlasts the tail wait. No notice yet.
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
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.abortedAt == "tail")
        #expect(await store.garbageCollectionTailNotices().isEmpty)
        await store.setGarbageCollectionWarmHook(nil)

        // Attempt 2: still leased, turned away at entry: the notice.
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.abortedAt == "entry")
        var notices = await store.garbageCollectionTailNotices()
        #expect(notices.count == 1)
        let notice = try #require(notices.first)
        #expect(notice.hasPrefix(
            "gc: project=6A1C2D3E could not get 0 s without activity in 2 attempts (holder "))
        #expect(notice.contains("HydrangeaShardStoreGCLeaseEntryTests.swift:"))
        #expect(notice.hasSuffix(")"))

        // Attempt 3, within the hour: counted, not logged.
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionTailNotices().count == 1)

        // An hour on: attempt 4 logs again, with the whole run counted.
        clock.advance(3_601)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        notices = await store.garbageCollectionTailNotices()
        #expect(notices.count == 2)
        #expect(notices.last?.contains(" in 4 attempts (holder ") == true)

        // The lease closes and a pass gets through: the run is over, and a lone entry turn-away
        // afterwards is no run at all.
        await release.open()
        while await store.oldestActivityLease(project: projectUUID) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        clock.advance(3_601)
        let (lateRelease, lateLease) = await holdLease(on: store)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionTailNotices().count == 2)
        await lateRelease.open()
        await lateLease.value
    }

    /// A store nobody configured a tail wait on never logs the notice, however often a lease
    /// turns its passes away.
    @Test func noNoticeWithoutATailWait() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        try await putManifest(store, sessionID: "quiet", seq: 1)
        let (release, leaseTask) = await holdLease(on: store)
        for _ in 0..<3 {
            _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        }
        #expect(await store.garbageCollectionTailNotices().isEmpty)
        await release.open()
        await leaseTask.value
    }
}
