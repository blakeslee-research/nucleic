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

        func setRelayOnly(_ peers: Set<String>) {
            lock.lock()
            relayOnly = peers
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

        func shardRequestCount(_ peer: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return shardRequests[peer, default: 0]
        }
    }

    /// Records every shard request's id set and serves only while open — a link that drops
    /// mid-sync, then comes back.
    private final class ShardLink: @unchecked Sendable {
        private let lock = NSLock()
        private var servedLimit: Int?
        private var requested: [[String]] = []

        /// Serve the next `count` requests, then refuse until `reopen()`.
        func dropAfter(_ count: Int) {
            lock.lock()
            servedLimit = count
            requested = []
            lock.unlock()
        }

        func reopen() {
            lock.lock()
            servedLimit = nil
            requested = []
            lock.unlock()
        }

        func serve(_ ids: [String]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            requested.append(ids)
            return servedLimit.map { requested.count <= $0 } ?? true
        }

        var requests: [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return requested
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

    @Test func partitionThenRejoinConverges() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let first = try await produce(on: owner.store, seq: 1)
        await a.coordinator.observeHeadAdvanced(first.head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == first.head)

        // A partitions; the owner keeps producing.
        mesh.setReachable([])
        let second = try await produce(on: owner.store, seq: 2, parent: first.manifestID)
        let third = try await produce(on: owner.store, seq: 3, parent: second.manifestID)
        await a.coordinator.observeHeadAdvanced(third.head, from: "owner")  // push lost to partition
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == first.head)

        // Rejoin: heads are state, so one reconcile heals the whole gap.
        mesh.setReachable(["owner", "a"])
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == third.head)
        #expect(
            try await a.store.manifest(id: second.manifestID, projectUUID: projectUUID) != nil)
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

    @Test func keylessMemberNeverMirrors() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let keyless = makeMember("keyless", mesh: mesh, root: root, keyKnown: false)
        mesh.setReachable(["owner", "keyless"])

        let produced = try await produce(on: owner.store, seq: 1)
        await keyless.coordinator.observeHeadAdvanced(produced.head, from: "owner")
        #expect(await keyless.store.heads(projectUUID: projectUUID)[chainKey] == nil)
    }

    // MARK: - Project-content writer lanes

    @Test func projectWriterLanesConvergeAndPeerReplacementCannotRegressLocalState() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let source = makeMember("source", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["source", "receiver"])

        let a1 = try await putProjectContentManifest(on: source.store, writer: "writer-a", seq: 1)
        try await source.store.advanceHead(a1.head)
        let a2 = try await putProjectContentManifest(
            on: source.store, writer: "writer-a", seq: 2, parent: a1.manifestID)
        try await source.store.advanceHead(a2.head)
        let b1 = try await putProjectContentManifest(on: source.store, writer: "writer-b", seq: 1)
        try await source.store.advanceHead(b1.head)
        let aKey = HydrangeaStoredHeadKey(head: a2.head)
        let bKey = HydrangeaStoredHeadKey(head: b1.head)

        await receiver.coordinator.reconcile(projectUUID: projectUUID, peers: ["source"])
        let local = await receiver.store.writerHeads(projectUUID: projectUUID)
        #expect(local[aKey] == a2.head)
        #expect(local[bKey] == b1.head)
        #expect((await receiver.coordinator.peerWriterHeadState())["source"]?[aKey] == a2.head)
        #expect((await receiver.coordinator.peerWriterHeadState())["source"]?[bKey] == b1.head)
        #expect((await receiver.coordinator.peerHeadState())["source"]?[a2.head.key] == nil)

        await receiver.coordinator.replacePeerProjectHeads(
            [a1.head], peer: "source", projectUUID: projectUUID, observedAt: Date())
        let replaced = try #require(
            (await receiver.coordinator.peerWriterHeadState())["source"])
        #expect(replaced[aKey] == a1.head)
        #expect(replaced[bKey] == nil)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[aKey] == a2.head)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[bKey] == b1.head)

        await receiver.coordinator.replacePeerProjectHeads(
            [], peer: "source", projectUUID: projectUUID, observedAt: Date())
        #expect((await receiver.coordinator.peerWriterHeadState())["source"] == nil)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[aKey] == a2.head)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID)[bKey] == b1.head)
    }

    @Test func equalPositionConflictAndDurabilityAreIsolatedPerWriterLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let member = makeMember("member", mesh: mesh, root: root)
        let a = try await putProjectContentManifest(on: member.store, writer: "writer-a", seq: 1)
        let b = try await putProjectContentManifest(on: member.store, writer: "writer-b", seq: 1)
        let aRewrite = replacing(a.head, manifestID: "writer-a-rewrite")
        let aKey = HydrangeaStoredHeadKey(head: a.head)
        let bKey = HydrangeaStoredHeadKey(head: b.head)

        await member.coordinator.replacePeerProjectHeads(
            [a.head, aRewrite, b.head], peer: "peer", projectUUID: projectUUID,
            observedAt: Date())

        #expect(
            await member.coordinator.durability(of: a.head, replicaSet: ["peer"])
                == .notProtected(reason: "no replica holds it yet"))
        #expect(
            await member.coordinator.durability(of: b.head, replicaSet: ["peer"])
                == .protected(holders: 2))
        let inventory = try #require((await member.coordinator.peerWriterHeadState())["peer"])
        #expect(inventory[aKey] == a.head)
        #expect(inventory[bKey] == b.head)
    }

    @Test func holderConfirmationIsPerLaneAndSuppressesLegacyWriterlessClaims() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("confirm-lanes"), keyProvider: { [key] _ in key })
        let a = try await putProjectContentManifest(on: store, writer: "writer-a", seq: 1)
        let b = try await putProjectContentManifest(on: store, writer: "writer-b", seq: 1)
        let legacyA = HydrangeaHead(
            key: a.head.key, manifestID: a.head.manifestID,
            ownerGeneration: a.head.ownerGeneration, snapshotSeq: a.head.snapshotSeq)
        let rewrittenA = replacing(a.head, manifestID: "writer-a-rewrite")
        let replies = HeadReplies([
            "a-only": [a.head], "b-only": [b.head], "both": [a.head, b.head],
            "legacy": [legacyA], "other-writer": [replacing(b.head, manifestID: a.manifestID)],
            "duplicate-a": [a.head, rewrittenA, b.head],
        ])
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { _, _, _ in [:] }, fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
        let aKey = HydrangeaStoredHeadKey(head: a.head)
        let bKey = HydrangeaStoredHeadKey(head: b.head)

        let confirmed = await coordinator.confirmedHoldersByLane(
            projectUUID: projectUUID, heads: [aKey: a.head, bKey: b.head],
            among: [
                "a-only", "b-only", "both", "legacy", "other-writer", "duplicate-a",
            ])

        #expect(confirmed[aKey] == ["a-only", "both"])
        #expect(confirmed[bKey] == ["b-only", "both", "duplicate-a"])
    }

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

    /// The lane of a writer-less project head is the one its *manifest* seals, and nothing else.
    /// Whoever relays it is a holder, not an authority: an old-build mirror passing on another
    /// device's keyless head must land it in that device's named lane. Requiring the sender to be
    /// the owner meant that with the writer offline and only legacy mirrors holding the data,
    /// back-fill simply halted. What a relayer still cannot do is *move* the lane — the manifest is
    /// sealed under the project key, so a head claiming an owner the manifest does not name is
    /// refused however it arrived.
    @Test func legacyWriterlessProjectHeadTakesItsManifestOwnersLaneFromAnyRelay() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("legacy-source"), keyProvider: { [key] _ in key })
        let made = try await putProjectContentManifest(on: source, writer: "legacy-owner", seq: 1)
        let legacy = HydrangeaHead(
            key: made.head.key, manifestID: made.head.manifestID,
            ownerGeneration: made.head.ownerGeneration, snapshotSeq: made.head.snapshotSeq)
        let namedKey = HydrangeaStoredHeadKey(
            streamKey: legacy.key, writerDeviceID: "legacy-owner")

        let direct = makeReceiver("legacy-direct", root: root, source: source)
        await direct.coordinator.observeHeadAdvanced(legacy, from: "legacy-owner")
        #expect(await direct.store.writerHeads(projectUUID: projectUUID)[namedKey]?.manifestID
            == legacy.manifestID)
        #expect(
            await direct.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(streamKey: legacy.key)] == nil)

        // Relayed by a device that is not the writer: the same single named lane, no keyless one
        // beside it. This is the case that used to store nothing at all.
        let relayed = makeReceiver("legacy-relayed", root: root, source: source)
        await relayed.coordinator.observeHeadAdvanced(legacy, from: "legacy-mirror")
        let relayedHeads = await relayed.store.writerHeads(projectUUID: projectUUID)
        #expect(relayedHeads.count == 1)
        #expect(relayedHeads[namedKey]?.manifestID == legacy.manifestID)
        #expect(relayedHeads[namedKey]?.ownerDeviceID == "legacy-owner")
        #expect(relayedHeads[HydrangeaStoredHeadKey(streamKey: legacy.key)] == nil)

        let forged = makeReceiver("legacy-forged", root: root, source: source)
        await forged.coordinator.observeHeadAdvanced(
            replacing(legacy, ownerDeviceID: "legacy-mirror"), from: "legacy-mirror")
        #expect(await forged.store.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    /// One lineage, a mixed fleet: an old build advertises the project head with no writer on it
    /// while an upgraded peer advertises the same head in its writer's lane. Back-fill has to
    /// resolve the keyless advertisement to the lane its manifest seals *before* anything durable
    /// keys off it. Persisting both `(streamKey, nil)` and `(streamKey, "writer-a")` for one
    /// manifest owner is not a transient untidiness but a brick: the next strict load migrates the
    /// keyless entry onto the named one, collides, and throws for good — after which
    /// ``HydrangeaShardStore/writerHeads(projectUUID:)`` swallows the error and serves nothing.
    @Test func mixedFleetLegacyAndUpgradedAdvertisementsCollapseToOneWriterLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("mixed-source"), keyProvider: { [key] _ in key })
        let made = try await putProjectContentManifest(on: source, writer: "writer-a", seq: 1)
        let legacy = HydrangeaHead(
            key: made.head.key, manifestID: made.head.manifestID,
            ownerGeneration: made.head.ownerGeneration, snapshotSeq: made.head.snapshotSeq)
        let replies = HeadReplies(["legacy-peer": [legacy], "upgraded-peer": [made.head]])
        let receiverRoot = root.appendingPathComponent("mixed-receiver")
        let store = HydrangeaShardStore(root: receiverRoot, keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { _, project, ids in
                    var out: [String: Data] = [:]
                    for id in ids {
                        out[id] = await source.manifestBlob(id: id, projectUUID: project)
                    }
                    return out
                },
                fetchShards: { _, project, ids in
                    var out: [String: Data] = [:]
                    for id in ids { out[id] = await source.shard(id: id, projectUUID: project) }
                    return out
                }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })

        _ = try await coordinator.ensureProjectCurrent(
            projectUUID: projectUUID, candidates: ["legacy-peer", "upgraded-peer"],
            progress: { _ in })

        let named = HydrangeaStoredHeadKey(head: made.head)
        #expect(await store.writerHeads(projectUUID: projectUUID) == [named: made.head])

        // A second store over the same root reads the file cold, with no cache to hide behind:
        // this is where a keyless lane persisted beside the named one would start throwing.
        let reopened = HydrangeaShardStore(root: receiverRoot, keyProvider: { [key] _ in key })
        #expect(await reopened.writerHeads(projectUUID: projectUUID) == [named: made.head])
    }

    /// Three devices, and the only one that can still answer runs an old build. The writer is
    /// offline; a legacy mirror holds its chain and advertises the head with no writer on it. The
    /// lane belongs to the device the sealed manifest names, not to whoever answered the fetch, so
    /// the reader back-fills straight into the writer's named lane. While lane assignment demanded
    /// that the sender *be* the owner, this configuration could make no progress at all: every
    /// holder was refused precisely because it was a mirror rather than the writer.
    @Test func backfillRelaysThroughALegacyMirrorWhileTheWriterIsOffline() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = HydrangeaShardStore(
            root: root.appendingPathComponent("relay-mirror"), keyProvider: { [key] _ in key })
        let made = try await putProjectContentManifest(on: mirror, writer: "offline-writer", seq: 1)
        let legacy = HydrangeaHead(
            key: made.head.key, manifestID: made.head.manifestID,
            ownerGeneration: made.head.ownerGeneration, snapshotSeq: made.head.snapshotSeq)
        // The writer is unreachable: it answers nothing, and it serves nothing.
        let replies = HeadReplies(["offline-writer": nil, "legacy-mirror": [legacy]])
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("relay-reader"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { peer, project, ids in
                    guard peer == "legacy-mirror" else { return [:] }
                    var out: [String: Data] = [:]
                    for id in ids {
                        out[id] = await mirror.manifestBlob(id: id, projectUUID: project)
                    }
                    return out
                },
                fetchShards: { peer, project, ids in
                    guard peer == "legacy-mirror" else { return [:] }
                    var out: [String: Data] = [:]
                    for id in ids { out[id] = await mirror.shard(id: id, projectUUID: project) }
                    return out
                }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })

        _ = try await coordinator.ensureProjectCurrent(
            projectUUID: projectUUID, candidates: ["offline-writer", "legacy-mirror"],
            progress: { _ in })

        let named = HydrangeaStoredHeadKey(head: made.head)
        #expect(await store.writerHeads(projectUUID: projectUUID) == [named: made.head])
        #expect(await store.shard(id: made.shardID, projectUUID: projectUUID) != nil)
    }

    /// "At or past" is an ordering between two *different* heads, and retention belongs to a head's
    /// identity rather than to that ordering. A peer that has moved on advertises its own
    /// assertion — it has no reason to carry the retention of the head it displaced — so demanding
    /// retention equality on the strictly-past branch collapsed the whole relaxation back into
    /// "exactly this head". Equal position is the branch where retention still decides, and there
    /// a disagreement means a different head, not a later one.
    @Test func strictlyPastPeerHeadHoldsWhateverItsRetentionShape() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let member = makeMember("at-or-past", mesh: mesh, root: root)
        let head = HydrangeaHead(
            key: worktreeKey, manifestID: "wt", ownerGeneration: 1, snapshotSeq: 1,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))

        await member.coordinator.replacePeerProjectHeads(
            [
                HydrangeaHead(
                    key: worktreeKey, manifestID: "wt-2", ownerGeneration: 1, snapshotSeq: 2)
            ], peer: "moved-on", projectUUID: projectUUID, observedAt: Date())
        #expect(
            await member.coordinator.durability(of: head, replicaSet: ["moved-on"])
                == .protected(holders: 2))

        await member.coordinator.replacePeerProjectHeads(
            [
                HydrangeaHead(
                    key: worktreeKey, manifestID: "wt", ownerGeneration: 1, snapshotSeq: 1)
            ], peer: "same-position", projectUUID: projectUUID, observedAt: Date())
        #expect(
            await member.coordinator.durability(of: head, replicaSet: ["same-position"])
                == .notProtected(reason: "no replica holds it yet"))
    }

    @Test func simultaneousWriterLanesDoNotShareTheInFlightReservation() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("inflight-source"), keyProvider: { [key] _ in key })
        let a = try await putProjectContentManifest(on: source, writer: "writer-a", seq: 1)
        let b = try await putProjectContentManifest(on: source, writer: "writer-b", seq: 1)
        let receiver = makeReceiver(
            "inflight-receiver", root: root, source: source,
            manifestDelayNanoseconds: 200_000_000)

        async let syncA: Void = receiver.coordinator.observeHeadAdvanced(a.head, from: "source")
        async let syncB: Void = receiver.coordinator.observeHeadAdvanced(b.head, from: "source")
        _ = await (syncA, syncB)

        let local = await receiver.store.writerHeads(projectUUID: projectUUID)
        #expect(local[HydrangeaStoredHeadKey(head: a.head)] == a.head)
        #expect(local[HydrangeaStoredHeadKey(head: b.head)] == b.head)
    }

    @Test func backfillCandidateClaimingUsesTheExactWriterLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let wrong = makeMember("a-wrong", mesh: mesh, root: root)
        let right = makeMember("z-right", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["a-wrong", "z-right", "receiver"])
        let a = try await putProjectContentManifest(on: right.store, writer: "writer-a", seq: 1)
        try await right.store.advanceHead(a.head)
        let b = try await putProjectContentManifest(on: wrong.store, writer: "writer-b", seq: 1)
        try await wrong.store.advanceHead(b.head)

        let bManifest = try #require(
            await wrong.store.manifestBlob(id: b.manifestID, projectUUID: projectUUID))
        let bShard = try #require(await wrong.store.shard(id: b.shardID, projectUUID: projectUUID))
        try await receiver.store.putManifest(
            ciphertext: bManifest, expectedID: b.manifestID, projectUUID: projectUUID)
        try await receiver.store.putShard(
            ciphertext: bShard, expectedID: b.shardID, projectUUID: projectUUID)
        try await receiver.store.advanceHead(b.head)

        _ = try await receiver.coordinator.ensureProjectCurrent(
            projectUUID: projectUUID, candidates: ["a-wrong", "z-right"], progress: { _ in })

        #expect(mesh.manifestRequestCount("z-right") > 0)
        #expect(mesh.manifestRequestCount("a-wrong") == 0)
        #expect(
            await receiver.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(head: a.head)] == a.head)
    }

    @Test func deferralAndRetainedRootDiagnosticsKeepBothWriterLanes() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("deferral-source"), keyProvider: { [key] _ in key })
        let a = try await putProjectContentManifest(
            on: source, writer: "writer-a", seq: 1,
            payload: "writer A payload beyond the relay gate")
        let b = try await putProjectContentManifest(
            on: source, writer: "writer-b", seq: 1,
            payload: "writer B payload beyond the relay gate")
        let keys = Set([HydrangeaStoredHeadKey(head: a.head), HydrangeaStoredHeadKey(head: b.head)])

        let declined = makeReceiver(
            "declined-lanes", root: root, source: source,
            holdDecision: { _, _ in .notAssigned })
        await declined.coordinator.observeHeadAdvanced(a.head, from: "source")
        await declined.coordinator.observeHeadAdvanced(b.head, from: "source")
        #expect(await declined.coordinator.chainsDeclinedNotAssigned() == keys)

        let disk = makeReceiver(
            "disk-lanes", root: root, source: source,
            capacityAdmission: { _ in .deferredDiskCap(requiredBytes: 2, availableBytes: 1) })
        await disk.coordinator.observeHeadAdvanced(a.head, from: "source")
        await disk.coordinator.observeHeadAdvanced(b.head, from: "source")
        #expect(Set((await disk.coordinator.chainsAwaitingDiskBudget()).keys) == keys)

        let direct = makeReceiver(
            "direct-lanes", root: root, source: source, transportClass: .relay,
            relayPayloadLimit: 1)
        await direct.coordinator.observeHeadAdvanced(a.head, from: "source")
        await direct.coordinator.observeHeadAdvanced(b.head, from: "source")
        #expect(await direct.coordinator.chainsAwaitingDirectLink() == keys)

        enum LedgerFailure: Error { case failed }
        let ledger = makeReceiver(
            "ledger-lanes", root: root, source: source,
            ledgerWriter: { _, _, _ in throw LedgerFailure.failed })
        await ledger.coordinator.observeHeadAdvanced(a.head, from: "source")
        await ledger.coordinator.observeHeadAdvanced(b.head, from: "source")
        #expect(await ledger.coordinator.chainsDeferredLedgerWrite() == keys)

        let malformedRetention = HydrangeaHeadRetention(
            retainedRestoreRoots: [
                HydrangeaRetainedRestoreRoot(
                    manifestID: "", ownerGeneration: 1, snapshotSeq: 1,
                    successorCheckpointManifestID: "successor")
            ])
        let retainedA = replacing(a.head, retention: malformedRetention)
        let retainedB = replacing(b.head, retention: malformedRetention)
        let retained = makeReceiver("retained-lanes", root: root, source: source)
        await retained.coordinator.observeHeadAdvanced(retainedA, from: "source")
        await retained.coordinator.observeHeadAdvanced(retainedB, from: "source")
        #expect(Set((await retained.coordinator.retainedRootBlocks()).keys) == keys)
    }

    @Test func bulkDeferralKeepsBothWriterLanes() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var blobs: [String: Data] = [:]
        func deepHead(writer: String) throws -> HydrangeaHead {
            var parent: String?
            var head: HydrangeaHead?
            for sequence in UInt64(1)...UInt64(4_097) {
                let manifest = HydrangeaManifest(
                    project: .init(uuid: projectUUID), stream: .history,
                    ownerDeviceID: writer, ownerGeneration: 1, snapshotSeq: sequence,
                    parentManifest: parent, payloadKind: .gitPack, shards: [],
                    createdAtMs: sequence)
                let sealed = try manifest.sealed(with: crypto)
                blobs[sealed.id] = sealed.ciphertext
                parent = sealed.id
                head = manifest.head(manifestID: sealed.id)
            }
            return try #require(head)
        }
        let a = try deepHead(writer: "writer-a")
        let b = try deepHead(writer: "writer-b")
        let servedBlobs = blobs
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("bulk-lanes"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { _, _ in [a, b] },
                fetchManifests: { _, _, ids in
                    Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                        servedBlobs[id].map { (id, $0) }
                    })
                }, fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })

        await coordinator.observeHeadAdvanced(a, from: "source")
        await coordinator.observeHeadAdvanced(b, from: "source")

        #expect(
            await coordinator.chainsDeferredBulk()
                == Set([HydrangeaStoredHeadKey(head: a), HydrangeaStoredHeadKey(head: b)]))
    }

    // MARK: - Relay policy (§8.4)

    @Test func oversizePayloadDefersOnRelayThenSyncsOnDirect() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        // A tiny relay limit so an ordinary payload counts as bulk.
        let a = makeMember("a", mesh: mesh, root: root, relayPayloadLimit: 16)
        mesh.setReachable(["owner", "a"])
        mesh.setRelayOnly(["owner"])

        let produced = try await produce(
            on: owner.store, seq: 1, payload: "a payload comfortably over sixteen bytes")
        await a.coordinator.observeHeadAdvanced(produced.head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == nil)
        #expect(
            await a.coordinator.chainsAwaitingDirectLink().contains(
                HydrangeaStoredHeadKey(streamKey: chainKey)))

        // A direct path opens ⇒ the deferred chain completes.
        mesh.setRelayOnly([])
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == produced.head)
        #expect(await a.coordinator.chainsAwaitingDirectLink().isEmpty)
    }

    // MARK: - Back-fill preparation

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [HydrangeaBackfillProgress] = []

        func append(_ value: HydrangeaBackfillProgress) {
            lock.lock()
            stored.append(value)
            lock.unlock()
        }

        func values() -> [HydrangeaBackfillProgress] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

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

    private func objectURL(_ root: URL, member: String, id: String) -> URL {
        root.appendingPathComponent(member, isDirectory: true)
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id)
    }

    @Test func directHolderBackfillAdvancesLastAndReportsOrderedProgress() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["owner", "receiver"])
        let made = try await putWorktreeManifest(on: owner.store, seq: 1)
        let head = made.manifest.head(manifestID: made.manifestID)
        try await owner.store.advanceHead(head)
        let progress = ProgressLog()

        let result = try await receiver.coordinator.prepareRestore(
            projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
            candidates: ["owner"], progress: { progress.append($0) })

        #expect(result == .ready(manifestID: made.manifestID))
        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == head)
        #expect(await receiver.store.shard(id: made.shardID, projectUUID: projectUUID) != nil)
        let events = progress.values()
        #expect(events.first == .discoveringHeads)
        #expect(events.last == .materializing)
        let fetching = events.firstIndex {
            if case .fetching = $0 { return true }
            return false
        }
        let verifying = events.firstIndex(of: .verifying)
        #expect(fetching != nil && verifying != nil && fetching! < verifying!)
        let counts = events.compactMap { event -> Int? in
            if case .fetching(let completed, _) = event { return completed }
            return nil
        }
        #expect(counts == counts.sorted())
    }

    @Test func projectRootLanesBackfillButNeverReplaceTheNewestSessionRestoreLocator() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("root-source"), keyProvider: { [key] _ in key })
        let rootA = try await putProjectContentManifest(
            on: source, writer: "writer-a", seq: 1, stream: .worktreeSnapshot)
        let rootB = try await putProjectContentManifest(
            on: source, writer: "writer-b", seq: 7, stream: .worktreeSnapshot)
        let session = try await putWorktreeManifest(on: source, seq: 2)
        try await source.advanceHead(rootA.head)
        try await source.advanceHead(rootB.head)
        let sessionHead = session.manifest.head(manifestID: session.manifestID)
        try await source.advanceHead(sessionHead)
        let receiver = makeReceiver("root-receiver", root: root, source: source)

        let result = try await receiver.coordinator.ensureProjectCurrent(
            projectUUID: projectUUID, candidates: ["source"], progress: { _ in })

        #expect(result == .ready(manifestID: session.manifestID))
        let local = await receiver.store.writerHeads(projectUUID: projectUUID)
        #expect(local[HydrangeaStoredHeadKey(head: rootA.head)] == rootA.head)
        #expect(local[HydrangeaStoredHeadKey(head: rootB.head)] == rootB.head)
        #expect(local[HydrangeaStoredHeadKey(head: sessionHead)] == sessionHead)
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

    @Test func relayBackfillAllowsSmallPayloadAndDefersLargePayloadBeforeShardRequest()
        async throws
    {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let small = makeMember("small", mesh: mesh, root: root, relayPayloadLimit: 1_024)
        let large = makeMember("large", mesh: mesh, root: root, relayPayloadLimit: 1)
        mesh.setReachable(["owner", "small", "large"])
        mesh.setRelayOnly(["owner"])
        let made = try await putWorktreeManifest(on: owner.store, seq: 1)
        let head = made.manifest.head(manifestID: made.manifestID)
        try await owner.store.advanceHead(head)

        #expect(
            try await small.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { _ in })
                == .ready(manifestID: made.manifestID))
        let requestsAfterSmall = mesh.shardRequestCount("owner")
        let deferred = try await large.coordinator.prepareRestore(
            projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
            candidates: ["owner"], progress: { _ in })
        guard case .needsDirectLink(let requirement) = deferred else {
            Issue.record("expected direct-link deferral, got \(deferred)")
            return
        }
        #expect(requirement.streams == [worktreeKey])
        #expect(requirement.largestDeferredPayloadBytes > 1)
        #expect(mesh.shardRequestCount("owner") == requestsAfterSmall)
        #expect(await large.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)

        let manifestRequests = mesh.manifestRequestCount("owner")
        mesh.setRelayOnly([])
        #expect(
            try await large.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { _ in })
                == .ready(manifestID: made.manifestID))
        #expect(mesh.manifestRequestCount("owner") == manifestRequests)
    }

    @Test func emptyDirectPeerCannotBypassOversizeRelayGate() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        _ = makeMember("empty-direct", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root, relayPayloadLimit: 1)
        mesh.setReachable(["owner", "empty-direct", "receiver"])
        mesh.setRelayOnly(["owner"])
        let made = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(made.manifest.head(manifestID: made.manifestID))

        let result = try await receiver.coordinator.prepareRestore(
            projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
            candidates: ["empty-direct", "owner"], progress: { _ in })

        guard case .needsDirectLink = result else {
            Issue.record("expected direct-link deferral, got \(result)")
            return
        }
        #expect(mesh.shardRequestCount("empty-direct") == 1)
        #expect(mesh.shardRequestCount("owner") == 0)
        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)
    }

    @Test func partialLocalAncestorAndCorruptShardAreFetchedAndVerified() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["owner", "receiver"])
        let first = try await putWorktreeManifest(on: owner.store, seq: 1)
        let second = try await putWorktreeManifest(
            on: owner.store, seq: 2, parent: first.manifestID)
        let head = second.manifest.head(manifestID: second.manifestID)
        try await owner.store.advanceHead(head)
        let secondBlob = try #require(
            await owner.store.manifestBlob(id: second.manifestID, projectUUID: projectUUID))
        try await receiver.store.putManifest(
            ciphertext: secondBlob, expectedID: second.manifestID, projectUUID: projectUUID)
        let corrupt = try #require(
            await owner.store.shard(id: second.shardID, projectUUID: projectUUID))
        try await receiver.store.putShard(
            ciphertext: corrupt, expectedID: second.shardID, projectUUID: projectUUID)
        try Data("corrupt".utf8).write(
            to: objectURL(root, member: "receiver", id: second.shardID))

        #expect(
            try await receiver.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { _ in })
                == .ready(manifestID: second.manifestID))
        #expect(
            try await receiver.store.manifest(id: first.manifestID, projectUUID: projectUUID)
                != nil)
        #expect(await receiver.store.shard(id: first.shardID, projectUUID: projectUUID) != nil)
        #expect(await receiver.store.shard(id: second.shardID, projectUUID: projectUUID) != nil)
    }

    /// Canary 0.9.0: a fresh project's first sync pulled every missing shard into memory before
    /// persisting any, so a sync cut off partway (there, by a crash in the second wire batch)
    /// kept nothing and every relaunch started over. Each wire batch now lands before the next is
    /// requested, and the retry asks only for what is still missing.
    @Test func interruptedFirstSyncKeepsEachPersistedShardBatch() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = HydrangeaShardStore(
            root: root.appendingPathComponent("source", isDirectory: true),
            keyProvider: { [key] _ in key })
        let batchLimit = HydrangeaBlobsFetch.maxShardIDs
        var refs: [HydrangeaManifest.ShardRef] = []
        for index in 0..<(batchLimit + 44) {
            let sealed = try crypto.seal(Data("pack-shard-\(index)".utf8))
            try await source.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
        }
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: 1,
            parentManifest: nil, payloadKind: .gitPack, shards: refs, createdAtMs: 1)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await source.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await source.advanceHead(head)

        let link = ShardLink()
        link.dropAfter(1)
        let receiver = makeReceiver(
            "receiver", root: root, source: source, shardGate: { link.serve($0) })

        await receiver.coordinator.observeHeadAdvanced(head, from: "source")
        let cut = link.requests
        #expect(cut.first?.count == batchLimit)
        #expect(cut.allSatisfy { $0.count <= batchLimit })
        var held = Set<String>()
        for ref in refs {
            if await receiver.store.shard(id: ref.id, projectUUID: projectUUID) != nil {
                held.insert(ref.id)
            }
        }
        #expect(held == Set(cut.first ?? []))
        #expect(await receiver.store.heads(projectUUID: projectUUID)[chainKey] == nil)

        link.reopen()
        await receiver.coordinator.observeHeadAdvanced(head, from: "source")
        #expect(Set(link.requests.flatMap { $0 }) == Set(refs.map(\.id)).subtracting(held))
        #expect(await receiver.store.heads(projectUUID: projectUUID)[chainKey] == head)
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

    @Test func staleAndDisconnectedObservationsDoNotCountForDurability() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let member = makeMember("member", mesh: mesh, root: root)
        let head = HydrangeaHead(
            key: worktreeKey, manifestID: "head", ownerGeneration: 1, snapshotSeq: 1)
        await member.coordinator.replacePeerProjectHeads(
            [head], peer: "peer", projectUUID: projectUUID,
            observedAt: Date().addingTimeInterval(-181))
        #expect((await member.coordinator.peerHeadState())["peer"] == nil)
        #expect(
            await member.coordinator.durability(of: head, replicaSet: ["peer"])
                == .notProtected(reason: "no replica holds it yet"))

        await member.coordinator.replacePeerProjectHeads(
            [head], peer: "peer", projectUUID: projectUUID, observedAt: Date())
        await member.coordinator.markPeerDisconnected("peer")
        #expect(
            await member.coordinator.durability(of: head, replicaSet: ["peer"])
                == .notProtected(reason: "no replica holds it yet"))
    }

    @Test func confirmedHoldersRequireOneExactLiveFullSnapshot() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let historyKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: "s1")
        let retention = HydrangeaHeadRetention(retainedRestoreRoots: [])
        let worktree = HydrangeaHead(
            key: worktreeKey, manifestID: "wt", ownerGeneration: 1, snapshotSeq: 1,
            retention: retention)
        let history = HydrangeaHead(
            key: historyKey, manifestID: "history", ownerGeneration: 1, snapshotSeq: 1)
        let exactKeyless = HydrangeaHead(
            key: worktreeKey, manifestID: "wt", ownerGeneration: 1, snapshotSeq: 1,
            keyMissing: true, retention: retention)
        let replies = HeadReplies([
            "exact": [exactKeyless, history],
            "half-a": [worktree],
            "half-b": [history],
            "past-different": [
                HydrangeaHead(
                    key: worktreeKey, manifestID: "other", ownerGeneration: 2,
                    snapshotSeq: 1),
                history,
            ],
            "retention-different": [
                HydrangeaHead(
                    key: worktreeKey, manifestID: "wt", ownerGeneration: 1,
                    snapshotSeq: 1),
                history,
            ],
            "offline": nil,
        ])
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("holder-check"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { _, _, _ in [:] }, fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
        let expected = [worktreeKey: worktree, historyKey: history]

        // "past-different" has moved strictly *past* the expected head and advertises its own
        // assertion — a later head naturally carries its own retention shape, never the displaced
        // head's. It is a holder: everything reachable from the expected head is reachable from
        // its successor. "retention-different" sits at the *same* position under the same manifest
        // while disagreeing about what is retained, which is a different head, not a later one.
        #expect(
            await coordinator.confirmedHolders(
                projectUUID: projectUUID, heads: expected,
                among: [
                    "exact", "half-a", "half-b", "past-different", "retention-different",
                    "offline",
                ]) == ["exact", "past-different"])
        #expect(
            await coordinator.confirmedHolders(
                projectUUID: projectUUID, heads: [:], among: ["exact"]) == [])

        replies.set("exact", [worktree])
        #expect(
            await coordinator.confirmedHolders(
                projectUUID: projectUUID, heads: expected, among: ["exact"]) == [])
        #expect((await coordinator.peerHeadState())["exact"]?[historyKey] == nil)

        await coordinator.replacePeerProjectHeads(
            [worktree, history], peer: "equivocator", projectUUID: projectUUID,
            observedAt: Date())
        replies.set(
            "equivocator",
            [
                HydrangeaHead(
                    key: worktreeKey, manifestID: "rewrite", ownerGeneration: 1,
                    snapshotSeq: 1, retention: retention),
                history,
            ])
        #expect(
            await coordinator.confirmedHolders(
                projectUUID: projectUUID, heads: expected, among: ["equivocator"]) == [])
    }

    /// §7.3.1 confirmation runs *behind the eviction gate*: this device's heads are already parked
    /// when it asks the mesh who else holds them. An unbounded fetch therefore hands a single
    /// silent peer the power to keep a project retracted indefinitely — the pass never returns,
    /// never reaches its cancel, and the heads stay dark until the next launch's crash recovery.
    /// Each fetch is raced against a deadline, and a peer that misses it is not a holder: silence
    /// is not evidence of a copy, so it can neither confirm the eviction nor block the restore.
    @Test func confirmationDoesNotWaitOnASilentPeer() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let head = HydrangeaHead(
            key: worktreeKey, manifestID: "wt", ownerGeneration: 1, snapshotSeq: 1,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("deadline"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in
                    // A peer that accepted the request and then went away: never answers, never
                    // fails. Cancellation is what ends this, which is exactly the property the
                    // deadline race depends on.
                    if peer == "silent" { try? await Task.sleep(nanoseconds: 600 * 1_000_000_000) }
                    return [head]
                },
                fetchManifests: { _, _, _ in [:] }, fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })

        let started = Date()
        let confirmed = await coordinator.confirmedHolders(
            projectUUID: projectUUID, heads: [worktreeKey: head],
            among: ["silent", "prompt"], deadline: 0.2)
        let elapsed = Date().timeIntervalSince(started)

        #expect(confirmed == ["prompt"])
        // The bound is generous — the point is that it returned at all rather than in ten minutes.
        #expect(elapsed < 30)
        // And the timed-out peer left no observation behind for a later decision to read as a copy.
        #expect((await coordinator.peerHeadState())["silent"] == nil)
    }

    @Test func equalPositionDifferentManifestIsAConflict() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = HydrangeaHead(
            key: worktreeKey, manifestID: "a", ownerGeneration: 1, snapshotSeq: 1)
        let b = HydrangeaHead(
            key: worktreeKey, manifestID: "b", ownerGeneration: 1, snapshotSeq: 1)
        let replies = HeadReplies(["a": [a], "b": [b]])
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("conflict"), keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { peer, _ in replies.reply(peer) },
                fetchManifests: { _, _, _ in [:] }, fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })

        await #expect(throws: HydrangeaBackfillError.conflictingHeads(worktreeKey)) {
            _ = try await coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["a", "b"], progress: { _ in })
        }
    }

    // MARK: - Durability accounting (§5.3)

    @Test func durabilityDegradesHonestly() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        let b = makeMember("b", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a", "b"])
        let replicaSet: Set<String> = ["a", "b"]

        let produced = try await produce(on: owner.store, seq: 1)
        #expect(
            await owner.coordinator.durability(of: produced.head, replicaSet: replicaSet)
                == .notProtected(reason: "no replica holds it yet"))
        #expect(
            await owner.coordinator.durability(of: produced.head, replicaSet: [])
                == .notProtected(reason: "no eligible replica members"))

        // A converges and the owner learns of it (head exchange) ⇒ reduced redundancy.
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        await owner.coordinator.reconcile(projectUUID: projectUUID, peers: ["a"])
        #expect(
            await owner.coordinator.durability(of: produced.head, replicaSet: replicaSet)
                == .reducedRedundancy(reason: "one replica holds it"))

        // B too ⇒ mesh-durable: protected ×3 (both replicas + the owner).
        await b.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        await owner.coordinator.reconcile(projectUUID: projectUUID, peers: ["b"])
        #expect(
            await owner.coordinator.durability(of: produced.head, replicaSet: replicaSet)
                == .protected(holders: 3))
    }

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

    /// Legacy peers must stay syncable, so a retention-`nil` head takes the pre-§10 path
    /// unchanged and leaves this member with no ledger at all — `nil` is "unknown", and adopting
    /// a ledger on its behalf would invent a claim nobody made. An *explicitly empty* retention
    /// is the opposite: a real assertion, understood, asking for nothing extra to be fetched —
    /// and it survives into the stored head rather than being collapsed back into `nil`.
    @Test func aLegacyRetentionlessHeadSyncsExactlyAsBefore() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let log = FetchLog()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeRecordingMember("a", mesh: mesh, root: root, log: log)
        mesh.setReachable(["owner", "a"])

        var parent: String?
        var legacy: HydrangeaHead?
        for seq: UInt64 in 1...2 {
            let produced = try await produce(on: owner.store, seq: seq, parent: parent)
            parent = produced.manifestID
            legacy = produced.head
        }
        let legacyHead = try #require(legacy)
        #expect(legacyHead.retention == nil)
        await a.coordinator.observeHeadAdvanced(legacyHead, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == legacyHead)
        #expect(await a.store.retentionLedger(project: projectUUID) == nil)
        #expect(await a.coordinator.retainedRootBlocks().isEmpty)

        // Explicit-empty: fetches its own chain and nothing else.
        let before = log.order().count
        let manifest = try await putWorktreeManifest(on: owner.store, seq: 1)
        let empty = retentionHead(manifestID: manifest.manifestID, seq: 1, roots: [])
        try await owner.store.advanceHeadWithRetention(empty)
        await a.coordinator.observeHeadAdvanced(empty, from: "owner")

        #expect(
            Array(log.order().dropFirst(before))
                == ["m:\(manifest.manifestID)", "s:\(manifest.shardID)"])
        let stored = try #require(await a.store.heads(projectUUID: projectUUID)[worktreeKey])
        #expect(stored == empty)
        #expect(stored.retention?.retainedRestoreRoots.isEmpty == true)
        let ledger = try #require(await a.store.retentionLedger(project: projectUUID))
        #expect(ledger[worktreeKey]?.advertisedRoots.isEmpty == true)
    }

    /// A root we cannot even address is unfetchable by construction, not a record to skip past.
    /// Skipping it would adopt a head while quietly declining part of what it claims — the same
    /// dishonest head, arrived at by a different route.
    @Test func malformedRetentionBlocksTheAdvance() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let first = try await putWorktreeManifest(on: owner.store, seq: 1)
        let firstHead = first.manifest.head(manifestID: first.manifestID)
        try await owner.store.advanceHead(firstHead)
        await a.coordinator.observeHeadAdvanced(firstHead, from: "owner")

        let second = try await putWorktreeManifest(on: owner.store, seq: 2)
        let unaddressable = retentionHead(
            manifestID: second.manifestID, seq: 2,
            roots: [retainedRoot("", seq: 1, successor: second.manifestID)])
        await a.coordinator.observeHeadAdvanced(unaddressable, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == firstHead)
        #expect(
            await a.coordinator.retainedRootBlocks()[HydrangeaStoredHeadKey(streamKey: worktreeKey)]
                == .malformedRoot(""))

        // The same id twice is equally unaddressable: which of the two did the producer mean to
        // pin? Neither reading is safe, so neither is guessed at.
        let third = try await putWorktreeManifest(on: owner.store, seq: 3)
        let duplicated = retentionHead(
            manifestID: third.manifestID, seq: 3,
            roots: [
                retainedRoot(first.manifestID, seq: 1, successor: third.manifestID),
                retainedRoot(first.manifestID, seq: 1, successor: third.manifestID),
            ])
        await a.coordinator.observeHeadAdvanced(duplicated, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == firstHead)
        #expect(
            await a.coordinator.retainedRootBlocks()[HydrangeaStoredHeadKey(streamKey: worktreeKey)]
                == .malformedRoot(first.manifestID))
    }

    /// The downgrade: a store this path synced, then read by a build that has never heard of the
    /// ledger. Deleting `retention-roots.json` is exactly what such a build leaves behind, and
    /// what remains must still be a working member — its head unchanged and every blob that head
    /// reaches still held. §10 adds a *claim* on top of the store; it never becomes a precondition
    /// for reading one.
    @Test func aStoreSyncedWithRetentionStillRestoresItsCurrentHeadUnderOldSemantics()
        async throws
    {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let severed = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(severed.manifest.head(manifestID: severed.manifestID))
        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let head = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(severed.manifestID, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHeadWithRetention(head)
        await a.coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(await a.store.retentionLedger(project: projectUUID) != nil)

        try FileManager.default.removeItem(
            at: root.appendingPathComponent("a", isDirectory: true)
                .appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("retention-roots.json"))

        let downgraded = HydrangeaShardStore(
            root: root.appendingPathComponent("a", isDirectory: true),
            keyProvider: { [key] _ in key })
        #expect(await downgraded.retentionLedger(project: projectUUID) == nil)
        #expect(await downgraded.heads(projectUUID: projectUUID)[worktreeKey] == head)
        #expect(try await downgraded.missingShards(for: checkpoint.manifest).isEmpty)
        // The retained root's blobs are still on disk too — a downgrade forgets the promise, not
        // the bytes, so an upgrade back finds everything it left.
        #expect(
            await downgraded.manifestBlob(id: severed.manifestID, projectUUID: projectUUID) != nil)
        #expect(try await downgraded.missingShards(for: severed.manifest).isEmpty)
    }

    // MARK: - Mirror propagation

    /// A shard no manifest references, planted on a member as the positive control for a GC
    /// assertion: without one, "nothing was collected" is also what a pass that collected nothing
    /// *because it was blocked* looks like.
    private func putOrphanShard(on store: HydrangeaShardStore, payload: String) async throws
        -> String
    {
        let sealed = try crypto.seal(Data(payload.utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return sealed.id
    }

    /// Sweep everything a member could possibly let go of: no age floor, and a clock an hour on,
    /// so the only thing standing between a blob and deletion is whether the pass reached it.
    private func sweepingGC(
        _ store: HydrangeaShardStore, mode: HydrangeaGCMode
    ) async -> HydrangeaGCProjectReport {
        await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: mode,
            now: Date().addingTimeInterval(3600))
    }

    /// The reason the roots are advertised at all. A mirror never runs the producer's checkpoint
    /// seam, so the *only* thing that can tell it "this segment is deliberately severed, keep it"
    /// is the head it syncs. Adopting that head folds the declaration into the mirror's own
    /// ledger, and from then on the mirror's GC treats the segment as rooted — which is what stops
    /// a member from reclaiming a restore point the owner is still holding on the owner's behalf.
    @Test func aSyncedCheckpointPinsTheSeveredSegmentOnTheMirror() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let severed = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(severed.manifest.head(manifestID: severed.manifestID))
        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let head = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(severed.manifestID, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHeadWithRetention(head)

        await a.coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == head)

        // The mirror's own durable memory of the promise, not merely the head it happens to hold:
        // an old writer could replace the head tomorrow, and the pin must outlive that.
        let stream = try #require(
            await a.store.retentionLedger(project: projectUUID)?[worktreeKey])
        #expect(stream.advertisedRoots == [severed.manifestID])
        #expect(
            stream.ledger.first { $0.root.manifestID == severed.manifestID }?.state == .active)
        #expect(
            stream.ledger.first { $0.root.manifestID == severed.manifestID }?.root
                .successorCheckpointManifestID == checkpoint.manifestID)

        // The severed segment hangs off no head on this member, so Stage-1 reachability alone
        // would call it garbage. It is not a candidate, in either mode — while a genuine orphan
        // beside it still is, which is how we know the pass ran and planned.
        let orphan = try await putOrphanShard(on: a.store, payload: "mirror orphan")
        let report = await sweepingGC(a.store, mode: .reportOnly)
        #expect(report.outcome == .reportOnly)
        #expect(report.manifestFilesEligible == 0)
        #expect(report.shardFilesEligible == 1)

        let swept = await sweepingGC(a.store, mode: .orphanOnly)
        #expect(swept.outcome == .completed)
        #expect(swept.manifestFilesRemoved == 0)
        #expect(swept.shardFilesRemoved == 1)
        #expect(await a.store.shard(id: orphan, projectUUID: projectUUID) == nil)
        #expect(await a.store.manifestBlob(id: severed.manifestID, projectUUID: projectUUID) != nil)
        #expect(try await a.store.missingShards(for: severed.manifest).isEmpty)
    }

    @Test func mirrorAdoptionFailureLeavesItsPreviousHeadUnchanged() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let severed = try await putWorktreeManifest(on: owner.store, seq: 1)
        let first = severed.manifest.head(manifestID: severed.manifestID)
        try await owner.store.advanceHead(first)
        await a.coordinator.observeHeadAdvanced(first, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == first)

        let rotten = try await putWorktreeManifest(on: a.store, seq: 99)
        let rottenURL = root.appendingPathComponent("a", isDirectory: true)
            .appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent(String(rotten.manifestID.prefix(2)), isDirectory: true)
            .appendingPathComponent(rotten.manifestID)
        try Data("bit-rotted orphan".utf8).write(to: rottenURL)

        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let claimed = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(
                severed.manifestID, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHeadWithRetention(claimed)
        await a.coordinator.observeHeadAdvanced(claimed, from: "owner")

        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == first)
        #expect(await a.store.retentionLedger(project: projectUUID) == nil)
    }

    /// A same-tuple owner rewrite is deliberately local: the mirror's monotonic fence rejects it.
    /// Withdrawal propagates only on the owner's next real advance, when folding the higher tuple
    /// moves the omitted root to `retirementEligible` without losing any bytes.
    @Test func withdrawalReachesAMirrorOnlyOnTheOwnersNextRealAdvance() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let a = makeMember("a", mesh: mesh, root: root)
        mesh.setReachable(["owner", "a"])

        let severed = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(severed.manifest.head(manifestID: severed.manifestID))
        let checkpoint = try await putWorktreeManifest(on: owner.store, seq: 2)
        let claimed = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2,
            roots: [retainedRoot(severed.manifestID, seq: 1, successor: checkpoint.manifestID)])
        try await owner.store.advanceHeadWithRetention(claimed)
        await a.coordinator.observeHeadAdvanced(claimed, from: "owner")

        // This is the exact head-byte shape full-mode retirement writes on the owner: same tuple,
        // smaller assertion. It is not a new mesh event and must not re-fold on a mirror.
        let sameTupleWithdrawal = retentionHead(
            manifestID: checkpoint.manifestID, seq: 2, roots: [])
        await a.coordinator.observeHeadAdvanced(sameTupleWithdrawal, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == claimed)
        let beforeAdvance = try #require(
            await a.store.retentionLedger(project: projectUUID)?[worktreeKey])
        #expect(beforeAdvance.advertisedRoots == [severed.manifestID])
        #expect(beforeAdvance.ledger.first { $0.root.manifestID == severed.manifestID }?.state
            == .active)
        #expect(await a.store.manifestBlob(
            id: severed.manifestID, projectUUID: projectUUID) != nil)

        // The next checkpoint keeps the head it severs — it must — and lets the older root go.
        let third = try await putWorktreeManifest(on: owner.store, seq: 3)
        let retiring = retentionHead(
            manifestID: third.manifestID, seq: 3,
            roots: [retainedRoot(checkpoint.manifestID, seq: 2, successor: third.manifestID)])
        try await owner.store.advanceHeadWithRetention(retiring)
        await a.coordinator.observeHeadAdvanced(retiring, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == retiring)

        let stream = try #require(
            await a.store.retentionLedger(project: projectUUID)?[worktreeKey])
        #expect(stream.advertisedRoots == [checkpoint.manifestID])
        #expect(
            stream.ledger.first { $0.root.manifestID == severed.manifestID }?.state
                == .retirementEligible)
        #expect(
            stream.ledger.first { $0.root.manifestID == checkpoint.manifestID }?.state == .active)

        // Still marked, so still not a candidate — the withdrawn root's segment is exactly as
        // safe as it was before the higher-tuple omission.
        let orphan = try await putOrphanShard(on: a.store, payload: "mirror orphan after retire")
        let report = await sweepingGC(a.store, mode: .reportOnly)
        #expect(report.manifestFilesEligible == 0)
        #expect(report.shardFilesEligible == 1)

        let swept = await sweepingGC(a.store, mode: .orphanOnly)
        #expect(swept.outcome == .completed)
        #expect(swept.manifestFilesRemoved == 0)
        #expect(swept.shardFilesRemoved == 1)
        #expect(await a.store.shard(id: orphan, projectUUID: projectUUID) == nil)
        #expect(await a.store.manifestBlob(id: severed.manifestID, projectUUID: projectUUID) != nil)
        #expect(try await a.store.missingShards(for: severed.manifest).isEmpty)
    }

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

    /// The contract behind every "no head advance on failure" claim in the restore path: a
    /// discarded box publishes nothing, on any lane, for any reason. `HydrangeaService.restore`
    /// discards it on a stream that dies, a pack that will not index, a connectivity check that
    /// finds a hole, a root replay that fails, and cancellation — all of which reduce to this.
    ///
    /// Discarding is deliberately not a rollback: the heads are simply where they always were.
    @Test func discardedStagingAdvancesNoLaneAndIsIdempotent() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["owner", "receiver"])
        let wt = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(wt.manifest.head(manifestID: wt.manifestID))
        let history = try await putProjectContentManifest(on: owner.store, writer: "owner", seq: 4)
        try await owner.store.advanceHead(history.head)

        let staging = HydrangeaStagedHeads()
        _ = try await receiver.store.withProjectActivity(project: projectUUID) {
            try await receiver.coordinator.prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], staging: staging, progress: { _ in })
        }
        #expect(staging.pending.count == 2)

        staging.discard()
        try await receiver.coordinator.commitStagedHeads(staging)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID).isEmpty)
        staging.discard()
        try await receiver.coordinator.commitStagedHeads(staging)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID).isEmpty)

        // And the shards are still here, so the retry costs nothing but the apply.
        #expect(await receiver.store.shard(id: wt.shardID, projectUUID: projectUUID) != nil)
        let retry = HydrangeaStagedHeads()
        _ = try await receiver.store.withProjectActivity(project: projectUUID) {
            try await receiver.coordinator.prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], staging: retry, progress: { _ in })
        }
        #expect(retry.pending.count == 2)
        try await receiver.coordinator.commitStagedHeads(retry)
        #expect(await receiver.store.writerHeads(projectUUID: projectUUID).count == 2)
    }

    /// Staging is opt-in. Every caller that is not restoring — `fetchCopies`, the public
    /// `prepareRestore` — keeps the immediate adoption it always had, because for those the
    /// back-fill's own proof *is* the whole job.
    @Test func omittingTheStagingBoxKeepsImmediateAdoption() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mesh = Mesh()
        let owner = makeMember("owner", mesh: mesh, root: root)
        let receiver = makeMember("receiver", mesh: mesh, root: root)
        mesh.setReachable(["owner", "receiver"])
        let wt = try await putWorktreeManifest(on: owner.store, seq: 1)
        try await owner.store.advanceHead(wt.manifest.head(manifestID: wt.manifestID))

        let result = try await receiver.store.withProjectActivity(project: projectUUID) {
            try await receiver.coordinator.prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: "s1", manifestID: nil,
                candidates: ["owner"], progress: { _ in })
        }
        #expect(result == .ready(manifestID: wt.manifestID))
        #expect(
            await receiver.store.writerHeads(projectUUID: projectUUID)[
                HydrangeaStoredHeadKey(streamKey: worktreeKey)]?.manifestID == wt.manifestID)
    }

    // MARK: Heads fetches that never complete (Canary 1025)

    /// One scripted heads answer per fetch (nil: the holder refused the snapshot as over the frame
    /// cap, or its connection dropped before the last page), and a count of manifest fetches.
    private final class ScriptedHeads: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [[HydrangeaHead]?]
        private var manifestFetches = 0

        init(_ answers: [[HydrangeaHead]?]) { self.answers = answers }

        func next() -> [HydrangeaHead]? {
            lock.withLock { answers.isEmpty ? nil : answers.removeFirst() }
        }
        func noteManifestFetch() { lock.withLock { manifestFetches += 1 } }
        var manifestFetchCount: Int { lock.withLock { manifestFetches } }
    }

    private func scriptedCoordinator(
        _ script: ScriptedHeads, root: URL
    ) -> HydrangeaSyncCoordinator {
        HydrangeaSyncCoordinator(
            store: HydrangeaShardStore(
                root: root.appendingPathComponent("scripted"), keyProvider: { [key] _ in key }),
            keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { _, _ in script.next() },
                fetchManifests: { _, _, _ in
                    script.noteManifestFetch()
                    return [:]
                },
                fetchShards: { _, _, _ in [:] }),
            holdDecision: { _, _ in .pinned },
            capacityAdmission: { _ in .admitted(nil) }, ledgerWriter: { _, _, _ in })
    }

    private func scriptedHeads(_ count: Int) -> [HydrangeaHead] {
        (1...count).map {
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: "s\($0)"),
                manifestID: "manifest-\($0)", ownerGeneration: 1, snapshotSeq: UInt64($0))
        }
    }

    /// A holder whose heads reply came back `unavailable` is an unreachable holder: nothing is
    /// recorded for it and no chain is chased on its account.
    @Test func anUnavailableHeadsReplyIsAnUnreachableHolder() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = ScriptedHeads([nil])
        let coordinator = scriptedCoordinator(script, root: root)

        await coordinator.reconcile(projectUUID: nil, peers: ["octopus"])

        #expect(await coordinator.peerWriterHeadState()["octopus"] == nil)
        #expect(script.manifestFetchCount == 0)
    }

    /// Paged heads reach the coordinator only whole: a fetch that ends before its last page is
    /// nil, so the last full report stands. A partial snapshot here would replace the peer's heads
    /// and read every head on the missing pages as no longer held.
    @Test func aHeadsFetchThatEndsBeforeItsLastPageLeavesTheLastFullReport() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = scriptedHeads(3)
        let script = ScriptedHeads([full, nil])
        let coordinator = scriptedCoordinator(script, root: root)

        await coordinator.reconcile(projectUUID: nil, peers: ["octopus"])
        let applied = await coordinator.peerWriterHeadState()["octopus"]
        #expect(applied?.count == 3)
        let fetchesAfterFirst = script.manifestFetchCount

        await coordinator.reconcile(projectUUID: nil, peers: ["octopus"])
        #expect(await coordinator.peerWriterHeadState()["octopus"] == applied)
        #expect(script.manifestFetchCount == fetchesAfterFirst)
    }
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

    /// Every field the receiver keeps moves the digest, including the parts of retention the
    /// restore-roots stream added (stated count and digest) and the presence of an optional.
    @Test func everyHeadFieldMovesTheDigest() {
        let base = HydrangeaHeadsDigest.digest(of: [digestHead()])
        let root = HydrangeaRetainedRestoreRoot(
            manifestID: "r", ownerGeneration: 1, snapshotSeq: 1, successorCheckpointManifestID: "c")
        let variants: [HydrangeaHead] = [
            digestHead(session: "s2"), digestHead(session: nil), digestHead(session: ""),
            digestHead(writer: "w"), digestHead(seq: 3), digestHead(manifest: "m2"),
            digestHead(keyMissing: true), digestHead(keyGeneration: 1),
            digestHead(retention: nil),
            digestHead(retention: HydrangeaHeadRetention(retainedRestoreRoots: [])),
            digestHead(retention: HydrangeaHeadRetention(v: 2, retainedRestoreRoots: [root])),
            digestHead(retention: HydrangeaHeadRetention(
                retainedRestoreRoots: [root], retainedRestoreRootCount: 70,
                retainedRestoreRootsDigest: "d")),
            digestHead(retention: HydrangeaHeadRetention(
                retainedRestoreRoots: [root], retainedRestoreRootCount: 70,
                retainedRestoreRootsDigest: "e")),
            digestHead(project: UUID()),
        ]
        let digests = variants.map { HydrangeaHeadsDigest.digest(of: [$0]) }
        #expect(!digests.contains(base))
        #expect(Set(digests).count == digests.count)
        // A duplicate head is a different set, not the same one.
        #expect(HydrangeaHeadsDigest.digest(of: [digestHead(), digestHead()]) != base)
    }

    /// The apply rule: a project marked unchanged keeps the held heads only while their digest,
    /// recomputed at apply time, matches the one sent; every other unchanged mark is refetched;
    /// a project neither sent nor marked is gone.
    @Test func anUnchangedProjectIsKeptOnlyWhileItsDigestStillMatches() {
        let kept = UUID(uuidString: "0A000000-0000-4000-8000-000000000001")!
        let moved = UUID(uuidString: "0B000000-0000-4000-8000-000000000002")!
        let unsent = UUID(uuidString: "0C000000-0000-4000-8000-000000000003")!
        let contradicted = UUID(uuidString: "0D000000-0000-4000-8000-000000000004")!
        let changed = UUID(uuidString: "0E000000-0000-4000-8000-000000000005")!
        let keptHeads = [digestHead(project: kept)]
        let movedBefore = [digestHead(project: moved)]
        let movedNow = [digestHead(seq: 9, project: moved)]  // a push landed after the fetch
        let sent = [
            kept: HydrangeaHeadsDigest.digest(of: keptHeads),
            moved: HydrangeaHeadsDigest.digest(of: movedBefore),
            contradicted: HydrangeaHeadsDigest.digest(of: [digestHead(project: contradicted)]),
            changed: HydrangeaHeadsDigest.digest(of: [digestHead(project: changed)]),
        ]
        let held = [
            kept: keptHeads, moved: movedNow, unsent: [digestHead(project: unsent)],
            contradicted: [digestHead(project: contradicted)],
        ]
        let replyHeads = [
            digestHead(seq: 5, project: changed), digestHead(seq: 7, project: contradicted),
        ]
        let resolution = HydrangeaHeadsDigest.resolvingUnchanged(
            replyHeads, unchanged: [kept, moved, unsent, contradicted, kept], sent: sent,
            held: held)
        #expect(resolution.heads == [digestHead(seq: 5, project: changed)] + keptHeads)
        #expect(resolution.refetch == [moved, unsent, contradicted])

        // No marker at all: a full reply, applied as it is.
        let full = HydrangeaHeadsDigest.resolvingUnchanged(
            replyHeads, unchanged: [], sent: sent, held: held)
        #expect(full == .init(heads: replyHeads, refetch: []))
    }

    /// Through the coordinator: the whole reply rebuilt by the rule replaces the peer's report as
    /// any full reply does, so the unchanged project keeps its heads and a project the holder
    /// neither sent nor marked unchanged is removed (absence still means gone).
    @Test func aResolvedReplyKeepsUnchangedProjectsAndDropsGoneOnes() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = UUID(uuidString: "0F000000-0000-4000-8000-000000000006")!
        let stays = [digestHead(retention: nil)]
        let first = stays + [digestHead(retention: nil, project: gone)]
        let received = Dictionary(grouping: first, by: \.key.projectUUID)
        let resolved = HydrangeaHeadsDigest.resolvingUnchanged(
            [], unchanged: [projectUUID],
            sent: HydrangeaHeadsDigest.digests(byProject: first), held: received)
        #expect(resolved.refetch.isEmpty)
        let script = ScriptedHeads([first, resolved.heads])
        let coordinator = scriptedCoordinator(script, root: root)

        await coordinator.reconcile(projectUUID: nil, peers: ["octopus"])
        #expect(await coordinator.peerWriterHeadState()["octopus"]?.count == 2)
        await coordinator.reconcile(projectUUID: nil, peers: ["octopus"])
        let after = await coordinator.peerWriterHeadState()["octopus"]
        #expect(after.map { Array($0.values) } == stays)
    }
}
