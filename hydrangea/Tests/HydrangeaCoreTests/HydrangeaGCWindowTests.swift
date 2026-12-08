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

    // MARK: - The tail wait (1040)
    //
    // Canary 1039, atlas: four `gc window: project=39E59D6F yielded 300028 ms, pass
    // outcome=timedOut` lines in 76 minutes; inside each, the pass was asked for again and again
    // and every attempt stopped in its warm phase two seconds after the converge-follow lease
    // opened. A pass now waits for the leases at its tail's door, and the window waits with it.

}
