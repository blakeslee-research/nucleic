import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// Replication routing for the trace root (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.2–3.3, N3):
/// a second sync coordinator over `hydrangea-trace/`, the head split every peer reply goes through,
/// placement by the main storage policy, the shared disk cap, and eviction of both roots.
@Suite("Hydrangea trace replication", .serialized)
struct HydrangeaTraceReplicationTests {
    static let session = SessionID(rawValue: "replicated-trace")
    static var project: UUID { HydrangeaNodeTraceRig.project }

    /// One host: its trace store, its replication, and (for the routing test) a main store.
    struct Host {
        let rig: HydrangeaNodeTraceRig
        let store: HydrangeaTraceStore
        let replication: HydrangeaNodeTraceReplication
        let main: HydrangeaShardStore

        init() throws {
            rig = try HydrangeaNodeTraceRig()
            store = rig.store()
            replication = HydrangeaNodeTraceReplication(
                store: store,
                keyring: HydrangeaTraceKeyring(provider: { _ in HydrangeaNodeTraceRig.key }))
            main = HydrangeaShardStore(
                root: rig.shardRoot, keyProvider: { _ in HydrangeaNodeTraceRig.key })
        }

        /// Seals `count` segments on the session's trace chain as its owner.
        @discardableResult
        func produce(segments count: Int, generation: UInt64 = 1) async throws -> HydrangeaHead {
            let producer = HydrangeaTraceProducer(
                store: store, durabilityStoreRoot: rig.durability, ownerDeviceID: "owner-a",
                keyProvider: { _ in HydrangeaNodeTraceRig.key }, currentGeneration: { _ in generation })
            try await producer.open(
                sessionID: HydrangeaTraceReplicationTests.session,
                project: .init(uuid: HydrangeaTraceReplicationTests.project), generation: generation)
            var head: HydrangeaHead?
            for index in 0..<count {
                try await producer.record(
                    [HydrangeaTraceEvent(
                        seq: 0, generation: 0, atMs: UInt64(index),
                        sessionID: HydrangeaTraceReplicationTests.session,
                        attribution: .init(
                            turn: 0, step: .init(index: index, phase: .known(.inStep), basis: .known(.window)),
                            host: "owner-a", environment: .init(.container, id: "ctr"),
                            source: .known(.kernel), coverage: .containerWithShell),
                        body: .processExec(.init(path: "/bin/step\(index)", comm: "sh", pid: 1)))],
                    sessionID: HydrangeaTraceReplicationTests.session)
                head = try await producer.quiesce(sessionID: HydrangeaTraceReplicationTests.session)
            }
            return try #require(head)
        }

        /// The peer transport another host reaches this one through: heads replies carry this host's
        /// main heads *and* its trace heads, as the node's serving path does.
        var served: HydrangeaSyncCoordinator.PeerTransport {
            let replication = self.replication
            let main = self.main
            return HydrangeaSyncCoordinator.PeerTransport(
                fetchHeads: { _, projectUUID in
                    var heads: [HydrangeaHead] = []
                    if let projectUUID {
                        heads = Array(await main.heads(projectUUID: projectUUID).values)
                    }
                    return heads + (await replication.heads(projectUUID: projectUUID))
                },
                fetchManifests: { _, projectUUID, ids in
                    var out: [String: Data] = [:]
                    for id in ids {
                        if let blob = await main.manifestBlob(id: id, projectUUID: projectUUID) {
                            out[id] = blob
                        } else if let blob = await replication.manifestBlob(
                            id: id, projectUUID: projectUUID)
                        {
                            out[id] = blob
                        }
                    }
                    return out
                },
                fetchShards: { _, projectUUID, ids in
                    var out: [String: Data] = [:]
                    for id in ids {
                        if let blob = await main.shard(id: id, projectUUID: projectUUID) {
                            out[id] = blob
                        } else if let blob = await replication.shardBlob(
                            id: id, projectUUID: projectUUID)
                        {
                            out[id] = blob
                        }
                    }
                    return out
                })
        }
    }

    static func policy(
        _ decision: HydrangeaHoldDecision = .replica, cap: UInt64? = nil, mainUsage: UInt64 = 0
    ) -> HydrangeaNodeTraceReplication.Policy {
        .init(
            holdDecision: { _, _ in decision }, capBytes: { cap }, mainUsageBytes: { mainUsage })
    }

    @Test func twoNodesReplicateATraceChainAndFollowItsPushes() async throws {
        let owner = try Host()
        let replica = try Host()
        let head = try await owner.produce(segments: 2)
        await replica.replication.activate(transport: owner.served, policy: Self.policy())
        await replica.replication.reconcile(peers: ["owner"])
        #expect(await replica.store.head(projectUUID: Self.project, sessionID: Self.session) == head)
        // The replica holds every manifest and shard the chain reaches, and reads the same events.
        let replicated = try await chainEvents(replica.store)
        #expect(replicated == (try await chainEvents(owner.store)))
        #expect(replicated.count == 2)

        // A pushed head advances the replica (the `hydrangeaHeadAdvanced` path).
        let next = try await owner.produce(segments: 1)
        await replica.replication.observe(next, from: "owner", candidates: [])
        #expect(await replica.store.head(projectUUID: Self.project, sessionID: Self.session) == next)
        await replica.replication.deactivate()
        #expect(!(await replica.replication.isActive))
    }

    @Test func aCapablePeersTraceHeadsLandOnlyInTheTraceRoot() async throws {
        let owner = try Host()
        let replica = try Host()
        let head = try await owner.produce(segments: 1)
        // The replica's main coordinator gets the node's main transport: trace heads are split off.
        let raw = owner.served
        let mainCoordinator = HydrangeaSyncCoordinator(
            store: replica.main, keyProvider: { _ in HydrangeaNodeTraceRig.key },
            transport: replica.replication.mainTransport(raw))
        await replica.replication.activate(transport: raw, policy: Self.policy())

        await mainCoordinator.reconcile(projectUUID: nil, peers: ["owner"])
        await replica.replication.reconcile(peers: ["owner"])

        #expect(await replica.main.heads(projectUUID: Self.project).isEmpty)
        let mainHeadsFile = replica.rig.shardRoot
            .appendingPathComponent(Self.project.uuidString.lowercased())
            .appendingPathComponent("heads.json")
        let upperHeadsFile = replica.rig.shardRoot
            .appendingPathComponent(Self.project.uuidString)
            .appendingPathComponent("heads.json")
        for file in [mainHeadsFile, upperHeadsFile] {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            #expect(!text.contains("\"trace\""))
        }
        #expect(await replica.store.head(projectUUID: Self.project, sessionID: Self.session) == head)
        #expect(replica.store.root.lastPathComponent == "hydrangea-trace")
        // The split itself: the main half never carries a trace head.
        let split = HydrangeaTraceRouting.split(await replica.replication.heads(projectUUID: nil))
        #expect(split.main.isEmpty && split.trace == [head])
    }

    @Test func aMemberOutsideTheReplicaSetHoldsNoTrace() async throws {
        let owner = try Host()
        let bystander = try Host()
        try await owner.produce(segments: 1)
        await bystander.replication.activate(transport: owner.served, policy: Self.policy(.notAssigned))
        await bystander.replication.reconcile(peers: ["owner"])
        #expect(await bystander.store.head(projectUUID: Self.project, sessionID: Self.session) == nil)
    }

    @Test func theDiskCapCountsBothRoots() async throws {
        let owner = try Host()
        try await owner.produce(segments: 1)
        // The main root alone already fills the cap: the trace chain is deferred, not taken.
        let full = try Host()
        await full.replication.activate(
            transport: owner.served, policy: Self.policy(cap: 1_000_000, mainUsage: 1_000_000))
        await full.replication.reconcile(peers: ["owner"])
        #expect(await full.store.head(projectUUID: Self.project, sessionID: Self.session) == nil)
        // Room left: taken, and its bytes now count.
        let roomy = try Host()
        await roomy.replication.activate(
            transport: owner.served, policy: Self.policy(cap: 1_000_000, mainUsage: 0))
        await roomy.replication.reconcile(peers: ["owner"])
        #expect(await roomy.store.head(projectUUID: Self.project, sessionID: Self.session) != nil)
        #expect(await roomy.replication.usageBytes() > 0)
    }

    /// 1041: a root whose usage is not measured yet (its paced walk has not landed) is unknown,
    /// not zero. Admission under a cap defers; it never reserves against an undercount — whether the
    /// unknown side is the trace root's own usage or the main root's (the producer's policy reports
    /// an unreadable main total as `UInt64.max`).
    @Test func traceAdmissionDefersWhileUsageIsUnmeasured() async throws {
        let owner = try Host()
        try await owner.produce(segments: 1)

        // The trace root holds something, has no account, and measures by the paced walk only.
        let unmeasured = try Host()
        let seed = Data("a shard already on disk".utf8)
        try await unmeasured.store.shards.putShard(
            ciphertext: seed, expectedID: HydrangeaCrypto.blobID(seed), projectUUID: Self.project)
        unmeasured.store.shards.setUsageMeasurementDeferred(true)
        await unmeasured.replication.activate(
            transport: owner.served, policy: Self.policy(cap: 1_000_000, mainUsage: 0))
        await unmeasured.replication.reconcile(peers: ["owner"])
        #expect(
            await unmeasured.store.head(projectUUID: Self.project, sessionID: Self.session) == nil,
            "an unmeasured trace root is not read as empty")

        // The main side: an unreadable total saturates, and the admission defers.
        let unknownMain = try Host()
        await unknownMain.replication.activate(
            transport: owner.served,
            policy: Self.policy(cap: 1_000_000, mainUsage: UInt64.max))
        await unknownMain.replication.reconcile(peers: ["owner"])
        #expect(
            await unknownMain.store.head(projectUUID: Self.project, sessionID: Self.session) == nil)
    }

    /// What the service's budget reads: `strictUsage()` is nil while any trace project is not
    /// measured yet — an unknown the service must not count as zero (a replica's trace bytes count
    /// against the cap) — and the by-project figures once it is.
    @Test func theStrictUsageAnswerIsNilWhileATraceProjectIsUnmeasuredAndKnownOtherwise() async throws {
        let seed = Data("a shard already on disk".utf8)

        let unmeasured = try Host()
        try await unmeasured.store.shards.putShard(
            ciphertext: seed, expectedID: HydrangeaCrypto.blobID(seed), projectUUID: Self.project)
        unmeasured.store.shards.setUsageMeasurementDeferred(true)
        #expect(await unmeasured.replication.strictUsage() == nil,
                "an unmeasured trace project is unknown, not an empty root")

        let measured = try Host()
        try await measured.store.shards.putShard(
            ciphertext: seed, expectedID: HydrangeaCrypto.blobID(seed), projectUUID: Self.project)
        let usage = try #require(await measured.replication.strictUsage())
        #expect((usage.bytesByProject[Self.project] ?? 0) > 0)
        #expect(usage.bytesTotal == usage.bytesByProject[Self.project])
    }

    /// A trace root that does not exist yet is a known zero, not an unknown: a fresh node admits
    /// under a cap. A root that exists but cannot be read as a store (here a regular file where
    /// the directory belongs, which holds even when the tests run as root) still defers.
    @Test func anAbsentTraceRootIsZeroButAnUnreadableOneDefers() async throws {
        let owner = try Host()
        try await owner.produce(segments: 1)

        let fresh = try Host()
        #expect(HydrangeaNodeTraceReplication.storeRootIsAbsent(fresh.store.root))
        await fresh.replication.activate(
            transport: owner.served, policy: Self.policy(cap: 1_000_000, mainUsage: 0))
        await fresh.replication.reconcile(peers: ["owner"])
        #expect(await fresh.store.head(projectUUID: Self.project, sessionID: Self.session) != nil)

        let unreadable = try Host()
        try FileManager.default.createDirectory(
            at: unreadable.store.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(
            atPath: unreadable.store.root.path, contents: Data("not a store".utf8)))
        #expect(!HydrangeaNodeTraceReplication.storeRootIsAbsent(unreadable.store.root))
        await unreadable.replication.activate(
            transport: owner.served, policy: Self.policy(cap: 1_000_000, mainUsage: 0))
        await unreadable.replication.reconcile(peers: ["owner"])
        #expect(
            await unreadable.store.head(projectUUID: Self.project, sessionID: Self.session) == nil)
    }

    /// The budget's read draws the same line (1043): a trace root that does not exist yet answers a
    /// known zero, so a fresh node's budget stays known and it is still placed as a replica; a root
    /// that exists but cannot be read, or holds a project not yet measured, stays unknown (nil).
    @Test func theStrictUsageOfAnAbsentTraceRootIsZeroAndOfAnUnreadableOneUnknown() async throws {
        let fresh = try Host()
        fresh.store.shards.setUsageMeasurementDeferred(true)
        #expect(HydrangeaNodeTraceReplication.storeRootIsAbsent(fresh.store.root))
        #expect(await fresh.replication.strictUsage() == .zero)

        let unreadable = try Host()
        try FileManager.default.createDirectory(
            at: unreadable.store.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(
            atPath: unreadable.store.root.path, contents: Data("not a store".utf8)))
        #expect(await unreadable.replication.strictUsage() == nil)

        let seed = Data("a shard already on disk".utf8)
        let unmeasured = try Host()
        try await unmeasured.store.shards.putShard(
            ciphertext: seed, expectedID: HydrangeaCrypto.blobID(seed), projectUUID: Self.project)
        unmeasured.store.shards.setUsageMeasurementDeferred(true)
        #expect(!HydrangeaNodeTraceReplication.storeRootIsAbsent(unmeasured.store.root))
        #expect(await unmeasured.replication.strictUsage() == nil)
    }

    /// The production seams — the `.live` factory and `installIfNeeded` beside the trace root's
    /// binding — are what switch both stores to the deferred measure; the default stays inline.
    @MainActor
    @Test func theLiveInstallLeavesBothStoresInDeferredMode() async throws {
        let host = try Host()
        let bare = HydrangeaShardStore(
            root: host.rig.shardRoot, keyProvider: { _ in HydrangeaNodeTraceRig.key })
        #expect(!bare.usageMeasurementDeferred, "a bare store keeps the inline measure")
        #expect(!host.store.shards.usageMeasurementDeferred)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-live-install-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("host-A")
        let box = HydrangeaDurabilityRuntimeBox()
        box.traceReplication.install(host.replication)
        try await box.installIfNeeded(
            factory: .live, root: root, escrow: .none, ownerDeviceID: provider)

        let service = try #require(await box.withRuntime { $0 } as? HydrangeaService)
        #expect(service.store.usageMeasurementDeferred)
        #expect(host.store.shards.usageMeasurementDeferred)
    }

    /// 1042: the trace store was switched to the deferred measure by `installIfNeeded`, and only if
    /// the replication slot was already filled; a store that missed it measured inline for the life
    /// of the process. The node sets it where it builds the store, so it is deferred before the
    /// durability runtime is installed — or if it never is.
    @MainActor
    @Test func theNodesTraceStoreIsDeferredFromConstruction() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-trace-deferred-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)
        let dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
        let node = HydrangeaNode(
            uncheckedForTesting: .init(
                hostName: "Deferred", selfKind: .mac,
                transports: .init(enabled: [], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval, durabilityStoreRoot: root,
                profile: .headless),
            delegates: delegates, serverDependencies: dependencies)
        // No durability runtime has been installed: nothing but the construction did this.
        #expect(node.traceReplication.store.shards.usageMeasurementDeferred)
        #expect(node.trace.store.shards.usageMeasurementDeferred)
    }

    @Test func evictingAProjectRemovesItsTraceDirectory() async throws {
        let owner = try Host()
        try await owner.produce(segments: 1)
        #expect(await owner.store.shards.knownProjects() == [Self.project])
        await owner.replication.evict(projects: [Self.project])
        #expect(await owner.store.shards.knownProjects().isEmpty)
        #expect(await owner.replication.heads(projectUUID: nil).isEmpty)
    }

    @Test func aReconcileReusesTheMainPassesTraceHeads() async throws {
        let owner = try Host()
        let replica = try Host()
        try await owner.produce(segments: 1)
        let counter = Counter()
        let raw = owner.served
        let counted = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { peer, project in
                counter.bump()
                return await raw.fetchHeads(peer, project)
            },
            fetchManifests: raw.fetchManifests, fetchShards: raw.fetchShards)
        let mainCoordinator = HydrangeaSyncCoordinator(
            store: replica.main, keyProvider: { _ in HydrangeaNodeTraceRig.key },
            transport: replica.replication.mainTransport(counted))
        await replica.replication.activate(transport: counted, policy: Self.policy())
        await mainCoordinator.reconcile(projectUUID: nil, peers: ["owner"])
        await replica.replication.reconcile(peers: ["owner"])
        #expect(counter.value == 1)
        #expect(await replica.store.head(projectUUID: Self.project, sessionID: Self.session) != nil)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func bump() { lock.withLock { count += 1 } }
    }

    func chainEvents(_ store: HydrangeaTraceStore) async throws -> [HydrangeaTraceEvent] {
        guard let head = await store.head(projectUUID: Self.project, sessionID: Self.session) else {
            return []
        }
        var segments: [[HydrangeaTraceEvent]] = []
        var cursor: String? = head.manifestID
        while let id = cursor, let manifest = try await store.shards.manifest(id: id, projectUUID: Self.project) {
            let payload = try await HydrangeaSegmentSealing.payload(
                of: manifest, crypto: HydrangeaCrypto(projectKey: HydrangeaNodeTraceRig.key),
                store: store.shards)
            segments.append(try HydrangeaTraceSegment.decode(payload).events)
            cursor = manifest.parentManifest
        }
        return segments.reversed().flatMap { $0 }
    }
}
