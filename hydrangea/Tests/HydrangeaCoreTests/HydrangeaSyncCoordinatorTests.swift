import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §15 phase 3 (coordinator half): 3-member loopback convergence through
/// partition/rejoin, the honest-head rule (never advance without the shards), stale-generation
/// fencing, the relay payload policy, and §5.3 durability accounting — all against in-memory
/// member fakes; the wire adapter binds the same closures to real verbs.
@Suite("Hydrangea sync coordinator", .serialized)
struct HydrangeaSyncCoordinatorTests {
    private let projectUUID = UUID(uuidString: "5A6B7C8D-9E0F-4123-8456-789ABCDEF012")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    /// Mutable mesh conditions the transport closures consult — partitions and transport
    /// class per peer, toggled mid-test.
    private final class Mesh: @unchecked Sendable {
        private let lock = NSLock()
        private var reachable: Set<String> = []
        private var relayOnly: Set<String> = []
        private var manifestRequests: [String: Int] = [:]
        private var shardRequests: [String: Int] = [:]
        var stores: [String: HydrangeaShardStore] = [:]

        func setReachable(_ peers: Set<String>) {
            lock.lock()
            reachable = peers
            lock.unlock()
        }

        func isReachable(_ peer: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return reachable.contains(peer)
        }

        func transportClass(_ peer: String) -> HydrangeaSyncCoordinator.TransportClass {
            lock.lock()
            defer { lock.unlock() }
            return relayOnly.contains(peer) ? .relay : .direct
        }

        func recordShardRequest(_ peer: String) {
            lock.lock()
            shardRequests[peer, default: 0] += 1
            lock.unlock()
        }

        func recordManifestRequest(_ peer: String) {
            lock.lock()
            manifestRequests[peer, default: 0] += 1
            lock.unlock()
        }

        func manifestRequestCount(_ peer: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return manifestRequests[peer, default: 0]
        }

    }

    private func makeMember(
        _ name: String, mesh: Mesh, root: URL, keyKnown: Bool = true,
        relayPayloadLimit: UInt64 = HydrangeaSyncCoordinator.defaultRelayPayloadLimit
    ) -> (store: HydrangeaShardStore, coordinator: HydrangeaSyncCoordinator) {
        let held = keyKnown ? key : nil
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { _ in held })
        mesh.stores[name] = store
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak mesh] peer, project in
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return nil }
                let heads = await peerStore.writerHeads(projectUUID: project ?? self.projectUUID)
                return Array(heads.values)
            },
            fetchManifests: { [weak mesh] peer, project, ids in
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return [:] }
                mesh.recordManifestRequest(peer)
                var out: [String: Data] = [:]
                for id in ids {
                    if let blob = await peerStore.manifestBlob(id: id, projectUUID: project) {
                        out[id] = blob
                    }
                }
                return out
            },
            fetchShards: { [weak mesh] peer, project, ids in
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return [:] }
                mesh.recordShardRequest(peer)
                var out: [String: Data] = [:]
                for id in ids {
                    if let blob = await peerStore.shard(id: id, projectUUID: project) {
                        out[id] = blob
                    }
                }
                return out
            },
            transportClass: { [weak mesh] peer in mesh?.transportClass(peer) ?? .direct })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { _ in held }, transport: transport,
            relayPayloadLimit: relayPayloadLimit, holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
        return (store, coordinator)
    }

    private func makeReceiver(
        _ name: String, root: URL, source: HydrangeaShardStore,
        transportClass: HydrangeaSyncCoordinator.TransportClass = .direct,
        manifestDelayNanoseconds: UInt64 = 0,
        relayPayloadLimit: UInt64 = HydrangeaSyncCoordinator.defaultRelayPayloadLimit,
        holdDecision: @escaping HoldDecisionProvider = { _, _ in .pinned },
        capacityAdmission: @escaping CapacityAdmissionProvider = { _ in .admitted(nil) },
        ledgerWriter: @escaping @Sendable (UUID, HydrangeaHoldDecision, Date) async throws -> Void =
            { _, _, _ in },
        shardGate: @escaping @Sendable ([String]) -> Bool = { _ in true }
    ) -> (store: HydrangeaShardStore, coordinator: HydrangeaSyncCoordinator) {
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { [key] _ in key })
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { _, project in
                Array(await source.writerHeads(projectUUID: project ?? self.projectUUID).values)
            },
            fetchManifests: { _, project, ids in
                if manifestDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: manifestDelayNanoseconds)
                }
                var result: [String: Data] = [:]
                for id in ids {
                    result[id] = await source.manifestBlob(id: id, projectUUID: project)
                }
                return result
            },
            fetchShards: { _, project, ids in
                guard shardGate(ids) else { return [:] }
                var result: [String: Data] = [:]
                for id in ids { result[id] = await source.shard(id: id, projectUUID: project) }
                return result
            },
            transportClass: { _ in transportClass })
        return (
            store,
            HydrangeaSyncCoordinator(
                store: store, keyProvider: { [key] _ in key }, transport: transport,
                maxConcurrentChains: 3, relayPayloadLimit: relayPayloadLimit,
                holdDecision: holdDecision, capacityAdmission: capacityAdmission,
                ledgerWriter: ledgerWriter))
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Extend the owner's history chain by one manifest (one shard) and return its head.
    @discardableResult
    private func produce(
        on store: HydrangeaShardStore, seq: UInt64, gen: UInt64 = 1, parent: String? = nil,
        payload: String? = nil
    ) async throws -> (head: HydrangeaHead, manifestID: String) {
        let sealed = try crypto.seal(Data((payload ?? "pack-\(gen)-\(seq)").utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await store.advanceHead(head)
        return (head, sealedManifest.id)
    }

    @discardableResult
    private func putProjectContentManifest(
        on store: HydrangeaShardStore, writer: String, seq: UInt64,
        gen: UInt64 = 1, parent: String? = nil,
        stream: HydrangeaStreamKind = .history, keyGeneration: UInt64? = nil,
        payload: String? = nil
    ) async throws -> (head: HydrangeaHead, manifestID: String, shardID: String) {
        let sealed = try crypto.seal(Data((payload ?? "\(writer)-\(gen)-\(seq)").utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream,
            ownerDeviceID: writer, ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq, keyGeneration: keyGeneration)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        return (manifest.head(manifestID: sealedManifest.id), sealedManifest.id, sealed.id)
    }

    private func replacing(
        _ head: HydrangeaHead, manifestID: String? = nil,
        ownerDeviceID: String? = nil, keyGeneration: UInt64? = nil,
        retention: HydrangeaHeadRetention? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: manifestID ?? head.manifestID,
            ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
            keyMissing: head.keyMissing, retention: retention ?? head.retention,
            ownerDeviceID: ownerDeviceID ?? head.ownerDeviceID,
            keyGeneration: keyGeneration ?? head.keyGeneration)
    }

    private var chainKey: HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: "s1")
    }

    // MARK: - Convergence

    @Test func threeMemberConvergenceAndFallthrough() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        let b = makeMember("b", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a", "b"])

        // Owner produces a 3-deep chain; A converges via reconcile (backfill — no special mode).
        var parent: String?
        var head = HydrangeaHead(key: chainKey, manifestID: "", ownerGeneration: 1, snapshotSeq: 0)
        for seq: UInt64 in 1...3 {
            let produced = try await produce(on: owner.store, seq: seq, parent: parent)
            parent = produced.manifestID
            head = produced.head
        }
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == head)
        #expect(try await a.store.manifest(id: head.manifestID, projectUUID: projectUUID) != nil)

        // Owner goes dark; B hears only A's head push and falls through to A for everything.
        mesh.setReachable(["a", "b"])
        await b.coordinator.observeHeadAdvanced(head, from: "a", candidates: ["owner"])
        #expect(await b.store.heads(projectUUID: projectUUID)[chainKey] == head)
        // B's copy is complete and verifiable — every shard held.
        let manifest = try #require(
            try await b.store.manifest(id: head.manifestID, projectUUID: projectUUID))
        #expect(await b.store.missingShards(for: manifest).isEmpty)
    }

    // MARK: - Honest heads + fencing

    @Test func headNeverAdvancesWithoutTheShards() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let produced = try await produce(on: owner.store, seq: 1)
        // Sabotage: the owner "serves" the manifest but its shard vanished (disk loss etc.).
        let manifest = try #require(
            try await owner.store.manifest(id: produced.manifestID, projectUUID: projectUUID))
        let shardID = manifest.shards[0].id
        let shardFile = root.appendingPathComponent("owner", isDirectory: true)
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(shardID.prefix(2)), isDirectory: true)
            .appendingPathComponent(shardID)
        try FileManager.default.removeItem(at: shardFile)

        await a.coordinator.observeHeadAdvanced(produced.head, from: "owner")
        // Manifest may be cached locally, but the HEAD must not have advanced (honest claim).
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == nil)

        // The shard reappears (owner re-produced it) ⇒ the next pass completes and advances.
        let sealed = try crypto.seal(Data("pack-1-1".utf8))
        try await owner.store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        await a.coordinator.observeHeadAdvanced(produced.head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == produced.head)
        #expect(await a.store.shard(id: shardID, projectUUID: projectUUID) != nil)
    }

    @Test func staleGenerationHeadIsIgnored() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let stale = makeMember("stale", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "stale", "a"])

        // A converges to the gen-2 chain (a resuscitated owner), then the stale gen-1 owner
        // returns from a partition still pushing its old head.
        let gen2 = try await produce(on: owner.store, seq: 1, gen: 2)
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == gen2.head)

        let gen1 = try await produce(on: stale.store, seq: 99, gen: 1, payload: "stale-pack")
        await a.coordinator.observeHeadAdvanced(gen1.head, from: "stale")
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == gen2.head)
    }

    // MARK: - Project-content writer lanes

    @Test func ownerProofCacheAndManifestWalkCannotCrossWriterOrKeyGeneration() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("proof-source"), keyProvider: { [key] _ in key })
        let validA = try await putProjectContentManifest(
            on: source, writer: "writer-a", seq: 1, keyGeneration: 1)
        let receiver = makeReceiver("proof-receiver", root: root, source: source)
        await receiver.coordinator.observeHeadAdvanced(validA.head, from: "source")
        let aKey = HydrangeaStoredHeadKey(head: validA.head)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[aKey] == validA.head)

        // The target blob is already local and cached as writer A. Reusing its exact coordinates
        // while claiming writer B must still re-check B's independent cache lane and quarantine it.
        let forgedB = replacing(validA.head, ownerDeviceID: "writer-b")
        let bKey = HydrangeaStoredHeadKey(head: forgedB)
        await receiver.coordinator.observeHeadAdvanced(forgedB, from: "source")
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[bKey] == nil)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[aKey] == validA.head)

        let wrongKeyHead = replacing(validA.head, ownerDeviceID: "writer-c", keyGeneration: 2)
        let wrongKeyReceiver = makeReceiver("wrong-target-key", root: root, source: source)
        await wrongKeyReceiver.coordinator.observeHeadAdvanced(wrongKeyHead, from: "source")
        #expect(
            await wrongKeyReceiver.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(head: wrongKeyHead)] == nil)

        let foreignParent = try await putProjectContentManifest(
            on: source, writer: "parent-writer", seq: 1)
        let ownerChild = try await putProjectContentManifest(
            on: source, writer: "child-writer", seq: 2, parent: foreignParent.manifestID)
        let wrongParentOwner = makeReceiver("wrong-parent-owner", root: root, source: source)
        await wrongParentOwner.coordinator.observeHeadAdvanced(ownerChild.head, from: "source")
        #expect(
            await wrongParentOwner.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(head: ownerChild.head)] == nil)

        let oldKeyParent = try await putProjectContentManifest(
            on: source, writer: "rotating-writer", seq: 1, keyGeneration: 2)
        let newKeyChild = try await putProjectContentManifest(
            on: source, writer: "rotating-writer", seq: 2, parent: oldKeyParent.manifestID,
            keyGeneration: nil)
        let wrongParentKey = makeReceiver("wrong-parent-key", root: root, source: source)
        await wrongParentKey.coordinator.observeHeadAdvanced(newKeyChild.head, from: "source")
        #expect(
            await wrongParentKey.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(head: newKeyChild.head)] == nil)
    }

    // MARK: - Relay policy (§8.4)

    // MARK: - Back-fill preparation

    private final class HeadReplies: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String: [HydrangeaHead]?]

        init(_ replies: [String: [HydrangeaHead]?]) { self.replies = replies }

        func reply(_ peer: String) -> [HydrangeaHead]? {
            lock.lock()
            defer { lock.unlock() }
            return replies[peer] ?? nil
        }

        func set(_ peer: String, _ heads: [HydrangeaHead]?) {
            lock.lock()
            replies[peer] = heads
            lock.unlock()
        }
    }

    @Test func corruptWriterRetryDoesNotBlockAnotherLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("retry-source"), keyProvider: { [key] _ in key })
        let a = try await putProjectContentManifest(on: source, writer: "writer-a", seq: 1)
        let b = try await putProjectContentManifest(on: source, writer: "writer-b", seq: 1)
        let corruptA = replacing(a.head, manifestID: "missing-manifest")
        let replies = HeadReplies(["source": [corruptA, b.head]])
        let receiverStore = HydrangeaShardStore(
            root: root.appendingPathComponent("retry-receiver"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: receiverStore, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { _, project, ids in
                    var result: [String: Data] = [:]
                    for id in ids {
                        result[id] = await source.manifestBlob(id: id, projectUUID: project)
                    }
                    return result
                },
                fetchShards: { _, project, ids in
                    var result: [String: Data] = [:]
                    for id in ids { result[id] = await source.shard(id: id, projectUUID: project) }
                    return result
                }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
        let aKey = HydrangeaStoredHeadKey(head: a.head)
        let bKey = HydrangeaStoredHeadKey(head: b.head)

        await coordinator.reconcile(projectUUID: projectUUID, peers: ["source"])
        #expect(await receiverStore.writerHeads(projectUUID: projectUUID)[aKey] == nil)
        #expect(await receiverStore.writerHeads(projectUUID: projectUUID)[bKey] == b.head)

        replies.set("source", [a.head, b.head])
        await coordinator.reconcile(projectUUID: projectUUID, peers: ["source"])
        #expect(await receiverStore.writerHeads(projectUUID: projectUUID)[aKey] == nil)
        await coordinator.reconcile(projectUUID: projectUUID, peers: ["source"])
        #expect(await receiverStore.writerHeads(projectUUID: projectUUID)[aKey] == a.head)
        #expect(await receiverStore.writerHeads(projectUUID: projectUUID)[bKey] == b.head)
    }

    @Test func missingKeyAndCancellationNeverAdvanceAHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let keyless = makeMember("keyless", mesh: mesh, root: root, keyKnown: false)
        let cancelled = makeMember("cancelled", mesh: mesh, root: root)
        mesh.setReachable(["owner", "keyless", "cancelled"])
        let made = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(made.manifest.head(manifestID: made.manifestID))

        await #expect(throws: HydrangeaBackfillError.keyMissing(projectUUID)) {
            _ = try await keyless.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { _ in })
        }
        #expect(mesh.manifestRequestCount("owner") == 0)
        let cancelledDuringManifests = Task {
            try await cancelled.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { event in
                    if case .discoveringManifests = event {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
        }
        await #expect(throws: HydrangeaBackfillError.cancelled) {
            _ = try await cancelledDuringManifests.value
        }
        #expect(await cancelled.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)

        let cancelledShards = makeMember("cancelled-shards", mesh: mesh, root: root)
        let cancelledDuringShards = Task {
            try await cancelledShards.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { event in
                    if case .fetching(let completed, _) = event, completed == 1 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
        }
        await #expect(throws: HydrangeaBackfillError.cancelled) {
            _ = try await cancelledDuringShards.value
        }
        #expect(await cancelledShards.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)
    }

    // MARK: - Durability accounting (§5.3)

    // MARK: - Retained restore roots (§10)

    /// Every blob id this member *asked a peer for*, in the order it asked — the only place the
    /// §10 ordering is observable from outside, because a coordinator that fetched the right
    /// things in the wrong order converges to the same store and is wrong anyway: it would have
    /// been ready to gossip a head whose retained roots it did not yet hold.
    private final class FetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []

        func record(_ kind: String, _ ids: [String]) {
            lock.lock()
            events += ids.sorted().map { "\(kind):\($0)" }
            lock.unlock()
        }

        func order() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    /// `makeMember`, with the manifest and shard fetches logged. Deliberately a sibling rather
    /// than a parameter on `makeMember`: the members in every test above must keep the transport
    /// they were written against.
    private func makeRecordingMember(
        _ name: String, mesh: Mesh, root: URL, log: FetchLog
    ) -> (store: HydrangeaShardStore, coordinator: HydrangeaSyncCoordinator) {
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { [key] _ in key })
        mesh.stores[name] = store
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak mesh] peer, project in
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return nil }
                let heads = await peerStore.writerHeads(projectUUID: project ?? self.projectUUID)
                return Array(heads.values)
            },
            fetchManifests: { [weak mesh] peer, project, ids in
                log.record("m", ids)
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return [:] }
                var out: [String: Data] = [:]
                for id in ids {
                    if let blob = await peerStore.manifestBlob(id: id, projectUUID: project) {
                        out[id] = blob
                    }
                }
                return out
            },
            fetchShards: { [weak mesh] peer, project, ids in
                log.record("s", ids)
                guard let mesh, mesh.isReachable(peer), let peerStore = mesh.stores[peer]
                else { return [:] }
                var out: [String: Data] = [:]
                for id in ids {
                    if let blob = await peerStore.shard(id: id, projectUUID: project) {
                        out[id] = blob
                    }
                }
                return out
            },
            transportClass: { [weak mesh] peer in mesh?.transportClass(peer) ?? .direct })
        return (
            store,
            HydrangeaSyncCoordinator(
                store: store, keyProvider: { [key] _ in key }, transport: transport,
                holdDecision: { _, _ in .pinned },
                capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
        )
    }

    private var worktreeKey: HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1")
    }

    /// A worktree-stream manifest and its one shard, held but with no head advanced onto it —
    /// which is exactly the shape a retained root has: reachable from the ledger, from no head.
    @discardableResult
    private func putWorktreeManifest(
        on store: HydrangeaShardStore, seq: UInt64, gen: UInt64 = 1, parent: String? = nil
    ) async throws -> (manifestID: String, shardID: String, manifest: HydrangeaManifest) {
        let sealed = try crypto.seal(Data("wt-\(gen)-\(seq)".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .worktreeSnapshot, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        return (sealedManifest.id, sealed.id, manifest)
    }

    private func retentionHead(
        manifestID: String, seq: UInt64, gen: UInt64 = 1,
        roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: worktreeKey, manifestID: manifestID, ownerGeneration: gen, snapshotSeq: seq,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
    }

    private func retainedRoot(_ manifestID: String, seq: UInt64, successor: String)
        -> HydrangeaRetainedRestoreRoot
    {
        HydrangeaRetainedRestoreRoot(
            manifestID: manifestID, ownerGeneration: 1, snapshotSeq: seq,
            successorCheckpointManifestID: successor)
    }

    /// The §10 ordering, asserted where it is observable: a head that declares retained roots is
    /// adopted only after this member holds *those* closures and *their* shards. The target
    /// manifest may be preflighted in memory first, but is persisted only after the roots, and the
    /// target's shards are not even requested until then. Adopting republishes the claim, and a
    /// member that gossips a retention it cannot serve is precisely the dishonest head §5.3 forbids.
    @Test func retainedRootsAreFetchedBeforeTheHeadAdvances() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let log = FetchLog()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeRecordingMember("a", mesh: mesh, root: root, log: log)
        mesh.setReachable(["owner", "a"])

        let severed = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(severed.manifest.head(manifestID: severed.manifestID))
        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let head = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(severed.manifestID, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHeadWithRetention(head)

        await a.coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(
            log.order() == [
                "m:\(checkpoint.manifestID)",
                "m:\(severed.manifestID)", "s:\(severed.shardID)",
                "s:\(checkpoint.shardID)",
            ])
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == head)
        #expect(await a.coordinator.retainedRootBlocks().isEmpty)
        // …and it holds what it now advertises, which is the whole point of the ordering.
        #expect(await a.store.manifestBlob(id: severed.manifestID, projectUUID: projectUUID) != nil)
        #expect(try await a.store.missingShards(for: severed.manifest).isEmpty)
    }

    /// A root we cannot complete blocks the advance outright. Staying on the previous head is not
    /// a degraded outcome — it is the honest one: that head we can still serve in full. And the
    /// reason is *visible*, because "behind because a retained root is missing" is a different
    /// operational fact from "behind", and collapsing them is how a lost segment goes unnoticed
    /// until someone reaches for it.
    @Test func aMissingRetainedRootBlocksTheAdvanceAndKeepsThePriorHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let log = FetchLog()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeRecordingMember("a", mesh: mesh, root: root, log: log)
        mesh.setReachable(["owner", "a"])

        let first = try await putWorktreeManifest(on: owner.store, seq: 1)
        let firstHead = first.manifest.head(manifestID: first.manifestID)
        try await owner.store.advanceHead(firstHead)
        await a.coordinator.observeHeadAdvanced(firstHead, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == firstHead)

        // A checkpoint arrives declaring a root nobody in this mesh holds. Planted with the plain
        // advance on purpose: the checkpoint seam refuses to *build* such a head, so the only way
        // one reaches a receiver is from a peer whose producer this store never validated.
        let ghost = String(repeating: "f", count: 64)
        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let head = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(ghost, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHead(head)

        let before = log.order().count
        await a.coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == firstHead)
        #expect(
            await a.coordinator.retainedRootBlocks()[HydrangeaStoredHeadKey(streamKey: worktreeKey)]
                == .rootUnavailable(ghost))
        // The target manifest was only preflighted in memory and its shard never requested: an
        // unavailable root prevents its blobs and head from reaching the store.
        #expect(
            Array(log.order().dropFirst(before)) == [
                "m:\(checkpoint.manifestID)", "m:\(ghost)",
            ])
        #expect(await a.store.manifestBlob(
            id: checkpoint.manifestID, projectUUID: projectUUID) == nil)
        #expect(await a.store.shard(id: checkpoint.shardID, projectUUID: projectUUID) == nil)
    }

    // MARK: - Mirror propagation

    // MARK: - Deferred head publication (restore)

    /// A back-fill proves this member can *serve* a closure. It proves nothing about whether git
    /// can use it — the packs are still sealed shards at that point. So a restore stages its
    /// advances and publishes them itself, and until it does, every lane the back-fill touched
    /// reads exactly as it did before: shards on disk, heads unmoved, nothing advertised.
    @Test func stagedRestoreHoldsEveryLaneHeadUntilTheCallerCommits() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["owner", "receiver"])

        let wt = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(wt.manifest.head(manifestID: wt.manifestID))
        // ...and the project-history lane a materialization also needs, which is nil-session and
        // therefore a *second* head this one restore is responsible for.
        let history = try await putProjectContentManifest(on: owner.store, writer: "owner", seq: 4)
        try await owner.store.advanceHead(history.head)

        let staging = HydrangeaStagedHeads()
        let result = try await receiver.store.withProjectActivity(project: projectUUID) {
            try await receiver.coordinator.prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], staging: staging, progress: { _ in })
        }
        #expect(result == .ready(manifestID: wt.manifestID))

        // The bytes arrived — the back-fill did its whole job.
        #expect(await receiver.store.shard(id: wt.shardID, projectUUID: projectUUID) != nil)
        #expect(await receiver.store.shard(id: history.shardID, projectUUID: projectUUID) != nil)
        // The claims did not. Nothing here is advertising history it has not yet applied.
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID).isEmpty)
        #expect(staging.pending.count == 2)

        try await receiver.coordinator.commitStagedHeads(staging)
        let heads = await receiver.store.writerHeads(projectUUID: projectUUID)
        #expect(heads.count == 2)
        #expect(heads[HydrangeaStoredHeadKey(streamKey: worktreeKey)]?.manifestID == wt.manifestID)
        #expect(heads[HydrangeaStoredHeadKey(head: history.head)]?.manifestID == history.manifestID)
        // Emptied on commit, so a retried or double-committed restore republishes nothing.
        #expect(staging.pending.isEmpty)
        try await receiver.coordinator.commitStagedHeads(staging)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID).count == 2)
    }

    // MARK: Heads fetches that never complete (Canary 1025)

}

// MARK: - Per-project heads digest and the unchanged apply rule

/// Build 1026 re-sent ~18 MB of heads on every reconnect, nearly all of them unmoved. A requester
/// now sends each project's `HydrangeaHeadsDigest` and the holder marks matching projects
/// unchanged; these pin the digest both sides compute and the rule that applies such a reply.
extension HydrangeaSyncCoordinatorTests {
    private func digestHead(
        session: String? = "s1", writer: String? = nil, seq: UInt64 = 2, manifest: String = "m",
        keyMissing: Bool = false, keyGeneration: UInt64? = nil,
        retention: HydrangeaHeadRetention? = HydrangeaHeadRetention(retainedRestoreRoots: [
            HydrangeaRetainedRestoreRoot(
                manifestID: "r", ownerGeneration: 1, snapshotSeq: 1,
                successorCheckpointManifestID: "c")
        ]),
        project: UUID? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: project ?? projectUUID, stream: .history, sessionID: session),
            manifestID: manifest, ownerGeneration: 1, snapshotSeq: seq, keyMissing: keyMissing,
            retention: retention, ownerDeviceID: writer, keyGeneration: keyGeneration)
    }

    /// The golden value was computed independently (Python, from the encoding documented on
    /// `HydrangeaHeadsDigest.digest(of:)`), so a change to the encoding fails here.
    @Test func theHeadsDigestIsPinnedAndIgnoresHeadOrder() {
        let first = digestHead()
        let second = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot),
            manifestID: "n", ownerGeneration: 3, snapshotSeq: 4, keyMissing: true,
            ownerDeviceID: "writer-a", keyGeneration: 2)
        #expect(HydrangeaHeadsDigest.digest(of: [first, second])
            == "2774fab5a4a3084a92222e4544d25e4d")
        #expect(HydrangeaHeadsDigest.digest(of: [second, first])
            == HydrangeaHeadsDigest.digest(of: [first, second]))
        #expect(HydrangeaHeadsDigest.digest(of: [HydrangeaHead]())
            == "a5dd0cc6b4892c72204a4a435220ec2a")
        let other = UUID()
        let grouped = HydrangeaHeadsDigest.digests(
            byProject: [first, digestHead(project: other), second])
        #expect(grouped[projectUUID] == HydrangeaHeadsDigest.digest(of: [first, second]))
        #expect(grouped.keys.sorted { $0.uuidString < $1.uuidString }
            == [projectUUID, other].sorted { $0.uuidString < $1.uuidString })
    }

}
