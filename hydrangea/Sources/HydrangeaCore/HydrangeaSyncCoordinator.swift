import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif

public struct HydrangeaDirectLinkRequirement: Sendable, Equatable {
    public let streams: Set<HydrangeaStreamKey>
    public let largestDeferredPayloadBytes: UInt64
}

public enum HydrangeaBackfillProgress: Sendable, Equatable {
    case discoveringHeads
    case discoveringManifests(stream: HydrangeaStreamKey, discovered: Int)
    case fetching(completed: Int, total: Int)
    case verifying
    case materializing
}

public enum HydrangeaBackfillPreparation: Sendable, Equatable {
    case ready(manifestID: String)
    case needsDirectLink(HydrangeaDirectLinkRequirement)
    case nothingToRestore
}

/// The local head advances a restore has *earned* but not yet published.
///
/// A back-fill proves a closure is locally servable. Only the Git apply that follows proves it is
/// locally *usable* — that every pack indexes, that the promised tips are here, that the object
/// graph under them is closed. Between those two facts the advances live here, in memory, on the
/// restoring call's own stack: a pack that fails to index, a connectivity check that finds a
/// hole, or a cancelled restore simply drops this box and every local head stays exactly where it
/// was. Publishing is the caller's explicit second step
/// (``HydrangeaSyncCoordinator/commitStagedHeads(_:)``), taken only after the apply succeeded.
///
/// Discarding is not a rollback: nothing here moves a head backward or deletes a shared Git
/// object. The packs an abandoned restore did index stay in the object database as harmless spare
/// objects, and the next attempt re-derives the same advances from the same unchanged local heads.
final class HydrangeaStagedHeads: @unchecked Sendable {
    private let lock = NSLock()
    private var staged: [HydrangeaHead] = []

    init() {}

    /// The advances this restore earned, in the order they must be published.
    var pending: [HydrangeaHead] {
        lock.lock()
        defer { lock.unlock() }
        return staged
    }

    func stage(_ heads: [HydrangeaHead]) {
        lock.lock()
        defer { lock.unlock() }
        staged = heads
    }

    /// Drop everything staged. A failed or cancelled restore publishes nothing.
    func discard() {
        lock.lock()
        defer { lock.unlock() }
        staged = []
    }
}

public enum HydrangeaBackfillError: Error, Equatable {
    case keyMissing(UUID)
    case conflictingHeads(HydrangeaStreamKey)
    case manifestNotReachable(String)
    case noHolders
    case cancelled
    /// A selected head carries only the tail of its retained roots, and neither this member's own
    /// list nor any candidate's roots view could complete it.
    case retainedRootsUnavailable(HydrangeaStreamKey)
}

public typealias HoldDecisionProvider = @Sendable (
    _ projectUUID: UUID, _ ownerDeviceID: String
) async -> HydrangeaHoldDecision

public struct HydrangeaIncomingChainPlan: Sendable {
    public let target: HydrangeaHead
    public let ownerDeviceID: String
    public let manifestIDs: Set<String>
    public let shardIDs: Set<String>
    public let additionalBytes: UInt64

    public init(
        target: HydrangeaHead, ownerDeviceID: String, manifestIDs: Set<String>,
        shardIDs: Set<String>, additionalBytes: UInt64
    ) {
        self.target = target
        self.ownerDeviceID = ownerDeviceID
        self.manifestIDs = manifestIDs
        self.shardIDs = shardIDs
        self.additionalBytes = additionalBytes
    }
}

public enum HydrangeaChainAdmission: Sendable {
    case admitted(HydrangeaBudgetReservation?)
    case deferredDiskCap(requiredBytes: UInt64, availableBytes: UInt64)
}

public typealias CapacityAdmissionProvider = @Sendable (
    _ plan: HydrangeaIncomingChainPlan
) async -> HydrangeaChainAdmission

public struct HydrangeaDiskCapDeferral: Sendable, Equatable {
    public let target: HydrangeaHead
    public let requiredBytes: UInt64
    public let availableBytes: UInt64
    public let observedAt: Date

    public init(
        target: HydrangeaHead, requiredBytes: UInt64, availableBytes: UInt64, observedAt: Date
    ) {
        self.target = target
        self.requiredBytes = requiredBytes
        self.availableBytes = availableBytes
        self.observedAt = observedAt
    }
}

/// Keeps this member's Hydrangea store caught up with the mesh (docs/HYDRANGEA_SHARDING.md §8.2,
/// §8.5): on a pushed `hydrangeaHeadAdvanced` — or a reconcile pass against a peer's full head
/// state — it walks the manifest chain back to something it holds, fetches the missing
/// shards, and only then advances its own head, so a gossiped head is always an honest
/// "I hold everything reachable" claim (the durability ack, §5.3).
///
/// Backfill (a new replica member, a returning device, a replaced device) is the same code
/// with no special mode: exchange heads → walk chains → fetch missing.
///
/// Transport is injected (the `TranscriptSyncCoordinator` pattern) so the whole replication
/// discipline — including 3-member convergence through partition/rejoin — is testable against
/// in-memory fakes; the `PeerClient` adapter binds the closures to real wire verbs.
public actor HydrangeaSyncCoordinator {
    /// How a peer is currently reachable — drives the §8.4 relay payload policy.
    public enum TransportClass: Sendable, Equatable {
        case direct  // LAN / tailnet: no size limit
        case relay   // metered fallback: steady-state manifests only, ≤ the payload limit
        case unknown // no live transport hint: never eligible for payload fetching
    }

    /// Wire access, abstracted. Every closure returns what the peer *served* (nil/empty on
    /// unreachable or refused) — the coordinator owns fallthrough across holders.
    public struct PeerTransport: Sendable {
        public let fetchHeads: @Sendable (_ peer: String, _ projectUUID: UUID?) async -> [HydrangeaHead]?
        public let fetchManifests:
            @Sendable (_ peer: String, _ projectUUID: UUID, _ ids: [String]) async -> [String: Data]
        public let fetchShards:
            @Sendable (_ peer: String, _ projectUUID: UUID, _ ids: [String]) async -> [String: Data]
        public let transportClass: @Sendable (_ peer: String) async -> TransportClass
        /// The full retained-root list of a bounded head, from the peer's
        /// `org.hydrangea.retention.roots` view (`PeerClient.fetchHydrangeaRetainedRoots`), given
        /// the list this member already holds for the lane. The coordinator validates whatever
        /// comes back against the head's digest. The default serves nothing, so a transport that
        /// cannot page leaves a bounded head partial.
        public let fetchRetainedRoots:
            @Sendable (_ peer: String, _ head: HydrangeaHead, _ known: [HydrangeaRetainedRestoreRoot])
                async -> [HydrangeaRetainedRestoreRoot]?

        public init(
            fetchHeads: @escaping @Sendable (String, UUID?) async -> [HydrangeaHead]?,
            fetchManifests: @escaping @Sendable (String, UUID, [String]) async -> [String: Data],
            fetchShards: @escaping @Sendable (String, UUID, [String]) async -> [String: Data],
            transportClass: @escaping @Sendable (String) async -> TransportClass = { _ in .direct },
            fetchRetainedRoots: @escaping @Sendable (
                String, HydrangeaHead, [HydrangeaRetainedRestoreRoot]
            ) async -> [HydrangeaRetainedRestoreRoot]? = { _, _, _ in nil }
        ) {
            self.fetchHeads = fetchHeads
            self.fetchManifests = fetchManifests
            self.fetchShards = fetchShards
            self.transportClass = transportClass
            self.fetchRetainedRoots = fetchRetainedRoots
        }
    }

    /// D5: the relay carries a chain advance only when the manifest's total shard bytes fit
    /// under this; larger payloads defer until a direct path exists (§8.4).
    public static let defaultRelayPayloadLimit: UInt64 = 4 * 1024 * 1024
    public static let peerHeadObservationTTL: TimeInterval = 180
    /// How long one holder-confirmation fetch may take before the peer counts as unknown (§7.3.1).
    ///
    /// A connected-but-silent peer is the case this exists for: the fetch is awaited, the peer
    /// never answers, and the whole eviction pass parks there — with the project's heads already
    /// retracted behind the serving gate. Unbounded, that is an indefinite local outage produced by
    /// a peer that merely stopped talking. Timing out is not a false negative either: a peer that
    /// cannot answer within the deadline has not confirmed it holds anything.
    public static let defaultConfirmationDeadline: TimeInterval = 20

    private let store: HydrangeaShardStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    private let transport: PeerTransport
    private let maxConcurrentChains: Int
    private let relayPayloadLimit: UInt64
    private let holdDecision: HoldDecisionProvider
    private let capacityAdmission: CapacityAdmissionProvider
    private let ledgerWriter: @Sendable (UUID, HydrangeaHoldDecision, Date) async throws -> Void

    /// One in-flight sync per stored writer lane (reserve synchronously before any await).
    private var inFlight: Set<HydrangeaStoredHeadKey> = []
    private var activeCount = 0
    private struct PeerProjectObservation: Sendable {
        var heads: [HydrangeaStoredHeadKey: HydrangeaHead]
        var observedAt: Date
        var conflictedKeys: Set<HydrangeaStoredHeadKey>
    }

    private struct PeerObservation: Sendable {
        var projects: [UUID: PeerProjectObservation] = [:]
        var connected = true
    }

    /// Full project observations are replaceable state. Pushes monotonically merge into the
    /// relevant project, while a heads reply atomically removes every omitted stream.
    private var peerObservations: [String: PeerObservation] = [:]
    /// Chains whose payload exceeded the relay limit while only relay peers could serve them —
    /// surfaced as `reduced redundancy (awaiting direct link)` and retried on reconcile.
    private var deferredAwaitingDirect: Set<HydrangeaStoredHeadKey> = []
    private var verifiedOwnersByHead: [HydrangeaStoredHeadKey: VerifiedOwner] = [:]
    private var declinedNotAssigned: Set<HydrangeaStoredHeadKey> = []
    private var deferredForDiskCap: [HydrangeaStoredHeadKey: HydrangeaDiskCapDeferral] = [:]
    private struct DeferredBulkChain: Sendable {
        var target: HydrangeaHead
        var ownerDeviceID: String
    }

    /// Chains too large for the bounded steady-state planner, with the verified owner the hold
    /// decision was made against, so `backfillDeferredBulkChains` can re-decide without re-walking.
    private var deferredBulk: [HydrangeaStoredHeadKey: DeferredBulkChain] = [:]
    /// Per-project back-off for bulk back-fill that failed or left a chain behind, so a holder
    /// that cannot serve the closure is not re-walked on every reconcile tick.
    private var bulkBackfillBackoff: [UUID: (failures: Int, retryAt: Date)] = [:]
    /// Chains that are ahead of us but whose project key this member does not hold yet. Mirroring
    /// needs the key to walk the chain; these are re-offered once the key arrives.
    private var deferredKeyMissing: Set<HydrangeaStoredHeadKey> = []
    /// Chains that arrived while every slot was busy or their lane was already in flight. The
    /// newest target per lane wins; whichever sync frees a slot drains the queue.
    private var queuedChains: [HydrangeaStoredHeadKey: QueuedChain] = [:]
    private struct QueuedChain: Sendable {
        var target: HydrangeaHead
        var holders: [String]
    }
    /// Chains whose payload landed but whose holding-ledger write failed. The head is deliberately
    /// *not* advanced for these, so the next reconcile sees the chain as still behind and retries
    /// the whole admit → write → advance sequence.
    private var deferredLedgerWrite: Set<HydrangeaStoredHeadKey> = []

    public init(
        store: HydrangeaShardStore, keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        transport: PeerTransport, maxConcurrentChains: Int = 3,
        relayPayloadLimit: UInt64 = HydrangeaSyncCoordinator.defaultRelayPayloadLimit,
        holdDecision: @escaping HoldDecisionProvider = { _, _ in .pinned },
        capacityAdmission: @escaping CapacityAdmissionProvider = { _ in .admitted(nil) },
        ledgerWriter: @escaping @Sendable (UUID, HydrangeaHoldDecision, Date) async throws -> Void =
            { _, _, _ in }
    ) {
        self.store = store
        self.keyProvider = keyProvider
        self.transport = transport
        self.maxConcurrentChains = maxConcurrentChains
        self.relayPayloadLimit = relayPayloadLimit
        self.holdDecision = holdDecision
        self.capacityAdmission = capacityAdmission
        self.ledgerWriter = ledgerWriter
    }

    // MARK: - Entry points

    /// A peer pushed `hydrangeaHeadAdvanced` (§8.2 step 1) — or its head arrived via gossip.
    /// `candidates` are the other reachable peers to fall through to (owner-first ordering is
    /// the caller's, as with transcript sync).
    public func observeHeadAdvanced(
        _ head: HydrangeaHead, from peer: String, candidates: [String] = []
    ) async {
        recordPeerHead(head, peer: peer)
        await syncChainIfNeeded(to: head, holders: [peer] + candidates.filter { $0 != peer })
    }

    /// On (re)connect or a reconcile tick: exchange full head state with `peers` (heads are
    /// state, not events — missed pushes are irrelevant, §8.2 step 4) and catch up every
    /// chain that is ahead of ours. Also retries relay-deferred chains.
    public func reconcile(projectUUID: UUID?, peers: [String]) async {
        for peer in peers {
            guard let heads = await transport.fetchHeads(peer, projectUUID) else { continue }
            let observedAt = Date()
            if let projectUUID {
                replacePeerProjectHeads(
                    heads, peer: peer, projectUUID: projectUUID, observedAt: observedAt)
            } else {
                replaceAllPeerHeads(heads, peer: peer, observedAt: observedAt)
            }
            for head in heads {
                let storedKey = HydrangeaStoredHeadKey(head: head)
                guard peerObservations[peer]?.projects[head.key.projectUUID]?
                    .conflictedKeys.contains(storedKey) != true
                else { continue }
                await syncChainIfNeeded(to: head, holders: [peer] + peers.filter { $0 != peer })
            }
        }
    }

    /// Re-offer every head retained from connected peers' last full reports, without a network
    /// round trip. Heads are state (§8.2), so the answer to "what should I hold now?" after a
    /// policy, budget, roster or key change is already here: chains declined as not-assigned,
    /// deferred for disk cap or awaiting a key simply run through admission again. Without this,
    /// flipping a member to All Copies waited for the next periodic reconcile to take effect.
    public func reofferObservedHeads() async {
        let connected = connectedPeers()
        for peer in connected {
            guard let observation = peerObservations[peer], observation.connected else { continue }
            let holders = [peer] + connected.filter { $0 != peer }
            for project in observation.projects.values {
                for (storedKey, head) in project.heads.sorted(by: {
                    Self.storedHeadKeyLessThan($0.key, $1.key)
                }) where !project.conflictedKeys.contains(storedKey) {
                    guard !Task.isCancelled else { return }
                    await syncChainIfNeeded(to: head, holders: holders)
                }
            }
        }
    }

    /// Pull the chains the steady-state planner deferred as bulk, on the members that must hold
    /// the whole project anyway: its owner and pinned (All Copies) members. Back-fill walks with
    /// the larger manifest bound and does not pass capacity admission, which is right for exactly
    /// those two — owner bytes and an All Copies member are uncapped — and wrong for an Optimized
    /// replica, whose bulk chains stay deferred for an explicit Fetch Copies.
    ///
    /// A project whose pass fails, or leaves a deferred lane behind, backs off exponentially so
    /// a holder that cannot serve the closure is not re-walked on every reconcile. Returns the
    /// projects this pass brought current.
    @discardableResult
    public func backfillDeferredBulkChains(
        candidates: [String], now: Date = Date()
    ) async -> [UUID] {
        guard !deferredBulk.isEmpty, !candidates.isEmpty else { return [] }
        var eligible: [UUID: HydrangeaHoldDecision] = [:]
        for (storedKey, chain) in deferredBulk.sorted(by: {
            Self.storedHeadKeyLessThan($0.key, $1.key)
        }) {
            let projectUUID = storedKey.streamKey.projectUUID
            switch await holdDecision(projectUUID, chain.ownerDeviceID) {
            case .notAssigned:
                deferredBulk.removeValue(forKey: storedKey)
                declinedNotAssigned.insert(storedKey)
            case .owner:
                eligible[projectUUID] = .owner
            case .pinned:
                if eligible[projectUUID] == nil { eligible[projectUUID] = .pinned }
            case .replica, .unknown:
                continue
            }
        }

        // A project this member evicted on purpose comes back only through an explicit Fetch
        // Copies or the producer's evicted guard; re-pulling it here would undo the eviction that
        // freed the space. An unreadable eviction history fails closed the same way.
        guard let evicted = await store.locallyEvictedProjects() else { return [] }
        var current: [UUID] = []
        for (projectUUID, decision) in eligible.sorted(by: {
            $0.key.uuidString < $1.key.uuidString
        }) where !evicted.contains(projectUUID) {
            guard !Task.isCancelled else { break }
            if let backoff = bulkBackfillBackoff[projectUUID], backoff.retryAt > now { continue }
            var completed = false
            do {
                // Same order as a steady-state chain: the ledger write is what makes these bytes
                // counted bytes, so it precedes the heads the back-fill advances.
                try await ledgerWriter(projectUUID, decision, now)
                switch try await ensureProjectCurrent(
                    projectUUID: projectUUID, candidates: candidates, progress: { _ in })
                {
                case .ready, .nothingToRestore: completed = true
                case .needsDirectLink: completed = false
                }
            } catch {}
            let localHeads = await store.writerHeads(projectUUID: projectUUID)
            for (storedKey, chain) in deferredBulk
            where storedKey.streamKey.projectUUID == projectUUID {
                if let local = localHeads[storedKey], !Self.headIsBehind(local, chain.target) {
                    deferredBulk.removeValue(forKey: storedKey)
                }
            }
            let behind = deferredBulk.keys.contains { $0.streamKey.projectUUID == projectUUID }
            if completed && !behind {
                bulkBackfillBackoff.removeValue(forKey: projectUUID)
                current.append(projectUUID)
            } else {
                let failures = (bulkBackfillBackoff[projectUUID]?.failures ?? 0) + 1
                let delay = min(
                    Self.bulkBackfillBaseBackoff * pow(2, Double(min(failures - 1, 16))),
                    Self.bulkBackfillMaxBackoff)
                bulkBackfillBackoff[projectUUID] = (failures, now.addingTimeInterval(delay))
            }
        }
        return current
    }

    static let bulkBackfillBaseBackoff: TimeInterval = 60
    static let bulkBackfillMaxBackoff: TimeInterval = 3_600

    /// Atomically replace one peer's full head snapshot for a project. Omitted streams are
    /// removed. An equal-position manifest rewrite is kept as a conflict until the next clean
    /// full reply, so equivocation cannot become holder evidence merely by winning dictionary
    /// insertion order.
    public func replacePeerProjectHeads(
        _ heads: [HydrangeaHead], peer: String, projectUUID: UUID, observedAt: Date
    ) {
        replacePeerProjectHeadsImpl(
            heads, peer: peer, projectUUID: projectUUID, observedAt: observedAt)
    }

    /// Connectivity is decision-edge state, separate from the retained observation. Marking a
    /// peer offline keeps its last report for diagnostics but removes it from durability and
    /// holder confirmation immediately.
    public func markPeerDisconnected(_ peer: String) {
        peerObservations[peer, default: PeerObservation()].connected = false
    }

    public func markPeerConnected(_ peer: String) {
        peerObservations[peer, default: PeerObservation()].connected = true
    }

    /// Peers currently marked connected, sorted — the holder candidates for a refresh that runs
    /// outside a reconcile pass.
    public func connectedPeers() -> [String] {
        peerObservations.filter { $0.value.connected }.keys.sorted()
    }

    /// Fetches fresh, project-scoped head state at the eviction decision edge. The caller must
    /// re-check connectivity immediately before acting on the returned set.
    public func confirmedHolders(
        projectUUID: UUID, heads: [HydrangeaStreamKey: HydrangeaHead],
        among candidates: Set<String>,
        deadline: TimeInterval = HydrangeaSyncCoordinator.defaultConfirmationDeadline
    ) async -> Set<String> {
        guard !heads.isEmpty else { return [] }
        var writerHeads: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        for (streamKey, head) in heads {
            let storedKey = HydrangeaStoredHeadKey(head: head)
            guard streamKey == head.key, streamKey.projectUUID == projectUUID,
                writerHeads[storedKey] == nil
            else { return [] }
            writerHeads[storedKey] = head
        }
        let byLane = await confirmedHoldersByLane(
            projectUUID: projectUUID, heads: writerHeads, among: candidates, deadline: deadline)
        return candidates.filter { peer in
            writerHeads.keys.allSatisfy { byLane[$0]?.contains(peer) == true }
        }
    }

    /// Fresh holder confirmation for each independent writer lane. A peer may confirm some lanes
    /// without confirming all of them; callers that need whole-project safety must test every map
    /// entry independently.
    public func confirmedHoldersByLane(
        projectUUID: UUID, heads: [HydrangeaStoredHeadKey: HydrangeaHead],
        among candidates: Set<String>,
        deadline: TimeInterval = 3
    ) async -> [HydrangeaStoredHeadKey: Set<String>] {
        guard !heads.isEmpty,
            heads.allSatisfy({ storedKey, head in
                storedKey.streamKey.projectUUID == projectUUID
                    && storedKey == HydrangeaStoredHeadKey(head: head)
            })
        else { return [:] }

        var confirmed = Dictionary(
            uniqueKeysWithValues: heads.keys.map { ($0, Set<String>()) })
        for peer in candidates.sorted() {
            guard !Task.isCancelled,
                let reply = await fetchHeadsWithin(
                    deadline, peer: peer, projectUUID: projectUUID)
            else { continue }
            replacePeerProjectHeads(
                reply, peer: peer, projectUUID: projectUUID, observedAt: Date())
            guard let observation = peerObservations[peer], observation.connected,
                let project = observation.projects[projectUUID]
            else { continue }
            for (storedKey, expected) in heads {
                guard !project.conflictedKeys.contains(storedKey),
                    let reported = project.heads[storedKey],
                    Self.headIsAtOrPast(reported, expected)
                else { continue }
                confirmed[storedKey, default: []].insert(peer)
            }
        }
        return confirmed
    }

    private enum BoundedHeadsFetch: Sendable {
        case reply([HydrangeaHead]?)
        case timedOut
    }

    /// One holder-confirmation fetch, raced against `deadline`. The loser is cancelled — peer
    /// fetches are cancellation-aware, so a timeout tears the request down rather than leaving it
    /// running behind the pass. A peer that misses the deadline is *unknown*, which is to say not
    /// a holder: silence never counts toward the confirmation threshold.
    private func fetchHeadsWithin(
        _ deadline: TimeInterval, peer: String, projectUUID: UUID
    ) async -> [HydrangeaHead]? {
        guard deadline > 0 else { return await transport.fetchHeads(peer, projectUUID) }
        let transport = self.transport
        return await withTaskGroup(of: BoundedHeadsFetch.self, returning: [HydrangeaHead]?.self) {
            group in
            group.addTask { .reply(await transport.fetchHeads(peer, projectUUID)) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            switch first {
            case .reply(let heads): return heads
            case .timedOut: return nil
            }
        }
    }

    /// Fetch and verify everything needed to restore one session, adopting the current project
    /// heads only after the complete closure is locally servable. The returned manifest id is a
    /// locator for `HydrangeaRestore`; this method deliberately does not materialize a worktree.
    public func prepareRestore(
        projectUUID: UUID, sessionID: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        guard keyProvider(projectUUID) != nil else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        return try await store.withProjectActivity(project: projectUUID) { [self] in
            try await prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: sessionID, manifestID: manifestID,
                candidates: candidates, progress: progress)
        }
    }

    /// Bring every stream in a project's live head snapshot current. This is the shared back-fill
    /// path for “Fetch Copies” and the producer's locally-evicted guard.
    public func ensureProjectCurrent(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        guard keyProvider(projectUUID) != nil else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        return try await store.withProjectActivity(project: projectUUID) { [self] in
            try await ensureProjectCurrentWithActivity(
                projectUUID: projectUUID, candidates: candidates, progress: progress)
        }
    }

    // MARK: - Durability accounting (§5.3)

    /// How durable one of OUR heads is: which replica-set members have gossiped a head at or
    /// past it (an honest claim — they hold everything reachable). Mesh-durable when
    /// `count >= min(2, |replicaSet|)`, degrading per the D3 table, never blocking anything.
    public func durability(
        of head: HydrangeaHead, replicaSet: Set<String>
    ) -> HydrangeaDurabilityStatus {
        let storedKey = HydrangeaStoredHeadKey(head: head)
        if deferredForDiskCap[storedKey] != nil {
            return .notProtected(reason: "disk cap")
        }
        guard !replicaSet.isEmpty else {
            return .notProtected(reason: "no eligible replica members")
        }
        let now = Date()
        let ackCount = replicaSet.filter { member in
            guard let peer = peerObservations[member], peer.connected,
                let project = peer.projects[head.key.projectUUID],
                now.timeIntervalSince(project.observedAt) <= Self.peerHeadObservationTTL,
                !project.conflictedKeys.contains(storedKey),
                let peerHead = project.heads[storedKey]
            else { return false }
            return Self.headIsAtOrPast(peerHead, head)
        }.count
        if deferredAwaitingDirect.contains(storedKey) && ackCount < 2 {
            return .reducedRedundancy(reason: "awaiting direct link")
        }
        if ackCount >= min(2, replicaSet.count) {
            return .protected(holders: ackCount + 1)  // + the owner itself
        }
        if ackCount == 1 { return .reducedRedundancy(reason: "one replica holds it") }
        return .notProtected(reason: "no replica holds it yet")
    }

    /// Chains currently deferred because only relay-class peers can serve an over-limit
    /// payload — for the durability chip.
    public func chainsAwaitingDirectLink() -> Set<HydrangeaStoredHeadKey> { deferredAwaitingDirect }

    /// Placement declines are expected policy outcomes. The caller re-offers observed targets
    /// through ``reofferObservedHeads()`` after any roster or policy change.
    public func chainsDeclinedNotAssigned() -> Set<HydrangeaStoredHeadKey> { declinedNotAssigned }

    /// Capacity failures remain retryable. Budget and storage changes make the caller re-offer
    /// the retained peer-head state through ``reofferObservedHeads()``.
    public func chainsAwaitingDiskBudget() -> [HydrangeaStoredHeadKey: HydrangeaDiskCapDeferral] {
        deferredForDiskCap
    }

    /// Chains too large for the bounded steady-state planner. Owner and pinned members pull them
    /// through ``backfillDeferredBulkChains(candidates:now:)``; replicas wait for explicit back-fill.
    public func chainsDeferredBulk() -> Set<HydrangeaStoredHeadKey> { Set(deferredBulk.keys) }

    /// Chains ahead of us whose project key has not arrived. Re-offered when it does.
    public func chainsAwaitingProjectKey() -> Set<HydrangeaStoredHeadKey> { deferredKeyMissing }

    /// Chains waiting for a free sync slot (or for their lane's in-flight sync to finish).
    public func chainsQueued() -> Set<HydrangeaStoredHeadKey> { Set(queuedChains.keys) }

    /// Chains whose holding-ledger write failed after the payload landed. The head was not
    /// advanced, so the ordinary reconcile pass retries them like any other chain that is behind.
    public func chainsDeferredLedgerWrite() -> Set<HydrangeaStoredHeadKey> { deferredLedgerWrite }

    /// What gossip says each peer holds (§8.2: heads are *state*) — the same input `durability`
    /// scores, exposed read-only for the Hydrangea Viewer's per-member rows. A peer absent here has
    /// simply never gossiped to us; that is "nothing reported", not "holds nothing".
    public func peerHeadState() -> [String: [HydrangeaStreamKey: HydrangeaHead]] {
        peerWriterHeadState().reduce(into: [:]) { result, entry in
            let projected = Self.compatibilityProjection(entry.value)
            if !projected.isEmpty { result[entry.key] = projected }
        }
    }

    /// Full writer-discriminated peer inventory. Unlike ``peerHeadState()``, this never projects
    /// several concurrent project-content lanes onto one arbitrary bare stream key.
    public func peerWriterHeadState() -> [String: [HydrangeaStoredHeadKey: HydrangeaHead]] {
        let now = Date()
        return peerObservations.reduce(into: [:]) { result, entry in
            let heads = entry.value.projects.values
                .filter {
                    now.timeIntervalSince($0.observedAt) <= Self.peerHeadObservationTTL
                }
                .reduce(into: [HydrangeaStoredHeadKey: HydrangeaHead]()) { partial, project in
                    partial.merge(project.heads) { _, new in new }
                }
            if !heads.isEmpty { result[entry.key] = heads }
        }
    }

    private static func compatibilityProjection(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) -> [HydrangeaStreamKey: HydrangeaHead] {
        var grouped: [HydrangeaStreamKey: [HydrangeaHead]] = [:]
        for (storedKey, head) in heads
        where storedKey == HydrangeaStoredHeadKey(head: head) {
            grouped[storedKey.streamKey, default: []].append(head)
        }
        return grouped.reduce(into: [:]) { result, entry in
            if entry.value.count == 1 { result[entry.key] = entry.value[0] }
        }
    }

    // MARK: - Retained roots (§10)

    /// Why a head that declares retained restore roots was **not** adopted. Every case leaves this
    /// member on its previous head, which it can still serve in full — the §5.3 honest-head rule
    /// applies to a head's retention claim exactly as it applies to its chain.
    public enum RetainedRootBlock: Sendable, Equatable {
        /// A declared root's manifest closure could not be completed from any holder.
        case rootUnavailable(String)
        /// The closure landed, but a shard it names did not.
        case rootShardsUnavailable(String)
        /// §8.4: the root's payload exceeds the relay limit and only relay peers can serve it.
        /// Retried on the next reconcile, like any deferred chain.
        case rootAwaitingDirectLink(String)
        /// The head declared a root we cannot even address — an empty id, or the same id twice.
        /// Unfetchable by construction, and treated as such rather than skipped.
        case malformedRoot(String)
        /// The head carries only the newest `held` of its `count` roots, and neither this member's
        /// own list nor any holder's roots view completed it. Never adopted partial: a stored head
        /// would re-advertise a count this member cannot serve.
        case rootsIncomplete(count: Int, held: Int)
    }

    private var retainedRootBlockReasons: [HydrangeaStoredHeadKey: RetainedRootBlock] = [:]

    /// Streams whose incoming head carried a retention claim this member could not make good on,
    /// and so did not adopt. Read-only and visible on purpose: "we are behind because a retained
    /// root is missing" is a different operational fact from "we are behind", and silently
    /// looking stale is how a lost retained segment stays unnoticed until someone needs it.
    /// A key clears the moment a later pass adopts that stream's head.
    public func retainedRootBlocks() -> [HydrangeaStoredHeadKey: RetainedRootBlock] {
        retainedRootBlockReasons
    }

    // MARK: - Chain sync

    private func recordPeerHead(_ head: HydrangeaHead, peer: String) {
        let storedKey = HydrangeaStoredHeadKey(head: head)
        var peerObservation = peerObservations[peer] ?? PeerObservation()
        var project = peerObservation.projects[head.key.projectUUID]
            ?? PeerProjectObservation(heads: [:], observedAt: Date(), conflictedKeys: [])
        let current = project.heads[storedKey]
        let advances = current.map {
            head.ownerGeneration > $0.ownerGeneration
                || (head.ownerGeneration == $0.ownerGeneration && head.snapshotSeq > $0.snapshotSeq)
        } ?? true
        if let current, Self.samePosition(current, head), current.manifestID != head.manifestID {
            project.conflictedKeys.insert(storedKey)
        } else if advances {
            project.heads[storedKey] = head
        }
        project.observedAt = Date()
        peerObservation.projects[head.key.projectUUID] = project
        peerObservations[peer] = peerObservation
    }

    private func replacePeerProjectHeadsImpl(
        _ heads: [HydrangeaHead], peer: String, projectUUID: UUID, observedAt: Date
    ) {
        var peerObservation = peerObservations[peer] ?? PeerObservation()
        let previous = peerObservation.projects[projectUUID]
        var replacement: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        var conflicts = Set<HydrangeaStoredHeadKey>()
        for head in heads where head.key.projectUUID == projectUUID {
            let storedKey = HydrangeaStoredHeadKey(head: head)
            if replacement[storedKey] != nil {
                conflicts.insert(storedKey)
                continue
            }
            if let old = previous?.heads[storedKey], Self.samePosition(old, head),
                old.manifestID != head.manifestID
            {
                conflicts.insert(storedKey)
            }
            replacement[storedKey] = head
        }
        peerObservation.projects[projectUUID] = PeerProjectObservation(
            heads: replacement, observedAt: observedAt, conflictedKeys: conflicts)
        peerObservations[peer] = peerObservation
    }

    private func replaceAllPeerHeads(_ heads: [HydrangeaHead], peer: String, observedAt: Date) {
        let projectUUIDs = Set(heads.map { $0.key.projectUUID })
            .union(peerObservations[peer]?.projects.keys ?? Dictionary<UUID, PeerProjectObservation>().keys)
        for projectUUID in projectUUIDs {
            replacePeerProjectHeadsImpl(
                heads.filter { $0.key.projectUUID == projectUUID }, peer: peer,
                projectUUID: projectUUID, observedAt: observedAt)
        }
    }

    private static func samePosition(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        HydrangeaStoredHeadKey(head: lhs) == HydrangeaStoredHeadKey(head: rhs)
            && lhs.ownerGeneration == rhs.ownerGeneration
            && lhs.snapshotSeq == rhs.snapshotSeq
    }

    /// Exact custody identity deliberately ignores `keyMissing`: a keyless peer can still hold
    /// and serve the exact encrypted closure.
    ///
    /// Retention compares by claim (`HydrangeaRetentionRoots.equivalent`): a host sends its full
    /// list bounded to the newest tail plus the full count and digest, so that head and the full
    /// one are the same head. A tail with no count — what an older build that received a bounded
    /// head stores and re-advertises — matches nothing longer, so such a peer holds only its tail.
    private static func sameHeadIdentity(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        samePosition(lhs, rhs) && lhs.manifestID == rhs.manifestID
            && normalizedKeyGeneration(lhs.keyGeneration) == normalizedKeyGeneration(rhs.keyGeneration)
            && HydrangeaRetentionRoots.equivalent(lhs.retention, rhs.retention)
    }

    private static func headIsAtOrPast(_ candidate: HydrangeaHead, _ expected: HydrangeaHead) -> Bool {
        guard HydrangeaStoredHeadKey(head: candidate) == HydrangeaStoredHeadKey(head: expected),
            normalizedKeyGeneration(candidate.keyGeneration)
                == normalizedKeyGeneration(expected.keyGeneration)
        else { return false }
        // Retention equality is part of a head's *identity*, not of the ordering between two
        // different heads. Requiring it up here made the strictly-past branch unreachable in
        // practice — a peer that has moved on advertises its own assertion, never the displaced
        // head's — so "at or past" collapsed back into "exactly this head". The equal-position
        // branch below still compares retention, which is where it means something.
        if samePosition(candidate, expected) { return sameHeadIdentity(candidate, expected) }
        return (candidate.ownerGeneration, candidate.snapshotSeq)
            > (expected.ownerGeneration, expected.snapshotSeq)
    }

    private func syncChainIfNeeded(to target: HydrangeaHead, holders: [String]) async {
        guard await chainNeedsSync(target) else { return }
        enqueueChain(target, holders: holders)
        await drainQueuedChains()
    }

    /// Whether `target` is the head `local` already holds at the same position, in full where
    /// `local` holds only the 64-root no-count tail of its list: a member that adopted an older
    /// build's re-advertised tail at the owner's position. The position is not behind, but the
    /// head is not complete, so the full list is worth fetching and the store accepts it as a
    /// replacement (`HydrangeaShardStore.applyAdvance`). A partial `target` is never one: it is
    /// completed before it is adopted.
    private static func retentionUpgrades(_ local: HydrangeaHead, to target: HydrangeaHead) -> Bool {
        guard samePosition(local, target), local.manifestID == target.manifestID,
            normalizedKeyGeneration(local.keyGeneration)
                == normalizedKeyGeneration(target.keyGeneration),
            let localRetention = local.retention, let targetRetention = target.retention,
            !HydrangeaRetentionRoots.isPartial(target)
        else { return false }
        return HydrangeaRetentionRoots.isTail(localRetention, of: targetRetention)
    }

    /// Whether `target` is worth a chain sync right now. Records a missing project key rather
    /// than dropping the chain on the floor.
    private func chainNeedsSync(_ target: HydrangeaHead) async -> Bool {
        let storedKey = HydrangeaStoredHeadKey(head: target)
        let streamKey = storedKey.streamKey
        // §10 fencing at the door: a target at or below our head is nothing to do; a
        // stale-generation target must never advance us.
        if let local = await store.writerHeads(projectUUID: streamKey.projectUUID)[storedKey],
            !Self.headIsBehind(local, target), !Self.retentionUpgrades(local, to: target)
        {
            deferredKeyMissing.remove(storedKey)
            return false
        }
        // Mirroring requires the project key: chain walking decrypts manifests to find
        // parents (§8.2 step 2). A keyless member reports `keyMissing` via gossip instead, and
        // keeps the lane here so the key's arrival can re-offer it.
        guard keyProvider(streamKey.projectUUID) != nil else {
            deferredKeyMissing.insert(storedKey)
            return false
        }
        deferredKeyMissing.remove(storedKey)
        return true
    }

    /// One pending target per lane: a newer head replaces an older one, and the holders of both
    /// stay candidates.
    private func enqueueChain(_ target: HydrangeaHead, holders: [String]) {
        let storedKey = HydrangeaStoredHeadKey(head: target)
        guard var queued = queuedChains[storedKey] else {
            queuedChains[storedKey] = QueuedChain(target: target, holders: holders)
            return
        }
        if Self.headIsBehind(queued.target, target) {
            queued.target = target
            queued.holders = holders + queued.holders.filter { !holders.contains($0) }
        } else {
            queued.holders += holders.filter { !queued.holders.contains($0) }
        }
        queuedChains[storedKey] = queued
    }

    /// Claim a slot if one is free and run queued chains until none is runnable. A chain whose
    /// lane is in flight stays queued; the sync holding that lane picks it up when it finishes,
    /// because releasing the lane and taking the next chain happen with no suspension between.
    /// Previously a chain arriving at a full coordinator was silently dropped until the next
    /// periodic reconcile happened to offer it again.
    private func drainQueuedChains() async {
        guard activeCount < maxConcurrentChains else { return }
        activeCount += 1
        defer { activeCount -= 1 }
        while !Task.isCancelled, let chain = takeRunnableChain() {
            let storedKey = HydrangeaStoredHeadKey(head: chain.target)
            var runnable = await chainNeedsSync(chain.target)
            // The boundary between two chain syncs: no lease of ours is open and none is taken
            // until a wanted GC pass has had its window. Nothing in flight is ever interrupted.
            if runnable,
                await yieldToGarbageCollection(project: chain.target.key.projectUUID)
            {
                // The window held this lane for as long as a pass takes; the head may have moved.
                runnable = false
                if !Task.isCancelled { runnable = await chainNeedsSync(chain.target) }
            }
            if runnable {
                await runChainSync(target: chain.target, holders: chain.holders)
            }
            inFlight.remove(storedKey)
        }
    }

    /// How long a chain sync waits at the boundary for a wanted GC pass before it goes ahead
    /// regardless. A pass over the largest project (278,967 manifests on the 1034 host) warms for
    /// about 30 s, and the producer may be mid-pass over another project first; five minutes covers
    /// both several times over, and a sync is never held longer than this by GC — except while
    /// the pass waits at its tail's door (1040), which the window does not cut short: that wait
    /// is bounded on its own (`HydrangeaShardStore.defaultGCTailLeaseWait`, 90 s), and the gap
    /// it waits for is the one this window holds open.
    static let defaultGCWindowMaxWait: Duration = .seconds(5 * 60)
    /// After a window that ended without a pass getting through (a lease some other caller took
    /// in the gap, or a timeout), how long before the same project may stall a sync again. 15 min
    /// is the producer's busy-retry cap: a project GC cannot reach costs the syncs one wait per
    /// retry interval at most, rather than one per boundary.
    static let defaultGCWindowCooldown: Duration = .seconds(15 * 60)

    private var gcWindowMaxWait = HydrangeaSyncCoordinator.defaultGCWindowMaxWait
    private var gcWindowCooldown = HydrangeaSyncCoordinator.defaultGCWindowCooldown
    /// The window open per project, shared by every chain that reaches its boundary meanwhile.
    private var gcWindows: [UUID: Task<HydrangeaShardStore.GCWindowResult, Never>] = [:]
    private var gcWindowCooldownUntil: [UUID: ContinuousClock.Instant] = [:]

    /// Test seam for the window's two bounds.
    func configureGCWindow(maxWait: Duration, cooldown: Duration) {
        gcWindowMaxWait = maxWait
        gcWindowCooldown = cooldown
    }

    /// Whether this call waited out a GC window. The first chain to reach its boundary while the
    /// store wants a pass opens the window; chains of the same project arriving meanwhile join it
    /// rather than take a lease under it. A project the store does not want a pass over costs one
    /// actor hop and nothing else.
    private func yieldToGarbageCollection(project: UUID) async -> Bool {
        if let open = gcWindows[project] {
            _ = await awaitGCWindow(open)
            return true
        }
        guard await store.gcWindowWanted(project: project) else { return false }
        // Another chain may have opened the window while this one asked.
        if let open = gcWindows[project] {
            _ = await awaitGCWindow(open)
            return true
        }
        if let until = gcWindowCooldownUntil[project] {
            // A pass already waiting at its tail's door (1040) is not a fresh stall: its wait is
            // bounded on its own, and this boundary is the gap it is waiting for.
            if ContinuousClock.now < until, await !self.store.gcTailWaiting(project: project) {
                return false
            }
            gcWindowCooldownUntil[project] = nil
        }
        // The cooldown check may have suspended: another chain may have opened the window.
        if let open = gcWindows[project] {
            _ = await awaitGCWindow(open)
            return true
        }
        let store = self.store
        let maxWait = gcWindowMaxWait
        let window = Task { await store.runGCWindow(project: project, maxWait: maxWait) }
        gcWindows[project] = window
        let result = await awaitGCWindow(window)
        if gcWindows[project] == window {
            gcWindows[project] = nil
            if !result.passRan && result.ended != .cancelled {
                gcWindowCooldownUntil[project] = ContinuousClock.now + gcWindowCooldown
            }
        }
        return true
    }

    private func awaitGCWindow(
        _ window: Task<HydrangeaShardStore.GCWindowResult, Never>
    ) async -> HydrangeaShardStore.GCWindowResult {
        await withTaskCancellationHandler {
            await window.value
        } onCancel: {
            window.cancel()
        }
    }

    private func takeRunnableChain() -> QueuedChain? {
        guard let storedKey = queuedChains.keys
            .filter({ !inFlight.contains($0) })
            .min(by: Self.storedHeadKeyLessThan),
            let chain = queuedChains.removeValue(forKey: storedKey)
        else { return nil }
        inFlight.insert(storedKey)
        return chain
    }

    private func runChainSync(target: HydrangeaHead, holders: [String]) async {
        await store.withProjectActivity(project: target.key.projectUUID) { [self] in
            await runChainSyncWithActivity(target: target, holders: holders)
        }
    }

    private func runChainSyncWithActivity(target advertisedTarget: HydrangeaHead, holders: [String]) async {
        let projectUUID = advertisedTarget.key.projectUUID
        guard let key = keyProvider(projectUUID) else { return }
        let crypto = HydrangeaCrypto(projectKey: key)
        // Tail, then stream: a bounded head names roots it does not list, and everything below
        // (the retained-root prefetch, then `advanceHead`'s ledger fold) reads the full list.
        guard let advertisedTarget = await retentionCompleted(advertisedTarget, holders: holders)
        else { return }

        guard let owner = await preflightOwner(
            target: advertisedTarget, crypto: crypto, holders: holders)
        else { return }
        let target = owner.target
        let storedKey = owner.storedKey
        let decision = await holdDecision(projectUUID, owner.ownerDeviceID)
        switch decision {
        case .notAssigned:
            // A decline supersedes whatever deferral an earlier assignment left behind: those
            // are retry queues for chains this member should hold, and it no longer should.
            declinedNotAssigned.insert(storedKey)
            deferredForDiskCap.removeValue(forKey: storedKey)
            deferredBulk.removeValue(forKey: storedKey)
            return
        case .unknown:
            return
        case .owner, .pinned, .replica:
            declinedNotAssigned.remove(storedKey)
        }

        let preflight = await preflightSegment(
            from: target, projectUUID: projectUUID, crypto: crypto, holders: holders,
            ownerDeviceID: owner.ownerDeviceID, keyGeneration: owner.keyGeneration,
            targetSeed: owner.targetSeed)
        let segment: [SteadyManifestEntry]
        switch preflight {
        case .ready(let entries):
            segment = entries
            deferredBulk.removeValue(forKey: storedKey)
        case .deferredBulk:
            deferredBulk[storedKey] = DeferredBulkChain(
                target: target, ownerDeviceID: owner.ownerDeviceID)
            return
        case .unavailable:
            return
        }
        let plan = await incomingPlan(
            target: target, ownerDeviceID: owner.ownerDeviceID, segment: segment)
        let prefetchedShards: [String: Data]
        switch await relayPreflight(
            segment: segment, missingShardIDs: plan.shardIDs,
            projectUUID: projectUUID, holders: holders)
        {
        case .deferred:
            deferredAwaitingDirect.insert(storedKey)
            return
        case .ready(let blobs):
            prefetchedShards = blobs
        }

        let reservation: HydrangeaBudgetReservation?
        if decision == .owner {
            // Our own project's chain is not a mirroring choice: the Optimized cap governs how
            // much of *other* devices' data we hold, and owner bytes do not count against it.
            // Admitting it through the capacity gate deferred a user's own sessions from syncing
            // to their own machine whenever the cap was full of mirrored replicas.
            reservation = nil
            deferredForDiskCap.removeValue(forKey: storedKey)
        } else {
            switch await capacityAdmission(plan) {
            case .admitted(let admitted):
                reservation = admitted
                deferredForDiskCap.removeValue(forKey: storedKey)
            case .deferredDiskCap(let requiredBytes, let availableBytes):
                deferredForDiskCap[storedKey] = HydrangeaDiskCapDeferral(
                    target: target, requiredBytes: requiredBytes, availableBytes: availableBytes,
                    observedAt: Date())
                return
            }
        }
        guard !Task.isCancelled else {
            if let reservation { await store.release(reservation) }
            return
        }

        // §10: a head that declares retained restore roots claims more than its own chain. Those
        // roots come **first** — every root's manifest closure, then every root's shards — because
        // adopting this head republishes the claim, and a member that gossips a retention it
        // cannot serve is exactly the dishonest head §5.3 forbids. A root we cannot complete
        // blocks the advance outright: we stay on our previous head, which we can still serve.
        if let retention = Self.prefetchRetention(target) {
            guard await syncRetainedRoots(
                retention, target: target, crypto: crypto, holders: holders,
                ownerDeviceID: owner.ownerDeviceID, keyGeneration: owner.keyGeneration)
            else {
                if let reservation { await store.release(reservation) }
                return
            }
        }
        retainedRootBlockReasons.removeValue(forKey: storedKey)

        guard await persistManifests(
            segment, manifestIDs: plan.manifestIDs, projectUUID: projectUUID)
        else {
            if let reservation { await store.release(reservation) }
            return
        }
        guard await persistPrefetchedShards(prefetchedShards, projectUUID: projectUUID) else {
            if let reservation { await store.release(reservation) }
            return
        }

        let decodedSegment = segment.map { (id: $0.id, manifest: $0.manifest) }
        switch await holdShards(of: decodedSegment, projectUUID: projectUUID, holders: holders) {
        case .deferred:
            deferredAwaitingDirect.insert(storedKey)
            if let reservation { await store.release(reservation) }
            return
        case .unavailable:
            if let reservation { await store.release(reservation) }
            return
        case .complete:
            deferredAwaitingDirect.remove(storedKey)
        }
        guard !Task.isCancelled else {
            if let reservation { await store.release(reservation) }
            return
        }
        // The ledger write gates the advance. It is what makes these bytes *counted* bytes: the
        // capacity allow-list only counts a project whose holding ledger is present and says
        // pinned/replica/unassigned. Advancing anyway on a failed write grew the store by a whole
        // chain that the cap could then never see — storage no accounting knew about. Deferring
        // instead leaves our head where it was, so the next reconcile finds the chain still behind
        // and repeats admit → write → advance.
        do {
            try await ledgerWriter(projectUUID, decision, Date())
            deferredLedgerWrite.remove(storedKey)
        } catch {
            deferredLedgerWrite.insert(storedKey)
            if let reservation { await store.release(reservation) }
            return
        }
        guard !Task.isCancelled else {
            if let reservation { await store.release(reservation) }
            return
        }
        // Plain `advanceHead` on purpose: it folds the head's retention into this member's own
        // ledger, so what we now promise to keep matches what we just made ourselves able to serve.
        do {
            try await store.advanceHead(target)
            if let reservation { await store.commit(reservation) }
        } catch HydrangeaStoreError.staleHead {
            // Another sync won the monotonic race while this one was fetching.
            if let reservation { await store.release(reservation) }
        } catch {
            // The push/reconcile entry points predate throwing results. Back-fill APIs below
            // propagate the same non-stale store failure to their caller.
            if let reservation { await store.release(reservation) }
        }
    }

    private static let steadyManifestCountLimit = 4_096
    private static let steadyManifestCiphertextLimit: UInt64 = 64 * 1024 * 1024
    private static let steadyBookkeepingAllowance: UInt64 = 4 * 1024

    private struct VerifiedOwner: Sendable {
        let advertisedHead: HydrangeaHead
        let ownerDeviceID: String
        let keyGeneration: UInt64
        let target: HydrangeaHead
        let storedKey: HydrangeaStoredHeadKey
    }

    private struct OwnerPreflight: Sendable {
        let ownerDeviceID: String
        let keyGeneration: UInt64
        let target: HydrangeaHead
        let storedKey: HydrangeaStoredHeadKey
        let targetSeed: (blob: Data, held: Bool)?
    }

    private struct SteadyManifestEntry: Sendable {
        let id: String
        let blob: Data
        let manifest: HydrangeaManifest
        let held: Bool
    }

    private enum SteadyPreflight {
        case ready([SteadyManifestEntry])
        case deferredBulk
        case unavailable
    }

    private func preflightOwner(
        target: HydrangeaHead, crypto: HydrangeaCrypto, holders: [String]
    ) async -> OwnerPreflight? {
        let advertisedKey = HydrangeaStoredHeadKey(head: target)
        if let cached = verifiedOwnersByHead[advertisedKey],
            Self.sameHeadIdentity(cached.advertisedHead, target)
        {
            return OwnerPreflight(
                ownerDeviceID: cached.ownerDeviceID, keyGeneration: cached.keyGeneration,
                target: cached.target, storedKey: cached.storedKey, targetSeed: nil)
        }
        let held = await store.manifestBlob(
            id: target.manifestID, projectUUID: target.key.projectUUID)
        let blob: Data
        let wasHeld: Bool
        if let held {
            blob = held
            wasHeld = true
        } else {
            guard let fetched = await fetchManifestBlob(
                id: target.manifestID, projectUUID: target.key.projectUUID, holders: holders)
            else { return nil }
            blob = fetched
            wasHeld = false
        }
        guard HydrangeaCrypto.blobID(blob) == target.manifestID,
            let manifest = try? HydrangeaManifest.open(blob, with: crypto),
            manifest.project.uuid == target.key.projectUUID,
            manifest.stream == target.key.stream,
            manifest.sessionID == target.key.sessionID,
            manifest.ownerGeneration == target.ownerGeneration,
            manifest.snapshotSeq == target.snapshotSeq,
            Self.normalizedKeyGeneration(manifest.keyGeneration)
                == Self.normalizedKeyGeneration(target.keyGeneration)
        else { return nil }
        if let writerDeviceID = advertisedKey.writerDeviceID {
            guard target.ownerDeviceID == writerDeviceID,
                manifest.ownerDeviceID == writerDeviceID
            else { return nil }
        } else if HydrangeaStoredHeadKey.isWriterDiscriminated(target.key) {
            // The lane of a writer-less project head is the one its *manifest* seals, whoever
            // relayed it. Requiring the sender to be that owner meant an old-build mirror could
            // never pass on another device's head: with the writer offline and only legacy
            // mirrors holding the data, back-fill simply halted. The sender is a holder, not an
            // authority — the encrypted manifest is the authority, and it cannot be forged
            // without the project key. Sender identity still gates what a member is willing to
            // *serve*, which is the serving projection's business, not this one's.
            guard !manifest.ownerDeviceID.isEmpty else { return nil }
        } else if let ownerDeviceID = target.ownerDeviceID {
            guard manifest.ownerDeviceID == ownerDeviceID else { return nil }
        }
        let resolvedTarget: HydrangeaHead
        if HydrangeaStoredHeadKey.isWriterDiscriminated(target.key)
            && advertisedKey.writerDeviceID == nil
        {
            resolvedTarget = HydrangeaHead(
                key: target.key, manifestID: target.manifestID,
                ownerGeneration: target.ownerGeneration, snapshotSeq: target.snapshotSeq,
                keyMissing: target.keyMissing, retention: target.retention,
                ownerDeviceID: manifest.ownerDeviceID, keyGeneration: manifest.keyGeneration)
        } else {
            resolvedTarget = target
        }
        let resolvedKey = HydrangeaStoredHeadKey(head: resolvedTarget)
        let verified = VerifiedOwner(
            advertisedHead: target,
            ownerDeviceID: manifest.ownerDeviceID,
            keyGeneration: Self.normalizedKeyGeneration(manifest.keyGeneration),
            target: resolvedTarget, storedKey: resolvedKey)
        verifiedOwnersByHead[advertisedKey] = verified
        return OwnerPreflight(
            ownerDeviceID: verified.ownerDeviceID, keyGeneration: verified.keyGeneration,
            target: resolvedTarget, storedKey: resolvedKey, targetSeed: (blob, wasHeld))
    }

    private func preflightSegment(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto,
        holders: [String], ownerDeviceID: String, keyGeneration: UInt64,
        targetSeed: (blob: Data, held: Bool)?
    ) async -> SteadyPreflight {
        var segment: [SteadyManifestEntry] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        var ciphertextBytes: UInt64 = 0
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let honestLocalHead = await store.writerHeads(projectUUID: projectUUID)[storedKey]
        while let id = cursor {
            guard !Task.isCancelled else { return .unavailable }
            guard segment.count < Self.steadyManifestCountLimit else {
                return .deferredBulk
            }
            guard seen.insert(id).inserted else { return .unavailable }
            let blob: Data
            let held: Bool
            if id == head.manifestID, let targetSeed {
                blob = targetSeed.blob
                held = targetSeed.held
            } else if let local = await store.manifestBlob(id: id, projectUUID: projectUUID) {
                blob = local
                held = true
            } else {
                guard let fetched = await fetchManifestBlob(
                    id: id, projectUUID: projectUUID, holders: holders),
                    HydrangeaCrypto.blobID(fetched) == id
                else { return .unavailable }
                blob = fetched
                held = false
            }
            let byteCount = UInt64(blob.count)
            let total = ciphertextBytes.addingReportingOverflow(byteCount)
            guard !total.overflow, total.partialValue <= Self.steadyManifestCiphertextLimit else {
                return .deferredBulk
            }
            ciphertextBytes = total.partialValue
            guard let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                manifest.project.uuid == projectUUID,
                HydrangeaStreamKey(
                    projectUUID: projectUUID, stream: manifest.stream,
                    sessionID: manifest.sessionID) == head.key,
                manifest.ownerDeviceID == ownerDeviceID,
                Self.normalizedKeyGeneration(manifest.keyGeneration) == keyGeneration,
                childPosition.map({
                    (manifest.ownerGeneration, manifest.snapshotSeq) < $0
                }) ?? (
                    manifest.ownerGeneration == head.ownerGeneration
                        && manifest.snapshotSeq == head.snapshotSeq
                )
            else { return .unavailable }
            segment.append(
                SteadyManifestEntry(id: id, blob: blob, manifest: manifest, held: held))
            if honestLocalHead?.manifestID == id { break }
            childPosition = (manifest.ownerGeneration, manifest.snapshotSeq)
            cursor = manifest.parentManifest
        }
        return .ready(segment)
    }

    private func incomingPlan(
        target: HydrangeaHead, ownerDeviceID: String, segment: [SteadyManifestEntry]
    ) async -> HydrangeaIncomingChainPlan {
        var manifestIDs = Set<String>()
        var shardIDs = Set<String>()
        var additionalBytes = Self.steadyBookkeepingAllowance
        for entry in segment {
            if !entry.held, manifestIDs.insert(entry.id).inserted {
                additionalBytes = Self.saturatingAdd(additionalBytes, UInt64(entry.blob.count))
            }
            for shard in entry.manifest.shards where !shardIDs.contains(shard.id) {
                if await store.shard(
                    id: shard.id, projectUUID: target.key.projectUUID) == nil
                {
                    shardIDs.insert(shard.id)
                    additionalBytes = Self.saturatingAdd(additionalBytes, shard.byteCount)
                }
            }
        }
        return HydrangeaIncomingChainPlan(
            target: target, ownerDeviceID: ownerDeviceID, manifestIDs: manifestIDs,
            shardIDs: shardIDs, additionalBytes: additionalBytes)
    }

    private enum SteadyRelayPreflight {
        case ready([String: Data])
        case deferred
    }

    /// Only the missing shards of a manifest too large to relay can defer the chain, so only
    /// those are fetched here — held in memory, because nothing may land before capacity
    /// admission. Every other shard is left to `holdShards`, which runs after admission and
    /// persists each wire batch as it arrives: prefetching a fresh project's whole shard set
    /// here meant an interrupted first sync lost everything it had received and started over.
    private func relayPreflight(
        segment: [SteadyManifestEntry], missingShardIDs: Set<String>,
        projectUUID: UUID, holders: [String]
    ) async -> SteadyRelayPreflight {
        var remaining = Set<String>()
        for entry in segment where Self.payloadBytes(entry.manifest) > relayPayloadLimit {
            for shard in entry.manifest.shards where missingShardIDs.contains(shard.id) {
                remaining.insert(shard.id)
            }
        }
        guard !remaining.isEmpty else { return .ready([:]) }
        var prefetched: [String: Data] = [:]
        var direct: [String] = []
        for holder in holders {
            guard !Task.isCancelled else { return .ready([:]) }
            if await transport.transportClass(holder) == .direct { direct.append(holder) }
        }
        for holder in direct where !remaining.isEmpty {
            guard !Task.isCancelled else { return .ready([:]) }
            let served = await transport.fetchShards(holder, projectUUID, remaining.sorted())
            for id in Array(remaining) {
                if let blob = served[id], HydrangeaCrypto.blobID(blob) == id {
                    remaining.remove(id)
                    prefetched[id] = blob
                }
            }
        }
        // Every id still in `remaining` belongs to an over-limit manifest no direct holder served.
        return remaining.isEmpty ? .ready(prefetched) : .deferred
    }

    private func persistManifests(
        _ segment: [SteadyManifestEntry], manifestIDs: Set<String>, projectUUID: UUID
    ) async -> Bool {
        for entry in segment.reversed() where manifestIDs.contains(entry.id) {
            guard !Task.isCancelled else { return false }
            do {
                try await store.putManifest(
                    ciphertext: entry.blob, expectedID: entry.id, projectUUID: projectUUID)
            } catch {
                return false
            }
        }
        return true
    }

    private func persistPrefetchedShards(
        _ shards: [String: Data], projectUUID: UUID
    ) async -> Bool {
        for id in shards.keys.sorted() {
            guard !Task.isCancelled, let blob = shards[id] else { return false }
            do {
                try await store.putShard(
                    ciphertext: blob, expectedID: id, projectUUID: projectUUID)
            } catch {
                return false
            }
        }
        return true
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let sum = lhs.addingReportingOverflow(rhs)
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    /// Fetch every declared root's closure and shards, before the current head's are even asked
    /// for. Returns false — with a recorded `RetainedRootBlock` — when any root cannot be made
    /// good on, which is the caller's signal not to advance the head.
    ///
    /// Roots are walked in the order the producer emitted them (ascending by
    /// `(ownerGeneration, snapshotSeq, manifestID)`) and deliberately **not** re-sorted here: the
    /// gossiped order is the producer's assertion, and a receiver that reorders it makes two
    /// members' ledgers disagree about a claim they were both handed identically.
    private func syncRetainedRoots(
        _ retention: HydrangeaHeadRetention, target: HydrangeaHead, crypto: HydrangeaCrypto,
        holders: [String], ownerDeviceID: String, keyGeneration: UInt64
    ) async -> Bool {
        let projectUUID = target.key.projectUUID
        let storedKey = HydrangeaStoredHeadKey(head: target)
        var closures: [(root: String, entries: [(id: String, manifest: HydrangeaManifest)])] = []
        var declared = Set<String>()

        // (a) every advertised retained-root manifest closure.
        for root in retention.retainedRestoreRoots {
            let id = root.manifestID
            guard !id.isEmpty, declared.insert(id).inserted else {
                return block(storedKey, .malformedRoot(id))
            }
            let rootHead = HydrangeaHead(
                key: target.key, manifestID: id, ownerGeneration: root.ownerGeneration,
                snapshotSeq: root.snapshotSeq, ownerDeviceID: target.ownerDeviceID,
                keyGeneration: target.keyGeneration)
            guard let closure = await fetchSegment(
                from: rootHead, projectUUID: projectUUID, crypto: crypto, holders: holders,
                ownerDeviceID: ownerDeviceID, keyGeneration: keyGeneration)
            else { return block(storedKey, .rootUnavailable(id)) }
            closures.append((id, closure))
        }

        // (b) every shard in those closures. §8.4 applies to a root's payload as much as to a
        // chain's: a relay-only path defers (and retries on reconcile) rather than failing.
        for closure in closures {
            switch await holdShards(
                of: closure.entries, projectUUID: projectUUID, holders: holders)
            {
            case .deferred:
                deferredAwaitingDirect.insert(storedKey)
                return block(storedKey, .rootAwaitingDirectLink(closure.root))
            case .unavailable:
                return block(storedKey, .rootShardsUnavailable(closure.root))
            case .complete:
                break
            }
        }
        return true
    }

    /// The retention that gives this coordinator something extra to pre-fetch. This answers only
    /// “is there anything to fetch before the head?” — not whether the head licenses deletion;
    /// the store's recognised-retention rule is deliberately broader and owns that decision. Nil covers
    /// three genuinely different things that all mean "take the pre-retention path unchanged": a
    /// legacy head with no retention at all, a head speaking a vocabulary version we do not
    /// recognise (unknown is never "empty"), and an explicit known-empty assertion — which we do
    /// understand, and which asks us to fetch nothing extra.
    private static func prefetchRetention(_ head: HydrangeaHead) -> HydrangeaHeadRetention? {
        guard let retention = head.retention, retention.v == HydrangeaHeadRetention.version,
            !retention.retainedRestoreRoots.isEmpty
        else { return nil }
        return retention
    }

    private func block(_ key: HydrangeaStoredHeadKey, _ reason: RetainedRootBlock) -> Bool {
        retainedRootBlockReasons[key] = reason
        return false
    }

    /// Partial heads already logged, by lane and manifest, so a head stuck behind its roots logs
    /// once rather than on every reconcile.
    private var partialHeadsLogged: [HydrangeaStoredHeadKey: String] = [:]

    /// `head` with its full retained-root list, or nil (recording `.rootsIncomplete` and logging
    /// once) when it stays partial. Tail, then stream: this member's own list for the lane plus the
    /// head's tail; then any connected peer's observation of the same head in full; then each
    /// holder's roots view. A head that was never bounded returns unchanged.
    private func retentionCompleted(
        _ head: HydrangeaHead, holders: [String], context: String = "chain sync"
    ) async -> HydrangeaHead? {
        guard HydrangeaRetentionRoots.isPartial(head) else { return head }
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let known = await localRetainedRoots(storedKey)
        if let completed = HydrangeaRetentionRoots.completed(head, from: known) {
            return completed
        }
        for observation in peerObservations.values where observation.connected {
            guard let observed = observation.projects[head.key.projectUUID]?.heads[storedKey],
                observed.manifestID == head.manifestID, !HydrangeaRetentionRoots.isPartial(observed),
                let roots = observed.retention?.retainedRestoreRoots,
                let completed = HydrangeaRetentionRoots.expanded(head, roots: roots)
            else { continue }
            return completed
        }
        for holder in holders {
            guard !Task.isCancelled else { return nil }
            guard let roots = await transport.fetchRetainedRoots(holder, head, known),
                let completed = HydrangeaRetentionRoots.expanded(head, roots: roots)
            else { continue }
            return completed
        }
        retainedRootBlockReasons[storedKey] = .rootsIncomplete(
            count: head.retention?.retainedRestoreRootCount ?? 0,
            held: head.retention?.retainedRestoreRoots.count ?? 0)
        if partialHeadsLogged[storedKey] != head.manifestID {
            partialHeadsLogged[storedKey] = head.manifestID
            HydrangeaRetentionRoots.notePartialHead(head, context: context)
        }
        return nil
    }

    /// The full list this member holds for `storedKey`: its own head's, when that head is
    /// recognised and complete (a stored head always is). Empty otherwise.
    private func localRetainedRoots(
        _ storedKey: HydrangeaStoredHeadKey
    ) async -> [HydrangeaRetainedRestoreRoot] {
        guard let local = await store.writerHeads(projectUUID: storedKey.streamKey.projectUUID)[
            storedKey],
            let retention = local.retention, retention.v == HydrangeaHeadRetention.version,
            !HydrangeaRetentionRoots.isPartial(retention)
        else { return [] }
        return retention.retainedRestoreRoots
    }

    /// Walk `parentManifest` links from `head` until we reach a manifest we hold (or the chain
    /// start), persisting each fetched manifest blob with a verified put and collecting the
    /// missing segment newest→oldest. Nil means no holder could complete the walk.
    private func fetchSegment(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto, holders: [String],
        ownerDeviceID: String, keyGeneration: UInt64
    ) async -> [(id: String, manifest: HydrangeaManifest)]? {
        var segment: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let honestLocalHead = await store.writerHeads(projectUUID: projectUUID)[storedKey]
        while let id = cursor {
            guard !Task.isCancelled, segment.count < 4_096, seen.insert(id).inserted else {
                return nil
            }
            let held = await store.manifestBlob(id: id, projectUUID: projectUUID)
            let blob: Data
            if let held {
                blob = held
            } else {
                guard let fetched = await fetchManifestBlob(
                    id: id, projectUUID: projectUUID, holders: holders),
                    (try? await store.putManifest(
                        ciphertext: fetched, expectedID: id, projectUUID: projectUUID)) != nil
                else { return nil }
                blob = fetched
            }
            guard let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                manifest.project.uuid == projectUUID,
                HydrangeaStreamKey(
                    projectUUID: projectUUID, stream: manifest.stream,
                    sessionID: manifest.sessionID) == head.key,
                manifest.ownerDeviceID == ownerDeviceID,
                Self.normalizedKeyGeneration(manifest.keyGeneration) == keyGeneration,
                childPosition.map({
                    (manifest.ownerGeneration, manifest.snapshotSeq) < $0
                }) ?? (
                    manifest.ownerGeneration == head.ownerGeneration
                        && manifest.snapshotSeq == head.snapshotSeq
                )
            else { return nil }
            segment.append((id, manifest))
            if honestLocalHead?.manifestID == id { break }
            childPosition = (manifest.ownerGeneration, manifest.snapshotSeq)
            cursor = manifest.parentManifest
        }
        return segment
    }

    private enum SteadyShardResult { case complete, deferred, unavailable }

    /// Fetch a segment's verified-missing shards oldest→newest. Direct peers are exhausted first;
    /// only the bytes still missing after that phase participate in the relay decision.
    private func holdShards(
        of segment: [(id: String, manifest: HydrangeaManifest)], projectUUID: UUID,
        holders: [String]
    ) async -> SteadyShardResult {
        var missing: [String] = []
        var seen = Set<String>()
        for (_, manifest) in segment.reversed() {
            guard !Task.isCancelled else { return .unavailable }
            for shard in manifest.shards where seen.insert(shard.id).inserted {
                if await store.shard(id: shard.id, projectUUID: projectUUID) == nil {
                    missing.append(shard.id)
                }
            }
        }
        var direct: [String] = []
        var relay: [String] = []
        for holder in holders {
            guard !Task.isCancelled else { return .unavailable }
            switch await transport.transportClass(holder) {
            case .direct:
                direct.append(holder)
            case .relay:
                relay.append(holder)
            case .unknown:
                continue
            }
        }
        var remaining = await fetchShardsRemaining(
            missing, projectUUID: projectUUID, holders: direct)
        guard !remaining.isEmpty else { return .complete }
        let remainingSet = Set(remaining)
        let oversized = segment.contains { entry in
            entry.manifest.shards.contains { remainingSet.contains($0.id) }
                && Self.payloadBytes(entry.manifest) > relayPayloadLimit
        }
        if oversized { return .deferred }
        remaining = await fetchShardsRemaining(
            remaining, projectUUID: projectUUID, holders: relay)
        guard remaining.isEmpty else { return .unavailable }
        for (_, manifest) in segment {
            guard !Task.isCancelled else { return .unavailable }
            for shard in manifest.shards {
                guard await store.shard(id: shard.id, projectUUID: projectUUID) != nil else {
                    return .unavailable
                }
            }
        }
        return .complete
    }

    private func fetchManifestBlob(
        id: String, projectUUID: UUID, holders: [String]
    ) async -> Data? {
        var direct: [String] = []
        var relay: [String] = []
        for holder in holders {
            guard !Task.isCancelled else { return nil }
            switch await transport.transportClass(holder) {
            case .direct:
                direct.append(holder)
            case .relay:
                relay.append(holder)
            case .unknown:
                continue
            }
        }
        for holder in direct + relay {
            guard !Task.isCancelled else { return nil }
            if let blob = await transport.fetchManifests(holder, projectUUID, [id])[id] {
                return blob
            }
        }
        return nil
    }

    /// Fetch `ids` with fallthrough across holders. Each holder is asked one wire-sized batch at
    /// a time and every batch is persisted before the next is requested, so an interrupted sync
    /// keeps what it already received. Returns the ids that did not land verified.
    private func fetchShardsRemaining(
        _ ids: [String], projectUUID: UUID, holders: [String]
    ) async -> [String] {
        var remaining = ids
        for holder in holders {
            guard !Task.isCancelled else { return remaining }
            guard !remaining.isEmpty else { break }
            var still: [String] = []
            var start = 0
            while start < remaining.count {
                guard !Task.isCancelled else { return still + remaining[start...] }
                let batch = Array(remaining[start..<min(
                    start + HydrangeaBlobsFetch.maxShardIDs, remaining.count)])
                start += batch.count
                let served = await transport.fetchShards(holder, projectUUID, batch)
                for id in batch {
                    if let blob = served[id],
                        (try? await store.putShard(
                            ciphertext: blob, expectedID: id, projectUUID: projectUUID)) != nil
                    {
                        continue
                    }
                    still.append(id)
                }
            }
            remaining = still
        }
        return remaining
    }

    // MARK: - Explicit back-fill

    private struct BackfillCandidate: Sendable {
        let peer: String
        let transportClass: TransportClass
        let heads: [HydrangeaStoredHeadKey: HydrangeaHead]
        let conflictedKeys: Set<HydrangeaStoredHeadKey>
    }

    private struct BackfillManifestEntry: Sendable {
        let id: String
        let manifest: HydrangeaManifest
        let storedKey: HydrangeaStoredHeadKey
    }

    private struct BackfillClosure: Sendable {
        let head: HydrangeaHead
        let entries: [BackfillManifestEntry]  // newest to oldest
    }

    private enum BackfillShardOutcome {
        case complete
        case deferred(HydrangeaDirectLinkRequirement, Set<HydrangeaStoredHeadKey>)
    }

    /// Lease-assumed entry: the caller must hold this project's store activity lease.
    ///
    /// Pass a `staging` box to **defer head publication**: the advances this back-fill earns are
    /// collected there instead of being written, and the caller publishes them with
    /// ``commitStagedHeads(_:)`` once its Git apply has proved the closure usable. Omit it — as
    /// the public `prepareRestore` does — for the historical immediate adoption.
    func prepareRestoreWithActivity(
        projectUUID: UUID, sessionID: String, manifestID: String?, candidates: [String],
        staging: HydrangeaStagedHeads? = nil,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        try Self.checkCancellation()
        progress(.discoveringHeads)
        let peers = try await refreshCandidateHeads(
            projectUUID: projectUUID, candidates: candidates)
        let localHeads = await store.writerHeads(projectUUID: projectUUID)
        let worktreeKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
        let worktreeStoredKey = HydrangeaStoredHeadKey(streamKey: worktreeKey)
        guard let worktreeHead = try selectCurrentHead(
            for: worktreeStoredKey, localHeads: localHeads, candidates: peers)
        else { return .nothingToRestore }

        let wantedStreamKeys: Set<HydrangeaStreamKey> = [
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: sessionID),
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .nativeTranscript, sessionID: sessionID),
        ]
        var availableKeys = Set(localHeads.keys)
        for peer in peers { availableKeys.formUnion(peer.heads.keys) }
        var selected = [worktreeStoredKey: worktreeHead]
        for key in availableKeys where key.streamKey.projectUUID == projectUUID
            && (wantedStreamKeys.contains(key.streamKey)
                || (key.streamKey.stream == .history && key.streamKey.sessionID == nil))
        {
            if let head = try selectCurrentHead(
                for: key, localHeads: localHeads, candidates: peers)
            {
                selected[key] = head
            }
        }
        return try await executeBackfill(
            projectUUID: projectUUID, selectedHeads: selected, localHeads: localHeads,
            candidates: peers, restoreKey: worktreeStoredKey,
            requestedManifestID: manifestID, staging: staging, progress: progress)
    }

    /// Acquire the **exact** two project-content lanes a materialization pin names (§5.5).
    ///
    /// Lease-assumed entry: the caller must hold this project's store activity lease.
    ///
    /// Nothing here selects. ``prepareRestoreWithActivity(projectUUID:sessionID:manifestID:candidates:staging:progress:)``
    /// asks the fleet what the newest head of each stream is; this asks for two specific heads —
    /// writer, owner generation, sequence, manifest ID and normalized key generation all fixed by
    /// the origin — and walks to those manifest IDs or fails. That distinction is the whole
    /// invariant: the history lane and the root-checkout lane advance independently, so "newest
    /// history plus newest root checkout" is a pair of heads that may never have coexisted on any
    /// device, and a chat started against it would sit on a checkout its history does not
    /// describe. Only the origin knows which two go together.
    ///
    /// Runs one `executeBackfill` pass per distinct key generation, because one `HydrangeaCrypto`
    /// carries one key: a pin whose two lanes were written under different generations is two
    /// acquisitions that stage into the same box. Both must reach `.ready` for this to.
    ///
    /// - Parameter keysByGeneration: Keys for the generations the pin names. A generation absent
    ///   here falls back to the coordinator's own provider, which only ever knows generation 1 —
    ///   so a caller materializing a rotated project must supply them. Materialization never
    ///   mints a key it lacks.
    func prepareProjectMaterialization(
        pin: HydrangeaMaterializationPin, candidates: [String],
        staging: HydrangeaStagedHeads? = nil,
        keysByGeneration: [UInt64: HydrangeaCrypto.ProjectKey] = [:],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        try Self.checkCancellation()
        progress(.discoveringHeads)
        // The origin leads the candidate list even when it is not otherwise reachable first: it
        // is the one member certain to hold both pinned closures whole.
        var ordered = [pin.sourceDeviceID]
        ordered += candidates.filter { $0 != pin.sourceDeviceID }
        let peers = try await refreshCandidateHeads(
            projectUUID: pin.projectUUID, candidates: ordered)
        let localHeads = await store.writerHeads(projectUUID: pin.projectUUID)

        var byGeneration: [UInt64: [HydrangeaStoredHeadKey: HydrangeaHead]] = [:]
        for pinned in [pin.history, pin.rootCheckout] {
            let head = Self.head(fromPinned: pinned)
            let generation = HydrangeaMaterializationNaming.normalizedKeyGeneration(
                pinned.keyGeneration)
            byGeneration[generation, default: [:]][HydrangeaStoredHeadKey(head: head)] = head
        }

        var preparation = HydrangeaBackfillPreparation.nothingToRestore
        for generation in byGeneration.keys.sorted() {
            guard let selected = byGeneration[generation] else { continue }
            let outcome = try await executeBackfill(
                projectUUID: pin.projectUUID, selectedHeads: selected, localHeads: localHeads,
                candidates: peers, restoreKey: nil, requestedManifestID: nil, staging: staging,
                projectKeyOverride: keysByGeneration[generation],
                originPeer: pin.sourceDeviceID, progress: progress)
            switch outcome {
            case .ready:
                preparation = outcome
            case .needsDirectLink:
                // One lane short is the whole request short: a half-acquired pin is exactly the
                // mismatched pair this entry point exists to rule out.
                return outcome
            case .nothingToRestore:
                // A generation containing only the nil-session root-checkout lane has no restore
                // locator of its own, but executeBackfill still acquired and staged that lane.
                // Continue so the history generation can supply the request's ready locator.
                continue
            }
        }
        return preparation
    }

    /// The head a pinned lane names, addressed the way a head addresses one. `sessionID` is nil
    /// because both pinned lanes are project-scoped by construction.
    private static func head(fromPinned pinned: HydrangeaPinnedHead) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: pinned.projectUUID, stream: pinned.stream, sessionID: nil),
            manifestID: pinned.manifestID, ownerGeneration: pinned.ownerGeneration,
            snapshotSeq: pinned.snapshotSeq, ownerDeviceID: pinned.writerDeviceID,
            keyGeneration: pinned.keyGeneration)
    }

    /// Lease-assumed entry: the caller must hold this project's store activity lease.
    func ensureProjectCurrentWithActivity(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        try Self.checkCancellation()
        progress(.discoveringHeads)
        let peers = try await refreshCandidateHeads(
            projectUUID: projectUUID, candidates: candidates)
        let localHeads = await store.writerHeads(projectUUID: projectUUID)
        // A peer key is an *advertised* key, not a lane: a member that predates writer lanes
        // advertises its project head under `(streamKey, nil)`, which is the same lane as the
        // writer's named one and must not become a second selection. Selection still runs per
        // advertised key — that is what makes a legacy-only fleet reachable at all — and
        // `executeBackfill` folds the results onto the lane each head's manifest proves before
        // anything is made durable.
        var keys = Set(localHeads.keys)
        for peer in peers { keys.formUnion(peer.heads.keys) }
        var selected: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        for key in keys where key.streamKey.projectUUID == projectUUID {
            if let head = try selectCurrentHead(
                for: key, localHeads: localHeads, candidates: peers)
            {
                selected[key] = head
            }
        }
        guard !selected.isEmpty else { return .nothingToRestore }
        let restoreKey = selected.keys
            .filter {
                $0.streamKey.stream == .worktreeSnapshot && $0.streamKey.sessionID != nil
            }
            .sorted(by: Self.storedHeadKeyLessThan).last
        return try await executeBackfill(
            projectUUID: projectUUID, selectedHeads: selected, localHeads: localHeads,
            candidates: peers, restoreKey: restoreKey, requestedManifestID: nil,
            progress: progress)
    }

    private func refreshCandidateHeads(
        projectUUID: UUID, candidates: [String]
    ) async throws -> [BackfillCandidate] {
        var result: [BackfillCandidate] = []
        var seen = Set<String>()
        for peer in candidates where seen.insert(peer).inserted {
            try Self.checkCancellation()
            guard let reply = await transport.fetchHeads(peer, projectUUID) else { continue }
            replacePeerProjectHeads(
                reply, peer: peer, projectUUID: projectUUID, observedAt: Date())
            try Self.checkCancellation()
            let transportClass = await transport.transportClass(peer)
            guard transportClass != .unknown else { continue }
            guard let observation = peerObservations[peer]?.projects[projectUUID] else { continue }
            result.append(
                BackfillCandidate(
                    peer: peer, transportClass: transportClass, heads: observation.heads,
                    conflictedKeys: observation.conflictedKeys))
        }
        return result
    }

    /// Picks the head to converge on for one *advertised* key. Deliberately does no writer
    /// resolution: nothing here has opened a manifest, so nothing here can name a lane. The
    /// result is a candidate for a lane `executeBackfill` proves, not a lane assignment.
    private func selectCurrentHead(
        for key: HydrangeaStoredHeadKey,
        localHeads: [HydrangeaStoredHeadKey: HydrangeaHead], candidates: [BackfillCandidate]
    ) throws -> HydrangeaHead? {
        if candidates.contains(where: { $0.conflictedKeys.contains(key) }) {
            throw HydrangeaBackfillError.conflictingHeads(key.streamKey)
        }
        var contenders: [HydrangeaHead] = []
        if let local = localHeads[key] { contenders.append(local) }
        contenders += candidates.compactMap { $0.heads[key] }
        guard let newest = contenders.max(by: { Self.headIsBehind($0, $1) }) else {
            return nil
        }
        let peersAtPosition = contenders.filter { Self.samePosition($0, newest) }
        // The fullest claim at the position: an older build that was sent the 64-root tail
        // re-advertises it at the owner's position, beside the bounded and full forms of the same
        // head, and that is not a conflict (`compatibleAtPosition`).
        let fullest = peersAtPosition.max { Self.claimRank($0) < Self.claimRank($1) } ?? newest
        guard peersAtPosition.allSatisfy({ Self.compatibleAtPosition($0, fullest) }) else {
            throw HydrangeaBackfillError.conflictingHeads(key.streamKey)
        }
        if let local = localHeads[key], Self.sameHeadIdentity(local, fullest) { return local }
        return fullest
    }

    /// Two heads at one position that are one head: the same manifest and key generation, with
    /// retentions that are the same claim or one a no-count tail of the other
    /// (`HydrangeaRetentionRoots.compatible`). Conflict checks only: a tail-only peer is neither a
    /// conflict nor a holder of the longer claim, which `sameHeadIdentity` still decides.
    private static func compatibleAtPosition(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        samePosition(lhs, rhs) && lhs.manifestID == rhs.manifestID
            && normalizedKeyGeneration(lhs.keyGeneration) == normalizedKeyGeneration(rhs.keyGeneration)
            && HydrangeaRetentionRoots.compatible(lhs.retention, rhs.retention)
    }

    /// Orders compatible heads at one position by how much of the head they carry: the larger
    /// claimed root count first, and at an equal count the complete list over a bounded one.
    private static func claimRank(_ head: HydrangeaHead) -> (Int, Int) {
        (HydrangeaRetentionRoots.claimedCount(head.retention),
         HydrangeaRetentionRoots.isPartial(head) ? 0 : 1)
    }

    private func executeBackfill(
        projectUUID: UUID, selectedHeads: [HydrangeaStoredHeadKey: HydrangeaHead],
        localHeads: [HydrangeaStoredHeadKey: HydrangeaHead], candidates: [BackfillCandidate],
        restoreKey: HydrangeaStoredHeadKey?, requestedManifestID: String?,
        staging: HydrangeaStagedHeads? = nil,
        projectKeyOverride: HydrangeaCrypto.ProjectKey? = nil,
        originPeer: String? = nil,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        // The override is how a pinned acquisition reads a lane written under a rotated key
        // generation; the ambient provider has no generation to ask for and knows only the first.
        guard let key = projectKeyOverride ?? keyProvider(projectUUID) else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        var closures: [BackfillClosure] = []
        var discoveredCounts: [HydrangeaStoredHeadKey: Int] = [:]
        var restoreReachable = requestedManifestID == nil
        // Selection ran per advertised key; commitment runs per proven lane. Two advertised keys
        // whose manifests name the same writer are two views of one lane, so they fold here into
        // the single head that lane should carry — which is what keeps a mixed fleet from making
        // both `(streamKey, nil)` and `(streamKey, writer)` durable in the same pass.
        var resolvedHeads: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]

        for selected in selectedHeads.values.sorted(by: Self.headLessThan) {
            try Self.checkCancellation()
            // Tail, then stream: a root beyond a bounded head's tail is fetched before it is
            // walked, and a head that stays partial is never made durable.
            guard let head = await retentionCompleted(
                selected,
                holders: orderedCandidates(candidates, claiming: selected, origin: originPeer)
                    .map(\.peer),
                context: "restore")
            else { throw HydrangeaBackfillError.retainedRootsUnavailable(selected.key) }
            try Self.checkCancellation()
            let storedKey = HydrangeaStoredHeadKey(head: head)
            // Ranked once per head, not per retained root: a 70k-root lane walked 70k sorts.
            let claimingCandidates = orderedCandidates(
                candidates, claiming: head, origin: originPeer)
            var roots = Set<String>()
            if let retention = head.retention,
                retention.v == HydrangeaHeadRetention.version
            {
                for root in retention.retainedRestoreRoots {
                    guard !root.manifestID.isEmpty, roots.insert(root.manifestID).inserted else {
                        throw HydrangeaBackfillError.manifestNotReachable(root.manifestID)
                    }
                    let rootHead = HydrangeaHead(
                        key: head.key, manifestID: root.manifestID,
                        ownerGeneration: root.ownerGeneration, snapshotSeq: root.snapshotSeq,
                        ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
                    let closure = try await walkBackfillChain(
                        from: rootHead, projectUUID: projectUUID, crypto: crypto,
                        candidates: claimingCandidates,
                        honestLocalHead: nil,
                        discovered: discoveredCounts[storedKey, default: 0], progress: progress)
                    discoveredCounts[storedKey] = closure.discovered
                    closures.append(BackfillClosure(head: rootHead, entries: closure.entries))
                    if storedKey == restoreKey,
                        closure.entries.contains(where: { $0.id == requestedManifestID })
                    {
                        restoreReachable = true
                    }
                }
            }

            let mustProveOlderLocator = storedKey == restoreKey && requestedManifestID != nil
            let closure = try await walkBackfillChain(
                from: head, projectUUID: projectUUID, crypto: crypto,
                candidates: claimingCandidates,
                honestLocalHead: mustProveOlderLocator ? nil : localHeads[storedKey],
                discovered: discoveredCounts[storedKey, default: 0], progress: progress)
            discoveredCounts[storedKey] = closure.discovered
            closures.append(BackfillClosure(head: closure.resolved, entries: closure.entries))
            let resolvedKey = HydrangeaStoredHeadKey(head: closure.resolved)
            if let existing = resolvedHeads[resolvedKey] {
                if Self.samePosition(existing, closure.resolved) {
                    guard Self.compatibleAtPosition(existing, closure.resolved) else {
                        throw HydrangeaBackfillError.conflictingHeads(resolvedKey.streamKey)
                    }
                    // Two views of one head: keep the one carrying more of it.
                    if Self.claimRank(existing) < Self.claimRank(closure.resolved) {
                        resolvedHeads[resolvedKey] = closure.resolved
                    }
                } else if Self.headIsBehind(existing, closure.resolved) {
                    resolvedHeads[resolvedKey] = closure.resolved
                }
            } else {
                resolvedHeads[resolvedKey] = closure.resolved
            }
            if storedKey == restoreKey,
                closure.entries.contains(where: { $0.id == requestedManifestID })
            {
                restoreReachable = true
            }
        }

        if let requestedManifestID, !restoreReachable {
            throw HydrangeaBackfillError.manifestNotReachable(requestedManifestID)
        }

        switch try await fetchBackfillShards(
            closures: closures, projectUUID: projectUUID, candidates: candidates,
            selectedHeads: Array(resolvedHeads.values), progress: progress)
        {
        case .deferred(let requirement, let storedKeys):
            deferredAwaitingDirect.formUnion(storedKeys)
            return .needsDirectLink(requirement)
        case .complete:
            break
        }

        progress(.verifying)
        for closure in closures {
            for entry in closure.entries {
                try Self.checkCancellation()
                for shard in entry.manifest.shards {
                    guard await store.shard(id: shard.id, projectUUID: projectUUID) != nil else {
                        throw HydrangeaBackfillError.manifestNotReachable(entry.id)
                    }
                }
            }
        }

        // Commit only after the full target and retained-root closures have passed a second
        // verified read. Dependencies sort before the requested worktree head, which lands last.
        let advances = resolvedHeads.values.filter { candidate in
            let storedKey = HydrangeaStoredHeadKey(head: candidate)
            guard let local = localHeads[storedKey] else { return true }
            return Self.headIsBehind(local, candidate) || Self.retentionUpgrades(local, to: candidate)
        }.sorted { lhs, rhs in
            if HydrangeaStoredHeadKey(head: lhs) == restoreKey { return false }
            if HydrangeaStoredHeadKey(head: rhs) == restoreKey { return true }
            return Self.headLessThan(lhs, rhs)
        }
        if let staging {
            // Deferred publication. Everything above proves this member can *serve* the closure;
            // none of it proves Git can use it. Hand the advances back unwritten so the caller's
            // apply gets to decide, and a restore that fails or is cancelled leaves the local
            // heads untouched rather than advertising history it cannot reproduce.
            staging.stage(advances)
        } else {
            try await advanceBackfilledHeads(advances)
        }
        let backfilledKeys = Set(selectedHeads.keys).union(resolvedHeads.keys)
        deferredAwaitingDirect.subtract(backfilledKeys)
        if staging == nil {
            // Published heads settle any bulk deferral they reached; a staged restore has not
            // published anything yet, so its lanes stay deferred until commit.
            for storedKey in backfilledKeys {
                if let chain = deferredBulk[storedKey], let head = resolvedHeads[storedKey]
                    ?? selectedHeads[storedKey], !Self.headIsBehind(head, chain.target)
                {
                    deferredBulk.removeValue(forKey: storedKey)
                }
            }
        }
        progress(.materializing)

        let locator: String
        if let requestedManifestID {
            locator = requestedManifestID
        } else if let restoreKey, let head = selectedHeads[restoreKey] {
            locator = head.manifestID
        } else if let head = selectedHeads.values.filter({
            !($0.key.stream == .worktreeSnapshot && $0.key.sessionID == nil)
        }).sorted(by: Self.headLessThan).last {
            locator = head.manifestID
        } else {
            return .nothingToRestore
        }
        return .ready(manifestID: locator)
    }

    /// Publish the advances a staged restore earned, now that its apply has proved the closure
    /// usable. Idempotent: the box is emptied, so a retry or a double commit writes nothing, and
    /// a lane a concurrent winner already carried past is left alone rather than rolled back.
    ///
    /// Publication is **not** atomic across lanes, and deliberately so. `advanceBackfilledHeads`
    /// walks the advances one at a time, so a store failure or a cancellation partway through
    /// leaves some lanes published, the rest not, and this box still full — there is no transaction
    /// spanning the lanes and none is wanted. It is safe because each individual advance is
    /// monotonic: a published head only ever moved its lane forward to a manifest whose whole
    /// closure the apply just proved is locally present and usable, so a partially published set is
    /// a set of true statements, not a torn one. Nothing downstream requires the lanes to have
    /// moved together.
    ///
    /// Retry is therefore the whole recovery story. The box is discarded only after every advance
    /// has landed, so a failed commit can simply be called again with the same box: the lanes that
    /// did publish are re-offered at the position they already hold and `advanceBackfilledHeads`
    /// absorbs them as a concurrent monotonic winner, and the ones that did not get their first
    /// chance. Abandoning the box instead is equally safe — it publishes nothing further, and the
    /// lanes that did advance stay valid.
    func commitStagedHeads(_ staging: HydrangeaStagedHeads) async throws {
        let pending = staging.pending
        guard !pending.isEmpty else { return }
        try await advanceBackfilledHeads(pending)
        staging.discard()
    }

    /// The one place a back-fill's earned advances become durable, whether they were published
    /// inline (`fetchCopies`) or staged across a restore's Git apply.
    private func advanceBackfilledHeads(_ advances: [HydrangeaHead]) async throws {
        for head in advances {
            try Self.checkCancellation()
            do {
                try await store.advanceHead(head)
            } catch HydrangeaStoreError.staleHead(let current, _) {
                if Self.samePosition(current, head), !Self.compatibleAtPosition(current, head) {
                    throw HydrangeaBackfillError.conflictingHeads(head.key)
                }
                // A concurrent monotonic winner is already at-or-past this target.
            }
        }
    }

    private func walkBackfillChain(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto,
        candidates: [BackfillCandidate], honestLocalHead: HydrangeaHead?, discovered: Int,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> (entries: [BackfillManifestEntry], discovered: Int, resolved: HydrangeaHead) {
        var entries: [BackfillManifestEntry] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        var count = discovered
        var chainOwnerDeviceID = head.ownerDeviceID
        // A writer-less head arrives with no lane. The first manifest of the walk is the head's
        // own — verified below against the head's stream, key generation and exact position — so
        // its sealed `ownerDeviceID` is the proof that names the lane. Everything downstream keys
        // off `resolved`, never off the advertised head.
        var resolved = head
        var resolvedKey = HydrangeaStoredHeadKey(head: head)
        // An incremental walk stops at the honest local head, so 4,096 manifests is generous.
        // A post-eviction walk has no local head at all and must reproduce the project's whole
        // history: the same bound turned every chain longer than 4,096 manifests into a permanent
        // `manifestNotReachable`, so an evicted project could never be brought back.
        let manifestBound = honestLocalHead == nil ? 65_536 : 4_096
        while let id = cursor {
            try Self.checkCancellation()
            guard entries.count < manifestBound, seen.insert(id).inserted else {
                throw HydrangeaBackfillError.manifestNotReachable(id)
            }
            let blob: Data
            if let held = await store.manifestBlob(id: id, projectUUID: projectUUID) {
                blob = held
            } else {
                blob = try await fetchBackfillManifest(
                    id: id, projectUUID: projectUUID, candidates: candidates)
            }
            guard let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                manifest.project.uuid == projectUUID,
                HydrangeaStreamKey(
                    projectUUID: projectUUID, stream: manifest.stream,
                    sessionID: manifest.sessionID) == head.key,
                Self.normalizedKeyGeneration(manifest.keyGeneration)
                    == Self.normalizedKeyGeneration(head.keyGeneration),
                childPosition.map({
                    (manifest.ownerGeneration, manifest.snapshotSeq) < $0
                }) ?? (
                    manifest.ownerGeneration == head.ownerGeneration
                        && manifest.snapshotSeq == head.snapshotSeq
                )
            else { throw HydrangeaBackfillError.manifestNotReachable(id) }
            if let chainOwnerDeviceID {
                guard manifest.ownerDeviceID == chainOwnerDeviceID else {
                    throw HydrangeaBackfillError.manifestNotReachable(id)
                }
            } else {
                guard !manifest.ownerDeviceID.isEmpty else {
                    throw HydrangeaBackfillError.manifestNotReachable(id)
                }
                chainOwnerDeviceID = manifest.ownerDeviceID
                if HydrangeaStoredHeadKey.isWriterDiscriminated(head.key) {
                    resolved = HydrangeaHead(
                        key: head.key, manifestID: head.manifestID,
                        ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                        keyMissing: head.keyMissing, retention: head.retention,
                        ownerDeviceID: manifest.ownerDeviceID,
                        keyGeneration: manifest.keyGeneration)
                    resolvedKey = HydrangeaStoredHeadKey(head: resolved)
                }
            }
            entries.append(
                BackfillManifestEntry(id: id, manifest: manifest, storedKey: resolvedKey))
            count += 1
            progress(.discoveringManifests(stream: head.key, discovered: count))
            if honestLocalHead?.manifestID == id { break }
            childPosition = (manifest.ownerGeneration, manifest.snapshotSeq)
            cursor = manifest.parentManifest
        }
        return (entries, count, resolved)
    }

    private func fetchBackfillManifest(
        id: String, projectUUID: UUID, candidates: [BackfillCandidate]
    ) async throws -> Data {
        guard !candidates.isEmpty else { throw HydrangeaBackfillError.noHolders }
        for candidate in candidates {
            try Self.checkCancellation()
            guard let blob = await transport.fetchManifests(
                candidate.peer, projectUUID, [id])[id]
            else { continue }
            do {
                try await store.putManifest(
                    ciphertext: blob, expectedID: id, projectUUID: projectUUID)
                return blob
            } catch {
                continue
            }
        }
        throw HydrangeaBackfillError.manifestNotReachable(id)
    }

    private func fetchBackfillShards(
        closures: [BackfillClosure], projectUUID: UUID, candidates: [BackfillCandidate],
        selectedHeads: [HydrangeaHead],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> BackfillShardOutcome {
        var orderedEntries: [BackfillManifestEntry] = []
        var seenManifests = Set<String>()
        for closure in closures {
            for entry in closure.entries.reversed()
            where seenManifests.insert(entry.id).inserted {
                orderedEntries.append(entry)
            }
        }
        var missing: [String] = []
        var seenShards = Set<String>()
        for entry in orderedEntries {
            try Self.checkCancellation()
            for shard in entry.manifest.shards where seenShards.insert(shard.id).inserted {
                if await store.shard(id: shard.id, projectUUID: projectUUID) == nil {
                    missing.append(shard.id)
                }
            }
        }
        let total = missing.count
        var completed = 0
        progress(.fetching(completed: completed, total: total))
        guard !missing.isEmpty else { return .complete }
        guard !candidates.isEmpty else { throw HydrangeaBackfillError.noHolders }

        let headsByKey = Dictionary(
            uniqueKeysWithValues: selectedHeads.map { (HydrangeaStoredHeadKey(head: $0), $0) })
        var phase = try await fetchBackfillShardPhase(
            entries: orderedEntries, headsByKey: headsByKey, candidates: candidates,
            transportClass: .direct, remaining: Set(missing), projectUUID: projectUUID,
            completed: completed, total: total, progress: progress)
        completed = phase.completed
        guard !phase.remaining.isEmpty else { return .complete }

        let deferredEntries = orderedEntries.filter { entry in
            entry.manifest.shards.contains { phase.remaining.contains($0.id) }
                && Self.payloadBytes(entry.manifest) > relayPayloadLimit
        }
        if !deferredEntries.isEmpty {
            return .deferred(
                HydrangeaDirectLinkRequirement(
                    streams: Set(deferredEntries.map { $0.storedKey.streamKey }),
                    largestDeferredPayloadBytes: deferredEntries
                        .map { Self.payloadBytes($0.manifest) }.max() ?? 0),
                Set(deferredEntries.map(\.storedKey)))
        }

        phase = try await fetchBackfillShardPhase(
            entries: orderedEntries, headsByKey: headsByKey, candidates: candidates,
            transportClass: .relay, remaining: phase.remaining, projectUUID: projectUUID,
            completed: completed, total: total, progress: progress)
        guard phase.remaining.isEmpty else {
            let manifestID = orderedEntries.first {
                $0.manifest.shards.contains { phase.remaining.contains($0.id) }
            }?.id ?? selectedHeads.first?.manifestID ?? ""
            throw HydrangeaBackfillError.manifestNotReachable(manifestID)
        }
        return .complete
    }

    private func fetchBackfillShardPhase(
        entries: [BackfillManifestEntry],
        headsByKey: [HydrangeaStoredHeadKey: HydrangeaHead],
        candidates: [BackfillCandidate], transportClass: TransportClass,
        remaining initialRemaining: Set<String>, projectUUID: UUID, completed initialCompleted: Int,
        total: Int, progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> (remaining: Set<String>, completed: Int) {
        var remaining = initialRemaining
        var completed = initialCompleted
        for entry in entries {
            try Self.checkCancellation()
            guard let head = headsByKey[entry.storedKey] else { continue }
            let peers = orderedCandidates(candidates, claiming: head)
                .filter { $0.transportClass == transportClass }
            var ids = entry.manifest.shards.map(\.id).filter { remaining.contains($0) }
            for candidate in peers where !ids.isEmpty {
                try Self.checkCancellation()
                let served = await transport.fetchShards(candidate.peer, projectUUID, ids)
                for id in ids where remaining.contains(id) {
                    guard let blob = served[id],
                        (try? await store.putShard(
                            ciphertext: blob, expectedID: id, projectUUID: projectUUID)) != nil
                    else { continue }
                    remaining.remove(id)
                    completed += 1
                    progress(.fetching(completed: completed, total: total))
                }
                ids.removeAll { !remaining.contains($0) }
            }
        }
        return (remaining, completed)
    }

    private func orderedCandidates(
        _ candidates: [BackfillCandidate], claiming head: HydrangeaHead, origin: String? = nil
    ) -> [BackfillCandidate] {
        // Each rank once, not twice per comparison: a rank compares retention claims.
        let ranked: [(candidate: BackfillCandidate, rank: Int)] = candidates.map { candidate in
            (candidate, candidateRank(candidate, claiming: head, origin: origin))
        }
        let sorted: [(candidate: BackfillCandidate, rank: Int)] = ranked.sorted(
            by: Self.rankedCandidateLessThan)
        return sorted.map { $0.candidate }
    }

    /// Lower rank first; ties by peer, so the order is deterministic.
    private static func rankedCandidateLessThan(
        _ lhs: (candidate: BackfillCandidate, rank: Int),
        _ rhs: (candidate: BackfillCandidate, rank: Int)
    ) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        return lhs.candidate.peer < rhs.candidate.peer
    }

    /// Lower sorts first.
    ///
    /// Without an origin this is the historical two-by-two: prefer a direct link, and within a
    /// transport class prefer a member that claims this exact head.
    ///
    /// With one — a pinned materialization — the groups are §5.5's: the origin, then direct
    /// holders of the exact head, then relay holders of it, then everyone else. Claiming
    /// outranks transport here because the request is for one specific manifest: a fast member
    /// that does not hold it can only serve the part of the walk it happens to have, and
    /// discovering that costs a round trip against every manifest in the closure.
    private func candidateRank(
        _ candidate: BackfillCandidate, claiming head: HydrangeaHead, origin: String? = nil
    ) -> Int {
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let claims = !candidate.conflictedKeys.contains(storedKey)
            && candidate.heads[storedKey].map { Self.sameHeadIdentity($0, head) } == true
        guard let origin else {
            return (candidate.transportClass == .direct ? 0 : 2) + (claims ? 0 : 1)
        }
        if candidate.peer == origin { return 0 }
        guard claims else { return 3 }
        return candidate.transportClass == .direct ? 1 : 2
    }

    private static func headIsBehind(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        (lhs.ownerGeneration, lhs.snapshotSeq) < (rhs.ownerGeneration, rhs.snapshotSeq)
    }

    private static func headLessThan(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        let lhsKey = HydrangeaStoredHeadKey(head: lhs)
        let rhsKey = HydrangeaStoredHeadKey(head: rhs)
        if storedHeadKeyLessThan(lhsKey, rhsKey) { return true }
        if storedHeadKeyLessThan(rhsKey, lhsKey) { return false }
        return lhs.manifestID < rhs.manifestID
    }

    private static func storedHeadKeyLessThan(
        _ lhs: HydrangeaStoredHeadKey, _ rhs: HydrangeaStoredHeadKey
    ) -> Bool {
        let lhsStream = lhs.streamKey
        let rhsStream = rhs.streamKey
        if lhsStream.projectUUID != rhsStream.projectUUID {
            return lhsStream.projectUUID.uuidString < rhsStream.projectUUID.uuidString
        }
        if lhsStream.stream != rhsStream.stream {
            return lhsStream.stream.rawValue < rhsStream.stream.rawValue
        }
        switch (lhsStream.sessionID, rhsStream.sessionID) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (lhsSession?, rhsSession?) where lhsSession != rhsSession:
            return lhsSession < rhsSession
        default: break
        }
        switch (lhs.writerDeviceID, rhs.writerDeviceID) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (lhsWriter?, rhsWriter?): return lhsWriter < rhsWriter
        default: return false
        }
    }

    private static func normalizedKeyGeneration(_ value: UInt64?) -> UInt64 {
        value ?? 1
    }

    private static func checkCancellation() throws {
        if Task.isCancelled { throw HydrangeaBackfillError.cancelled }
    }

    private static func payloadBytes(_ manifest: HydrangeaManifest) -> UInt64 {
        manifest.shards.reduce(UInt64(0)) { total, shard in
            let (sum, overflow) = total.addingReportingOverflow(shard.byteCount)
            return overflow ? UInt64.max : sum
        }
    }
}

// MARK: - Per-project heads digest (HydrangeaHeadsFetch.projectDigests)

/// The canonical digest of one project's heads, and the rule for applying a heads reply that marks
/// projects `unchangedProjects` (build 1026: every reconnect re-sent ~18 MB of heads that had not
/// moved). A requester sends, per project, the digest of the heads it last received from a holder;
/// the holder hashes its own heads for that requester the same way and leaves out every project
/// whose digest matches. Both sides call `digest(of:)`, over heads in the form the holder sends
/// them (after its per-client projection and retention bound), so equal digests mean the requester
/// already holds exactly what it would have been sent.
public enum HydrangeaHeadsDigest {
    /// Domain separator; the version moves only if the encoding below does.
    static let domain = "hydrangea-heads-v1\n"
    /// Bytes of SHA-256 kept: 128 bits, as 32 lowercase hex characters.
    static let digestBytes = 16

    /// SHA-256 over the domain line and every head's record, truncated to `digestBytes` and
    /// written in lowercase hex. A record is the head's fields as netstrings
    /// (`<utf8 length>:<value>,`, integers in decimal, an optional as a presence flag `0`/`1`
    /// followed by its value when present): project UUID, stream, session, writer, owner
    /// generation, snapshot seq, manifest id, `keyMissing`, key generation, then the retention (a
    /// presence flag; when present its `v`, the stated count and digest as optionals, the length
    /// and `HydrangeaRetentionRoots.digest` of the roots it lists). Records are sorted by their
    /// bytes and each is hashed as a netstring of itself, so the digest ignores head order and no
    /// two different head sets encode alike. Hand-encoded rather than CBOR or JSON, so neither wire
    /// dialect nor key order can change it.
    public static func digest<S: Sequence>(of heads: S) -> String
    where S.Element == HydrangeaHead {
        let records = heads.map(record).sorted { $0.lexicographicallyPrecedes($1) }
        var hasher = SHA256()
        hasher.update(data: Data(domain.utf8))
        for record in records {
            var framed = Data("\(record.count):".utf8)
            framed.append(record)
            framed.append(UInt8(ascii: ","))
            hasher.update(data: framed)
        }
        return hasher.finalize().prefix(digestBytes).map { String(format: "%02x", $0) }.joined()
    }

    /// `heads` grouped by project, each group digested: what a requester sends for every project
    /// it holds heads of. A project with no heads is not listed (it has nothing to keep).
    public static func digests<S: Sequence>(byProject heads: S) -> [UUID: String]
    where S.Element == HydrangeaHead {
        Dictionary(grouping: heads, by: \.key.projectUUID).mapValues { digest(of: $0) }
    }

    private static func record(_ head: HydrangeaHead) -> Data {
        var bytes = Data()
        func field(_ value: String) {
            bytes.append(contentsOf: "\(value.utf8.count):".utf8)
            bytes.append(contentsOf: value.utf8)
            bytes.append(UInt8(ascii: ","))
        }
        func optional(_ value: String?) {
            field(value == nil ? "0" : "1")
            if let value { field(value) }
        }
        field(head.key.projectUUID.uuidString)
        field(head.key.stream.rawValue)
        optional(head.key.sessionID)
        optional(head.ownerDeviceID)
        field(String(head.ownerGeneration))
        field(String(head.snapshotSeq))
        field(head.manifestID)
        field(head.keyMissing ? "1" : "0")
        optional(head.keyGeneration.map { String($0) })
        if let retention = head.retention {
            field("1")
            field(String(retention.v))
            optional(retention.retainedRestoreRootCount.map { String($0) })
            optional(retention.retainedRestoreRootsDigest)
            field(String(retention.retainedRestoreRoots.count))
            field(HydrangeaRetentionRoots.memoizedDigest(retention.retainedRestoreRoots))
        } else {
            field("0")
        }
        return bytes
    }

    /// A heads reply with its unchanged projects filled back in, and the projects that must be
    /// fetched again before the reply can be applied.
    public struct Resolution: Sendable, Equatable {
        /// The reply's own heads plus, for every unchanged project that still verifies, the heads
        /// the requester holds for it.
        public var heads: [HydrangeaHead]
        /// Unchanged projects that did not verify, sorted: the requester fetches each again
        /// (without a digest) and applies nothing of the reply until those answers are in.
        public var refetch: [UUID]

        public init(heads: [HydrangeaHead], refetch: [UUID]) {
            self.heads = heads
            self.refetch = refetch
        }
    }

    /// The apply rule for a reply's `unchangedProjects`. Absence still means gone: a project that
    /// is neither in the reply's heads nor marked unchanged is left out, exactly as a full reply
    /// would leave it. A project marked unchanged keeps `held[project]` only if that set's digest,
    /// recomputed now, equals the digest `sent` for it; `held` is the requester's copy at apply
    /// time, so a push that moved it after the fetch went out fails the check and the project is
    /// refetched. So is a project marked unchanged that the requester never sent a digest for, or
    /// one the reply also carries heads for (a holder contradicting itself), whose reply heads are
    /// dropped rather than applied in part.
    public static func resolvingUnchanged(
        _ replyHeads: [HydrangeaHead], unchanged: [UUID], sent: [UUID: String],
        held: [UUID: [HydrangeaHead]]
    ) -> Resolution {
        guard !unchanged.isEmpty else { return Resolution(heads: replyHeads, refetch: []) }
        let carried = Set(replyHeads.map(\.key.projectUUID))
        var kept: [HydrangeaHead] = []
        var refetch = Set<UUID>()
        for project in Set(unchanged) {
            guard !carried.contains(project), let expected = sent[project],
                let current = held[project], !current.isEmpty,
                digest(of: current) == expected
            else {
                refetch.insert(project)
                continue
            }
            kept += current
        }
        let heads = replyHeads.filter { !refetch.contains($0.key.projectUUID) } + kept
        return Resolution(heads: heads, refetch: refetch.sorted { $0.uuidString < $1.uuidString })
    }
}
