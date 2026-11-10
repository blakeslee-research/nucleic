import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1034, atlas: the nucleic project was skipped by GC 12 of 12 times in three hours, because
/// chain syncs of one to two minutes ran back to back under activity leases and every probe landed
/// inside one. GC still never runs under a lease; the sync coordinator instead yields at the
/// boundary between two chain syncs while a pass is wanted, and the pass runs in that window.
@Suite("Hydrangea sync coordinator: GC window", .serialized)
struct HydrangeaGCWindowTests {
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

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool { lock.withLock { flag } }
        func set(_ value: Bool) { lock.withLock { flag = value } }
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var all: [String] { lock.withLock { items } }
        func add(_ item: String) { lock.withLock { items.append(item) } }
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-gc-window-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(root: URL, name: String) async -> HydrangeaShardStore {
        let held = key
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { _ in held })
        // 1038 Q: record no unchanged mark here, so no later pass in these multi-pass tests is skipped.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
    }

    /// One manifest (one shard) for `session`'s own lane, advanced as the source's head.
    private func produce(
        on store: HydrangeaShardStore, session: String, seq: UInt64
    ) async throws -> HydrangeaHead {
        let sealed = try crypto.seal(Data("pack-\(session)-\(seq)".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: session,
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: nil, payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await store.advanceHead(head)
        return head
    }

    private func makeCoordinator(
        store: HydrangeaShardStore, source: HydrangeaShardStore,
        capacityAdmission: @escaping CapacityAdmissionProvider = { _ in .admitted(nil) },
        ledgerWriter: @escaping @Sendable (UUID, HydrangeaHoldDecision, Date) async throws -> Void =
            { _, _, _ in }
    ) -> HydrangeaSyncCoordinator {
        let held = key
        let defaultProject = projectUUID
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { _, project in
                Array(await source.writerHeads(projectUUID: project ?? defaultProject).values)
            },
            fetchManifests: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await source.manifestBlob(id: id, projectUUID: project) }
                return result
            },
            fetchShards: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await source.shard(id: id, projectUUID: project) }
                return result
            })
        return HydrangeaSyncCoordinator(
            store: store, keyProvider: { _ in held }, transport: transport,
            maxConcurrentChains: 3, holdDecision: { _, _ in .pinned },
            capacityAdmission: capacityAdmission, ledgerWriter: ledgerWriter)
    }

    // MARK: - The window

    /// Two chain syncs back to back on one project (a reconcile offers both lanes). The first, still
    /// under its lease, has a pass turned away, which is what makes a window wanted. The boundary
    /// before the second sync yields once, the pass runs in the window — under no lease — and the
    /// second sync goes ahead; nothing is wanted afterwards, so there is no second yield.
    @Test func backToBackSyncsYieldExactlyOnceAndThePassCompletesInTheWindow() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        _ = try await produce(on: source, session: "s1", seq: 1)
        _ = try await produce(on: source, session: "s2", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let project = projectUUID

        let events = Events()
        let ledgerCalls = Counter()
        let coordinator = makeCoordinator(
            store: store, source: source,
            ledgerWriter: { _, _, _ in
                let passBefore = await store.garbageCollectionPassStats(project: project)
                events.add("sync(lastPass=\(passBefore?.outcome.rawValue ?? "none"))")
                guard ledgerCalls.increment() == 1 else { return }
                // Still under this sync's lease: the pass is turned away.
                let skipped = await store.collectGarbage(project: project)
                events.add(skipped.outcome == .skippedBusy ? "gc-skipped" : "gc-ran")
            })
        await store.setGCWindowPollInterval(.milliseconds(5))
        let passes = Counter()
        await store.setGCWindowHandler { requested in
            Task {
                passes.increment()
                _ = await store.collectGarbage(project: requested)
            }
        }
        #expect(await store.gcWanted(project: project) == false)

        await coordinator.reconcile(projectUUID: project, peers: ["owner"])

        #expect(
            events.all == ["sync(lastPass=none)", "gc-skipped", "sync(lastPass=reportOnly)"])
        #expect(passes.value == 1)
        let lines = await store.gcWindowLines
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        #expect(line.hasPrefix("gc window: project=6A1C2D3E yielded "))
        #expect(line.contains(" ms, pass outcome=reportOnly"))
        #expect(!line.contains("leaseHolder="))
        #expect(await store.gcWanted(project: project) == false)
        let stats = try #require(await store.garbageCollectionPassStats(project: project))
        #expect(stats.outcome == .reportOnly)
        #expect(stats.busy == nil)
        #expect(await store.writerHeads(projectUUID: project).count == 2)
        #expect(await store.oldestActivityLease(project: project) == nil)
    }

    /// Nothing wanted: no window, no pass requested, both syncs run.
    @Test func noYieldWhenNothingIsDue() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        _ = try await produce(on: source, session: "s1", seq: 1)
        _ = try await produce(on: source, session: "s2", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let coordinator = makeCoordinator(store: store, source: source)
        let passes = Counter()
        await store.setGCWindowHandler { _ in passes.increment() }

        await coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])

        #expect(await store.gcWindowLines.isEmpty)
        #expect(passes.value == 0)
        #expect(await store.writerHeads(projectUUID: projectUUID).count == 2)
    }

    /// A store no producer asks for passes (the trace root's) never holds a sync for a window,
    /// whatever its want says.
    @Test func noYieldOnAStoreWithoutAProducerHandler() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        let head = try await produce(on: source, session: "s1", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let coordinator = makeCoordinator(store: store, source: source)
        await store.markGCWanted(project: projectUUID)
        #expect(await store.gcWindowWanted(project: projectUUID) == false)

        let started = ContinuousClock.now
        await coordinator.observeHeadAdvanced(head, from: "owner")

        #expect(started.duration(to: ContinuousClock.now) < .seconds(60))
        #expect(await store.gcWindowLines.isEmpty)
        #expect(await store.writerHeads(projectUUID: projectUUID).count == 1)
    }

    /// The pass never runs (no handler answers): the wait is bounded, the sync then goes ahead, and
    /// the project does not stall the next boundary inside the cooldown.
    @Test func theBoundedWaitExpiresAndTheCooldownSpacesTheNextWindow() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        let first = try await produce(on: source, session: "s1", seq: 1)
        let second = try await produce(on: source, session: "s2", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let coordinator = makeCoordinator(store: store, source: source)
        await coordinator.configureGCWindow(maxWait: .milliseconds(250), cooldown: .seconds(600))
        await store.setGCWindowPollInterval(.milliseconds(10))
        await store.markGCWanted(project: projectUUID)
        // A producer is installed but never answers.
        await store.setGCWindowHandler { _ in }

        let started = ContinuousClock.now
        await coordinator.observeHeadAdvanced(first, from: "owner")
        let waited = started.duration(to: ContinuousClock.now)

        #expect(waited >= .milliseconds(200))
        #expect(await store.writerHeads(projectUUID: projectUUID).count == 1)
        let lines = await store.gcWindowLines
        #expect(lines.count == 1)
        #expect(lines.first?.contains(", pass outcome=timedOut") == true)
        // Still wanted, but inside the cooldown: the next boundary does not wait again.
        #expect(await store.gcWanted(project: projectUUID))
        await coordinator.observeHeadAdvanced(second, from: "owner")
        #expect(await store.gcWindowLines.count == 1)
        #expect(await store.writerHeads(projectUUID: projectUUID).count == 2)
    }

    /// A sync in flight is never interrupted and its lease is never cut short: a chain reaching its
    /// boundary meanwhile waits, the pass is not even requested while the lease is open, and it is
    /// asked for only once the in-flight sync has advanced its head and released.
    @Test func aSyncInFlightIsNeverInterruptedByTheWindow() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        let first = try await produce(on: source, session: "s1", seq: 1)
        let second = try await produce(on: source, session: "s2", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let project = projectUUID

        let inFlight = Latch()
        let release = Latch()
        let coordinator = makeCoordinator(
            store: store, source: source,
            capacityAdmission: { plan in
                if plan.target.key.sessionID == "s1" {
                    await inFlight.open()
                    await release.wait()
                }
                return .admitted(nil)
            })
        await store.setGCWindowPollInterval(.milliseconds(10))
        let asked = Counter()
        let firstAdvancedWhenAsked = Flag()
        let leaseOpenWhenAsked = Flag()
        await store.setGCWindowHandler { requested in
            Task {
                let heads = await store.writerHeads(projectUUID: requested)
                firstAdvancedWhenAsked.set(heads.keys.contains { $0.streamKey.sessionID == "s1" })
                leaseOpenWhenAsked.set(await store.oldestActivityLease(project: requested) != nil)
                asked.increment()
                _ = await store.collectGarbage(project: requested)
            }
        }

        let syncA = Task { await coordinator.observeHeadAdvanced(first, from: "owner") }
        await inFlight.wait()
        #expect(await store.oldestActivityLease(project: project) != nil)
        await store.markGCWanted(project: project)
        let syncB = Task { await coordinator.observeHeadAdvanced(second, from: "owner") }

        try await Task.sleep(for: .milliseconds(200))
        // B is parked at its boundary; A is mid-flight and untouched.
        #expect(asked.value == 0)
        #expect(await store.writerHeads(projectUUID: project).isEmpty)
        #expect(await store.oldestActivityLease(project: project) != nil)

        await release.open()
        await syncA.value
        await syncB.value

        #expect(asked.value == 1)
        #expect(firstAdvancedWhenAsked.value)
        #expect(!leaseOpenWhenAsked.value)
        #expect(await store.writerHeads(projectUUID: project).count == 2)
        #expect(await store.gcWindowLines.count == 1)
        #expect(await store.gcWanted(project: project) == false)
    }

    /// The window line names the lease holder that turned a pass away during it, so a soak can tell
    /// a snapshotter's lease from a sync's. A pass turned away in the gap is asked for again while
    /// time remains, and the window ends when one gets through.
    @Test func theWindowLineNamesALeaseThatTurnedThePassAway() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root, name: "receiver")
        let project = projectUUID
        await store.setGCWindowPollInterval(.milliseconds(5))
        let asked = Counter()
        await store.setGCWindowHandler { requested in
            Task {
                guard asked.increment() == 1 else {
                    _ = await store.collectGarbage(project: requested)
                    return
                }
                // Another caller (the snapshotter, say) takes a lease in the gap, so the first
                // pass is turned away; the second finds the project idle.
                let held = Latch()
                let done = Latch()
                let lease = Task {
                    await store.withProjectActivity(project: requested) {
                        await held.open()
                        await done.wait()
                    }
                }
                await held.wait()
                _ = await store.collectGarbage(project: requested)
                await done.open()
                await lease.value
            }
        }
        await store.markGCWanted(project: project)

        let result = await store.runGCWindow(project: project, maxWait: .seconds(10))

        #expect(result.passRan)
        #expect(result.ended == .pass(.reportOnly))
        #expect(asked.value == 2)
        let holder = try #require(result.leaseHolder)
        #expect(holder.contains("HydrangeaGCWindowTests.swift:"))
        let lines = await store.gcWindowLines
        #expect(lines.count == 1)
        #expect(lines.first?.contains(", pass outcome=reportOnly leaseHolder=\(holder)") == true)
        #expect(await store.gcWanted(project: project) == false)
    }

    // MARK: - The tail wait (1040)
    //
    // Canary 1039, atlas: four `gc window: project=39E59D6F yielded 300028 ms, pass
    // outcome=timedOut` lines in 76 minutes; inside each, the pass was asked for again and again
    // and every attempt stopped in its warm phase two seconds after the converge-follow lease
    // opened. A pass now waits for the leases at its tail's door, and the window waits with it.

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }

    /// Makes the warm phase of the next pass open a lease at its first yield (held until
    /// `release` opens), so the pass reaches its tail's door with a lease open.
    private func leaseAtFirstWarmYield(
        on store: HydrangeaShardStore, release: Latch
    ) async {
        let once = Once()
        let acquired = Latch()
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
    }

    /// A pass waiting at its tail's door wants the boundary, and a window joins it rather than
    /// asking for another pass; `maxWait` running out meanwhile does not end the window, the
    /// pass getting its gap does.
    @Test func aWindowJoinsAPassWaitingAtItsTailAndIsNotCutByMaxWait() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root, name: "receiver")
        _ = try await produce(on: store, session: "s1", seq: 1)
        _ = try await produce(on: store, session: "s2", seq: 1)
        let project = projectUUID
        await store.setGCWindowPollInterval(.milliseconds(5))
        await store.setGCTailLeaseWait(.seconds(30), poll: .milliseconds(5))
        let asked = Counter()
        await store.setGCWindowHandler { _ in asked.increment() }
        let release = Latch()
        await leaseAtFirstWarmYield(on: store, release: release)

        let pass = Task { await store.collectGarbage(project: project) }
        while await !store.gcTailWaiting(project: project) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await store.gcWindowWanted(project: project))
        let releaser = Task {
            try await Task.sleep(for: .milliseconds(300))
            await release.open()
        }
        let result = await store.runGCWindow(project: project, maxWait: .milliseconds(50))

        #expect(result.ended == .pass(.reportOnly))
        #expect(result.passRan)
        #expect(result.yieldedMs >= 200)
        // Joined, never asked: the pass was already in flight.
        #expect(asked.value == 0)
        #expect(await pass.value.outcome == .reportOnly)
        let stats = try #require(await store.garbageCollectionPassStats(project: project))
        #expect(stats.abortedAt == nil)
        #expect(stats.tailWaitMs >= 200)
        #expect(await store.gcTailWaiting(project: project) == false)
        try await releaser.value
        await store.setGarbageCollectionWarmHook(nil)
    }

    /// A pass whose tail wait runs out ends the window at once, `pass outcome=skippedBusy`, and is
    /// not asked for again inside it: the producer's busy backoff retries it, from the tail.
    @Test func aPassWhoseTailWaitRunsOutEndsTheWindowWithoutBeingAskedAgain() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root, name: "receiver")
        _ = try await produce(on: store, session: "s1", seq: 1)
        let project = projectUUID
        await store.setGCWindowPollInterval(.milliseconds(5))
        await store.setGCTailLeaseWait(.milliseconds(150), poll: .milliseconds(5))
        let asked = Counter()
        await store.setGCWindowHandler { requested in
            Task {
                asked.increment()
                _ = await store.collectGarbage(project: requested)
            }
        }
        let release = Latch()
        await leaseAtFirstWarmYield(on: store, release: release)
        await store.markGCWanted(project: project)

        let result = await store.runGCWindow(project: project, maxWait: .seconds(30))

        #expect(result.ended == .pass(.skippedBusy))
        #expect(asked.value == 1)
        #expect(result.yieldedMs < 30_000)
        #expect(result.leaseHolder?.contains("HydrangeaGCWindowTests.swift:") == true)
        let stats = try #require(await store.garbageCollectionPassStats(project: project))
        #expect(stats.abortedAt == "tail")
        #expect(stats.tailWaitMs >= 100)
        #expect(await store.gcWanted(project: project))
        let lines = await store.gcWindowLines
        #expect(lines.count == 1)
        #expect(lines.first?.contains(", pass outcome=skippedBusy leaseHolder=") == true)

        await release.open()
        await store.setGarbageCollectionWarmHook(nil)
        while await store.oldestActivityLease(project: project) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The cooldown after a window that timed out does not keep a chain sync from yielding to a
    /// pass that is waiting at its tail's door: that wait is bounded on its own.
    @Test func aPassWaitingAtItsTailIsYieldedToInsideTheCooldown() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = await makeStore(root: root, name: "owner")
        let first = try await produce(on: source, session: "s1", seq: 1)
        let second = try await produce(on: source, session: "s2", seq: 1)
        let store = await makeStore(root: root, name: "receiver")
        let project = projectUUID
        let coordinator = makeCoordinator(store: store, source: source)
        await coordinator.configureGCWindow(maxWait: .milliseconds(100), cooldown: .seconds(600))
        await store.setGCWindowPollInterval(.milliseconds(5))
        await store.markGCWanted(project: project)
        await store.setGCWindowHandler { _ in }

        // A window that times out: the project is now inside its cooldown.
        await coordinator.observeHeadAdvanced(first, from: "owner")
        #expect(await store.gcWindowLines.count == 1)
        #expect(await store.gcWindowLines.first?.contains(", pass outcome=timedOut") == true)

        // A pass reaches its tail's door with a lease open.
        await store.setGCTailLeaseWait(.seconds(30), poll: .milliseconds(5))
        let release = Latch()
        await leaseAtFirstWarmYield(on: store, release: release)
        let pass = Task { await store.collectGarbage(project: project) }
        while await !store.gcTailWaiting(project: project) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let releaser = Task {
            try await Task.sleep(for: .milliseconds(200))
            await release.open()
        }

        // The next boundary yields in spite of the cooldown, and the sync goes ahead after it.
        await coordinator.observeHeadAdvanced(second, from: "owner")

        let lines = await store.gcWindowLines
        #expect(lines.count == 2)
        #expect(lines.last?.contains(", pass outcome=reportOnly") == true)
        #expect(await pass.value.outcome == .reportOnly)
        #expect(await store.writerHeads(projectUUID: project).count == 2)
        try await releaser.value
        await store.setGarbageCollectionWarmHook(nil)
    }
}
