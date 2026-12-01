import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// The project keys the trace store and its replication read, resolved from the durability
/// runtime's custody once it is installed. Until then every key reads as missing, so a seal fails
/// `keyMissing` (its events stay journaled) and a chain is deferred, never mis-sealed.
public final class HydrangeaTraceKeyring: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: HydrangeaShardStore.KeyProvider?

    public init(provider: HydrangeaShardStore.KeyProvider? = nil) {
        self.provider = provider
    }

    public var isInstalled: Bool { lock.withLock { provider != nil } }

    public func install(_ provider: @escaping HydrangeaShardStore.KeyProvider) {
        lock.withLock { self.provider = provider }
    }

    public func key(for projectUUID: UUID) -> HydrangeaCrypto.ProjectKey? {
        let provider = lock.withLock { self.provider }
        return provider?(projectUUID)
    }

    public var keyProvider: HydrangeaShardStore.KeyProvider {
        { [self] in key(for: $0) }
    }
}

/// Which store a head belongs to (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.2): `trace` heads to
/// the `hydrangea-trace/` root, every other stream to the main root. Every seam a peer's heads enter
/// through partitions with this, so a trace head can never reach the main root's `heads.json`, where
/// a pre-C3 build's strict load would fail on it.
public enum HydrangeaTraceRouting {
    public static func isTrace(_ head: HydrangeaHead) -> Bool { head.key.stream == .trace }

    public static func split(
        _ heads: [HydrangeaHead]
    ) -> (main: [HydrangeaHead], trace: [HydrangeaHead]) {
        var main: [HydrangeaHead] = []
        var trace: [HydrangeaHead] = []
        for head in heads {
            if isTrace(head) { trace.append(head) } else { main.append(head) }
        }
        return (main, trace)
    }
}

/// Replicates the trace store's chains (§3.3): a second `HydrangeaSyncCoordinator` over the
/// `hydrangea-trace/` root, driven by the same peer transport, placement and fence as the main one.
///
/// - **Placement.** The hold decision is the main store's storage policy for the project, so a
///   trace rides the project's R=2 rendezvous replica set. A member without
///   `canServeHydrangeaTrace` is never sent trace heads, so during rollout a trace may have fewer
///   copies than its project.
/// - **The fence.** The coordinator advances a head only after holding everything it reaches, and
///   the store refuses any head that does not raise `(ownerGeneration, snapshotSeq)`: a superseded
///   owner's chain cannot overwrite its successor's.
/// - **Accounting.** Admission counts both roots against the one disk cap. The holding ledger stays
///   in the main root, so this coordinator writes none.
/// - **Heads.** The main coordinator's heads fetch and this one's share one round trip: the main
///   transport hands the trace half of each reply here, and a reconcile within
///   ``headsReuseInterval`` answers from it.
public actor HydrangeaNodeTraceReplication {
    public static let headsReuseInterval: TimeInterval = 15

    public struct Policy: Sendable {
        public var holdDecision: HoldDecisionProvider
        /// The disk cap both roots count against; nil is uncapped.
        public var capBytes: @Sendable () async -> UInt64?
        /// The main root's strict total usage.
        public var mainUsageBytes: @Sendable () async -> UInt64

        public init(
            holdDecision: @escaping HoldDecisionProvider,
            capBytes: @escaping @Sendable () async -> UInt64? = { nil },
            mainUsageBytes: @escaping @Sendable () async -> UInt64 = { 0 }
        ) {
            self.holdDecision = holdDecision
            self.capBytes = capBytes
            self.mainUsageBytes = mainUsageBytes
        }
    }

    public nonisolated let store: HydrangeaTraceStore
    public nonisolated let keyring: HydrangeaTraceKeyring
    private let now: @Sendable () -> Date
    private var coordinator: HydrangeaSyncCoordinator?
    private var reportedTraceHeads: [String: (projectUUID: UUID?, heads: [HydrangeaHead], at: Date)] = [:]

    public init(
        store: HydrangeaTraceStore, keyring: HydrangeaTraceKeyring,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.keyring = keyring
        self.now = now
    }

    public var isActive: Bool { coordinator != nil }

    // MARK: Transport

    /// The transport the main coordinator gets: every heads reply loses its trace heads, which are
    /// kept for this coordinator instead.
    public nonisolated func mainTransport(
        _ raw: HydrangeaSyncCoordinator.PeerTransport
    ) -> HydrangeaSyncCoordinator.PeerTransport {
        HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak self] peer, projectUUID in
                guard let heads = await raw.fetchHeads(peer, projectUUID) else { return nil }
                let split = HydrangeaTraceRouting.split(heads)
                await self?.noteReported(split.trace, projectUUID: projectUUID, from: peer)
                return split.main
            },
            fetchManifests: raw.fetchManifests,
            fetchShards: raw.fetchShards,
            transportClass: raw.transportClass,
            fetchRetainedRoots: raw.fetchRetainedRoots)
    }

    /// The transport this coordinator gets: heads replies keep only trace heads.
    nonisolated func traceTransport(
        _ raw: HydrangeaSyncCoordinator.PeerTransport
    ) -> HydrangeaSyncCoordinator.PeerTransport {
        HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak self] peer, projectUUID in
                if let reused = await self?.reusableHeads(projectUUID: projectUUID, from: peer) {
                    return reused
                }
                guard let heads = await raw.fetchHeads(peer, projectUUID) else { return nil }
                let trace = HydrangeaTraceRouting.split(heads).trace
                await self?.noteReported(trace, projectUUID: projectUUID, from: peer)
                return trace
            },
            fetchManifests: raw.fetchManifests,
            fetchShards: raw.fetchShards,
            transportClass: raw.transportClass,
            fetchRetainedRoots: raw.fetchRetainedRoots)
    }

    func noteReported(_ heads: [HydrangeaHead], projectUUID: UUID?, from peer: String) {
        reportedTraceHeads[peer] = (projectUUID, heads, now())
    }

    private func reusableHeads(projectUUID: UUID?, from peer: String) -> [HydrangeaHead]? {
        guard let reported = reportedTraceHeads[peer],
            now().timeIntervalSince(reported.at) <= Self.headsReuseInterval
        else { return nil }
        if reported.projectUUID == nil {
            return projectUUID.map { uuid in reported.heads.filter { $0.key.projectUUID == uuid } }
                ?? reported.heads
        }
        return reported.projectUUID == projectUUID ? reported.heads : nil
    }

    // MARK: Lifecycle

    /// Starts replicating over `raw` (the unfiltered peer transport).
    public func activate(transport raw: HydrangeaSyncCoordinator.PeerTransport, policy: Policy) {
        let store = self.store
        coordinator = HydrangeaSyncCoordinator(
            store: store.shards, keyProvider: keyring.keyProvider,
            transport: traceTransport(raw),
            holdDecision: policy.holdDecision,
            capacityAdmission: { plan in
                guard let cap = await policy.capBytes() else { return .admitted(nil) }
                // The trace root's own usage unknown (not yet measured while its paced walk runs,
                // or a failed strict read) is never zero: admission defers, as the service's own
                // closure does. A root that does not exist yet holds nothing: a known zero.
                let traceBytes: UInt64
                if Self.storeRootIsAbsent(store.root) {
                    traceBytes = 0
                } else if let traceUsage = try? await store.shards.strictTotalUsage() {
                    traceBytes = traceUsage.bytesTotal
                } else {
                    return .deferredDiskCap(requiredBytes: plan.additionalBytes, availableBytes: 0)
                }
                let counted = (await policy.mainUsageBytes())
                    .addingReportingOverflow(traceBytes)
                switch await store.shards.reserve(
                    bytes: plan.additionalBytes, capBytes: cap,
                    countedBytes: counted.overflow ? .max : counted.partialValue)
                {
                case .admitted(let reservation):
                    return .admitted(reservation)
                case .deferredDiskCap(let required, let available):
                    return .deferredDiskCap(requiredBytes: required, availableBytes: available)
                }
            })
    }

    /// Whether a store root does not exist at all (`lstat` says ENOENT). Only that is a known
    /// zero; a root that exists but cannot be read, or any other `lstat` failure, is not.
    static func storeRootIsAbsent(_ root: URL) -> Bool {
        var info = stat()
        return lstat(root.path, &info) != 0 && errno == ENOENT
    }

    public func deactivate() {
        coordinator = nil
        reportedTraceHeads = [:]
    }

    // MARK: Replication

    /// A peer pushed a trace head.
    public func observe(_ head: HydrangeaHead, from peer: String, candidates: [String]) async {
        guard HydrangeaTraceRouting.isTrace(head), let coordinator else { return }
        await coordinator.observeHeadAdvanced(head, from: peer, candidates: candidates)
    }

    public func reconcile(peers: [String]) async {
        guard let coordinator else { return }
        await coordinator.reconcile(projectUUID: nil, peers: peers)
    }

    public func updatePeerConnections(_ connections: [String: Bool]) async {
        guard let coordinator else { return }
        for (peer, connected) in connections {
            if connected {
                await coordinator.markPeerConnected(peer)
            } else {
                await coordinator.markPeerDisconnected(peer)
            }
        }
    }

    // MARK: Serving

    /// The trace heads this host holds, for a heads reply (the connection filters them by the
    /// peer's capability).
    public func heads(projectUUID: UUID?) async -> [HydrangeaHead] {
        var projects: [UUID]
        if let projectUUID {
            projects = [projectUUID]
        } else {
            projects = await store.shards.knownProjects()
        }
        var heads: [HydrangeaHead] = []
        for project in projects.sorted(by: { $0.uuidString < $1.uuidString }) {
            heads += await store.shards.heads(projectUUID: project).values.sorted {
                ($0.key.sessionID ?? "") < ($1.key.sessionID ?? "")
            }
        }
        return heads
    }

    /// Manifest and shard ids are content hashes, so a lookup the main store misses can fall
    /// through here without ambiguity (§3.2 "Fetching").
    public func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.shards.manifestBlob(id: id, projectUUID: projectUUID)
    }

    public func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.shards.shard(id: id, projectUUID: projectUUID)
    }

    // MARK: Retention

    /// Drops each project's directory in the trace root: project eviction covers both roots.
    public func evict(projects: [UUID]) async {
        for project in projects { try? await store.shards.evict(project: project) }
    }

    /// The trace root's own reachability pass over its own heads. A trace chain is only rebased by
    /// compaction, so the orphan pass is all it needs; `.full` is never run here.
    public func collectGarbage(projectUUID: UUID, mode: HydrangeaGCMode, now: Date) async
        -> HydrangeaGCProjectReport
    {
        await store.shards.collectGarbage(
            project: projectUUID, mode: mode == .full ? .orphanOnly : mode, now: now)
    }

    /// The trace root's strict usage by project, for the service to count with its own store's;
    /// nil when it cannot be read *or when any trace project is not yet measured* (the trace store
    /// defers its measures, and the strict total throws for a project still awaiting its walk).
    /// That nil means "unknown", never "nothing": trace projects share the main project ids, so a
    /// replica's trace bytes count against the cap, and the service's budget answers unknown while
    /// this does (``HydrangeaService/setAuxiliaryUsage(_:)``) rather than count the root as zero.
    /// The provider's type is public API, so it stays this one-value answer.
    ///
    /// A trace root that does not exist yet (`lstat` says ENOENT, the state of every node that has
    /// not received a trace segment) holds nothing: that is a known zero, as the capacity
    /// admission above treats it. Answering nil for it left a fresh node's budget unknown, so it
    /// advertised no capacity and was never placed as a replica.
    public func strictUsage() async -> HydrangeaStoreTotalUsage? {
        if Self.storeRootIsAbsent(store.root) { return .zero }
        return try? await store.shards.strictTotalUsage()
    }

    /// Bytes the trace root holds (accounting counts both roots).
    public func usageBytes() async -> UInt64 {
        (try? await store.shards.strictTotalUsage().bytesTotal) ?? 0
    }
}

/// The node's one trace replication, reachable from the durability box (which every replication
/// seam already holds) without widening any of their signatures. Installed once, at construction.
public final class HydrangeaTraceReplicationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var installed: HydrangeaNodeTraceReplication?

    public init() {}

    public var current: HydrangeaNodeTraceReplication? { lock.withLock { installed } }

    public func install(_ replication: HydrangeaNodeTraceReplication) {
        lock.withLock { installed = replication }
    }
}
