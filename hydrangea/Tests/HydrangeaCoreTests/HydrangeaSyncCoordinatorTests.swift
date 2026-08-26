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
                let heads = await peerStore.heads(projectUUID: project ?? self.projectUUID)
                return Array(heads.values)
            },
            fetchManifests: { [weak mesh] peer, project, ids in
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
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { _ in held }, transport: transport,
            relayPayloadLimit: relayPayloadLimit)
        return (store, coordinator)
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
        #expect(await a.coordinator.chainsAwaitingDirectLink().contains(chainKey))

        // A direct path opens ⇒ the deferred chain completes.
        mesh.setRelayOnly([])
        await a.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await a.store.heads(projectUUID: projectUUID)[chainKey] == produced.head)
        #expect(await a.coordinator.chainsAwaitingDirectLink().isEmpty)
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
                let heads = await peerStore.heads(projectUUID: project ?? self.projectUUID)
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
                store: store, keyProvider: { [key] _ in key }, transport: transport)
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
    /// adopted only after this member holds *those* closures and *their* shards — before it has
    /// even asked for the head's own chain. Adopting republishes the claim, and a member that
    /// gossips a retention it cannot serve is precisely the dishonest head §5.3 forbids.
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
                "m:\(severed.manifestID)", "s:\(severed.shardID)",
                "m:\(checkpoint.manifestID)", "s:\(checkpoint.shardID)",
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

        await a.coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(await a.store.heads(projectUUID: projectUUID)[worktreeKey] == firstHead)
        #expect(
            await a.coordinator.retainedRootBlocks()[worktreeKey]
                == .rootUnavailable(ghost))
        // The head's own chain was never even asked for: the roots come first, always.
        #expect(!log.order().contains("m:\(checkpoint.manifestID)"))
        #expect(log.order().contains("m:\(ghost)"))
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
        #expect(await a.coordinator.retainedRootBlocks()[worktreeKey] == .malformedRoot(""))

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
            await a.coordinator.retainedRootBlocks()[worktreeKey]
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
}
