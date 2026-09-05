import Foundation
import HydrangeaProtocol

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

public enum HydrangeaBackfillError: Error, Equatable {
    case keyMissing(UUID)
    case conflictingHeads(HydrangeaStreamKey)
    case manifestNotReachable(String)
    case noHolders
    case cancelled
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

        public init(
            fetchHeads: @escaping @Sendable (String, UUID?) async -> [HydrangeaHead]?,
            fetchManifests: @escaping @Sendable (String, UUID, [String]) async -> [String: Data],
            fetchShards: @escaping @Sendable (String, UUID, [String]) async -> [String: Data],
            transportClass: @escaping @Sendable (String) async -> TransportClass = { _ in .direct }
        ) {
            self.fetchHeads = fetchHeads
            self.fetchManifests = fetchManifests
            self.fetchShards = fetchShards
            self.transportClass = transportClass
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

    /// One in-flight sync per stream key (reserve synchronously before any await).
    private var inFlight: Set<HydrangeaStreamKey> = []
    private var activeCount = 0
    private struct PeerProjectObservation: Sendable {
        var heads: [HydrangeaStreamKey: HydrangeaHead]
        var observedAt: Date
        var conflictedKeys: Set<HydrangeaStreamKey>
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
    private var deferredAwaitingDirect: Set<HydrangeaStreamKey> = []
    private var ownersByStream: [HydrangeaStreamKey: String] = [:]
    private var declinedNotAssigned: Set<HydrangeaStreamKey> = []
    private var deferredForDiskCap: [HydrangeaStreamKey: HydrangeaDiskCapDeferral] = [:]
    private var deferredBulk: Set<HydrangeaStreamKey> = []
    /// Chains whose payload landed but whose holding-ledger write failed. The head is deliberately
    /// *not* advanced for these, so the next reconcile sees the chain as still behind and retries
    /// the whole admit → write → advance sequence.
    private var deferredLedgerWrite: Set<HydrangeaStreamKey> = []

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
            for head in heads
            where peerObservations[peer]?.projects[head.key.projectUUID]?
                .conflictedKeys.contains(head.key) != true
            {
                await syncChainIfNeeded(to: head, holders: [peer] + peers.filter { $0 != peer })
            }
        }
    }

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

    /// Fetches fresh, project-scoped head state at the eviction decision edge. The caller must
    /// re-check connectivity immediately before acting on the returned set.
    public func confirmedHolders(
        projectUUID: UUID, heads: [HydrangeaStreamKey: HydrangeaHead],
        among candidates: Set<String>,
        deadline: TimeInterval = HydrangeaSyncCoordinator.defaultConfirmationDeadline
    ) async -> Set<String> {
        guard !heads.isEmpty,
            heads.keys.allSatisfy({ $0.projectUUID == projectUUID })
        else { return [] }

        var confirmed = Set<String>()
        for peer in candidates.sorted() {
            guard !Task.isCancelled,
                let reply = await fetchHeadsWithin(
                    deadline, peer: peer, projectUUID: projectUUID)
            else { continue }
            replacePeerProjectHeads(
                reply, peer: peer, projectUUID: projectUUID, observedAt: Date())
            guard let observation = peerObservations[peer], observation.connected,
                let project = observation.projects[projectUUID],
                project.conflictedKeys.isEmpty
            else { continue }
            let replyKeys = reply.filter { $0.key.projectUUID == projectUUID }.map(\.key)
            guard Set(replyKeys).count == replyKeys.count else { continue }
            let holdsAll = heads.allSatisfy { key, expected in
                guard let reported = project.heads[key] else { return false }
                return Self.sameHeadIdentity(reported, expected)
            }
            if holdsAll { confirmed.insert(peer) }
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
        if deferredForDiskCap[head.key] != nil {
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
                !project.conflictedKeys.contains(head.key),
                let peerHead = project.heads[head.key]
            else { return false }
            return peerHead.ownerGeneration > head.ownerGeneration
                || (peerHead.ownerGeneration == head.ownerGeneration
                    && peerHead.snapshotSeq >= head.snapshotSeq)
        }.count
        if deferredAwaitingDirect.contains(head.key) && ackCount < 2 {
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
    public func chainsAwaitingDirectLink() -> Set<HydrangeaStreamKey> { deferredAwaitingDirect }

    /// Placement declines are expected policy outcomes. The caller re-offers observed targets
    /// through `reconcile` after any roster or policy change.
    public func chainsDeclinedNotAssigned() -> Set<HydrangeaStreamKey> { declinedNotAssigned }

    /// Capacity failures remain retryable. Budget and storage changes trigger the caller's
    /// ordinary reconcile pass, which re-offers the retained peer-head state.
    public func chainsAwaitingDiskBudget() -> [HydrangeaStreamKey: HydrangeaDiskCapDeferral] {
        deferredForDiskCap
    }

    /// Chains too large for the bounded steady-state planner are left for explicit back-fill.
    public func chainsDeferredBulk() -> Set<HydrangeaStreamKey> { deferredBulk }

    /// Chains whose holding-ledger write failed after the payload landed. The head was not
    /// advanced, so the ordinary reconcile pass retries them like any other chain that is behind.
    public func chainsDeferredLedgerWrite() -> Set<HydrangeaStreamKey> { deferredLedgerWrite }

    /// What gossip says each peer holds (§8.2: heads are *state*) — the same input `durability`
    /// scores, exposed read-only for the Hydrangea Viewer's per-member rows. A peer absent here has
    /// simply never gossiped to us; that is "nothing reported", not "holds nothing".
    public func peerHeadState() -> [String: [HydrangeaStreamKey: HydrangeaHead]] {
        let now = Date()
        return peerObservations.reduce(into: [:]) { result, entry in
            let heads = entry.value.projects.values
                .filter {
                    now.timeIntervalSince($0.observedAt) <= Self.peerHeadObservationTTL
                }
                .reduce(into: [HydrangeaStreamKey: HydrangeaHead]()) { partial, project in
                    partial.merge(project.heads) { _, new in new }
                }
            if !heads.isEmpty { result[entry.key] = heads }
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
    }

    private var retainedRootBlockReasons: [HydrangeaStreamKey: RetainedRootBlock] = [:]

    /// Streams whose incoming head carried a retention claim this member could not make good on,
    /// and so did not adopt. Read-only and visible on purpose: "we are behind because a retained
    /// root is missing" is a different operational fact from "we are behind", and silently
    /// looking stale is how a lost retained segment stays unnoticed until someone needs it.
    /// A key clears the moment a later pass adopts that stream's head.
    public func retainedRootBlocks() -> [HydrangeaStreamKey: RetainedRootBlock] {
        retainedRootBlockReasons
    }

    // MARK: - Chain sync

    private func recordPeerHead(_ head: HydrangeaHead, peer: String) {
        var peerObservation = peerObservations[peer] ?? PeerObservation()
        var project = peerObservation.projects[head.key.projectUUID]
            ?? PeerProjectObservation(heads: [:], observedAt: Date(), conflictedKeys: [])
        let current = project.heads[head.key]
        let advances = current.map {
            head.ownerGeneration > $0.ownerGeneration
                || (head.ownerGeneration == $0.ownerGeneration && head.snapshotSeq > $0.snapshotSeq)
        } ?? true
        if advances { project.heads[head.key] = head }
        project.observedAt = Date()
        peerObservation.projects[head.key.projectUUID] = project
        peerObservations[peer] = peerObservation
    }

    private func replacePeerProjectHeadsImpl(
        _ heads: [HydrangeaHead], peer: String, projectUUID: UUID, observedAt: Date
    ) {
        var peerObservation = peerObservations[peer] ?? PeerObservation()
        let previous = peerObservation.projects[projectUUID]
        var replacement: [HydrangeaStreamKey: HydrangeaHead] = [:]
        var conflicts = Set<HydrangeaStreamKey>()
        for head in heads where head.key.projectUUID == projectUUID {
            if replacement[head.key] != nil {
                conflicts.insert(head.key)
                continue
            }
            if let old = previous?.heads[head.key], Self.samePosition(old, head),
                old.manifestID != head.manifestID
            {
                conflicts.insert(head.key)
            }
            replacement[head.key] = head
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
        lhs.key == rhs.key && lhs.ownerGeneration == rhs.ownerGeneration
            && lhs.snapshotSeq == rhs.snapshotSeq
    }

    /// Exact custody identity deliberately ignores `keyMissing`: a keyless peer can still hold
    /// and serve the exact encrypted closure.
    private static func sameHeadIdentity(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        samePosition(lhs, rhs) && lhs.manifestID == rhs.manifestID
            && lhs.retention == rhs.retention
    }

    private func syncChainIfNeeded(to target: HydrangeaHead, holders: [String]) async {
        let key = target.key
        // §10 fencing at the door: a target at or below our head is nothing to do; a
        // stale-generation target must never advance us.
        if let local = await store.heads(projectUUID: key.projectUUID)[key] {
            let ahead =
                target.ownerGeneration > local.ownerGeneration
                || (target.ownerGeneration == local.ownerGeneration
                    && target.snapshotSeq > local.snapshotSeq)
            guard ahead else { return }
        }
        // Mirroring requires the project key: chain walking decrypts manifests to find
        // parents (§8.2 step 2). A keyless member reports `keyMissing` via gossip instead.
        guard keyProvider(key.projectUUID) != nil else { return }
        guard activeCount < maxConcurrentChains, !inFlight.contains(key) else { return }
        inFlight.insert(key)
        activeCount += 1
        await runChainSync(target: target, holders: holders)
        inFlight.remove(key)
        activeCount -= 1
    }

    private func runChainSync(target: HydrangeaHead, holders: [String]) async {
        await store.withProjectActivity(project: target.key.projectUUID) { [self] in
            await runChainSyncWithActivity(target: target, holders: holders)
        }
    }

    private func runChainSyncWithActivity(target: HydrangeaHead, holders: [String]) async {
        let projectUUID = target.key.projectUUID
        guard let key = keyProvider(projectUUID) else { return }
        let crypto = HydrangeaCrypto(projectKey: key)

        guard let owner = await preflightOwner(
            target: target, crypto: crypto, holders: holders)
        else { return }
        let decision = await holdDecision(projectUUID, owner.ownerDeviceID)
        switch decision {
        case .notAssigned:
            declinedNotAssigned.insert(target.key)
            return
        case .unknown:
            return
        case .owner, .pinned, .replica:
            break
        }

        let preflight = await preflightSegment(
            from: target, projectUUID: projectUUID, crypto: crypto, holders: holders,
            targetSeed: owner.targetSeed)
        let segment: [SteadyManifestEntry]
        switch preflight {
        case .ready(let entries):
            segment = entries
        case .deferredBulk:
            deferredBulk.insert(target.key)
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
            deferredAwaitingDirect.insert(target.key)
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
            declinedNotAssigned.remove(target.key)
            deferredForDiskCap.removeValue(forKey: target.key)
            deferredBulk.remove(target.key)
        } else {
            switch await capacityAdmission(plan) {
            case .admitted(let admitted):
                reservation = admitted
                declinedNotAssigned.remove(target.key)
                deferredForDiskCap.removeValue(forKey: target.key)
                deferredBulk.remove(target.key)
            case .deferredDiskCap(let requiredBytes, let availableBytes):
                deferredForDiskCap[target.key] = HydrangeaDiskCapDeferral(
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
                retention, target: target, crypto: crypto, holders: holders)
            else {
                if let reservation { await store.release(reservation) }
                return
            }
        }
        retainedRootBlockReasons.removeValue(forKey: target.key)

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
            deferredAwaitingDirect.insert(target.key)
            if let reservation { await store.release(reservation) }
            return
        case .unavailable:
            if let reservation { await store.release(reservation) }
            return
        case .complete:
            deferredAwaitingDirect.remove(target.key)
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
            deferredLedgerWrite.remove(target.key)
        } catch {
            deferredLedgerWrite.insert(target.key)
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

    private struct OwnerPreflight: Sendable {
        let ownerDeviceID: String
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
        if let cached = ownersByStream[target.key] {
            return OwnerPreflight(ownerDeviceID: cached, targetSeed: nil)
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
            manifest.snapshotSeq == target.snapshotSeq
        else { return nil }
        ownersByStream[target.key] = manifest.ownerDeviceID
        return OwnerPreflight(
            ownerDeviceID: manifest.ownerDeviceID, targetSeed: (blob, wasHeld))
    }

    private func preflightSegment(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto,
        holders: [String], targetSeed: (blob: Data, held: Bool)?
    ) async -> SteadyPreflight {
        var segment: [SteadyManifestEntry] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        var ciphertextBytes: UInt64 = 0
        let honestLocalHead = await store.heads(projectUUID: projectUUID)[head.key]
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

    private func relayPreflight(
        segment: [SteadyManifestEntry], missingShardIDs: Set<String>,
        projectUUID: UUID, holders: [String]
    ) async -> SteadyRelayPreflight {
        var remaining = missingShardIDs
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
        let deferred = segment.contains { entry in
            entry.manifest.shards.contains { remaining.contains($0.id) }
                && Self.payloadBytes(entry.manifest) > relayPayloadLimit
        }
        return deferred ? .deferred : .ready(prefetched)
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
        holders: [String]
    ) async -> Bool {
        let projectUUID = target.key.projectUUID
        var closures: [(root: String, entries: [(id: String, manifest: HydrangeaManifest)])] = []
        var declared = Set<String>()

        // (a) every advertised retained-root manifest closure.
        for root in retention.retainedRestoreRoots {
            let id = root.manifestID
            guard !id.isEmpty, declared.insert(id).inserted else {
                return block(target.key, .malformedRoot(id))
            }
            let rootHead = HydrangeaHead(
                key: target.key, manifestID: id, ownerGeneration: root.ownerGeneration,
                snapshotSeq: root.snapshotSeq)
            guard let closure = await fetchSegment(
                from: rootHead, projectUUID: projectUUID, crypto: crypto, holders: holders)
            else { return block(target.key, .rootUnavailable(id)) }
            closures.append((id, closure))
        }

        // (b) every shard in those closures. §8.4 applies to a root's payload as much as to a
        // chain's: a relay-only path defers (and retries on reconcile) rather than failing.
        for closure in closures {
            switch await holdShards(
                of: closure.entries, projectUUID: projectUUID, holders: holders)
            {
            case .deferred:
                deferredAwaitingDirect.insert(target.key)
                return block(target.key, .rootAwaitingDirectLink(closure.root))
            case .unavailable:
                return block(target.key, .rootShardsUnavailable(closure.root))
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

    private func block(_ key: HydrangeaStreamKey, _ reason: RetainedRootBlock) -> Bool {
        retainedRootBlockReasons[key] = reason
        return false
    }

    /// Walk `parentManifest` links from `head` until we reach a manifest we hold (or the chain
    /// start), persisting each fetched manifest blob with a verified put and collecting the
    /// missing segment newest→oldest. Nil means no holder could complete the walk.
    private func fetchSegment(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto, holders: [String]
    ) async -> [(id: String, manifest: HydrangeaManifest)]? {
        var segment: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        let honestLocalHead = await store.heads(projectUUID: projectUUID)[head.key]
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

    /// Fetch `ids` with fallthrough across holders (batched per holder; ≤256-id batching is
    /// the wire adapter's concern). Returns true iff every shard landed verified.
    private func fetchShardsRemaining(
        _ ids: [String], projectUUID: UUID, holders: [String]
    ) async -> [String] {
        var remaining = ids
        for holder in holders {
            guard !Task.isCancelled else { return remaining }
            guard !remaining.isEmpty else { break }
            let served = await transport.fetchShards(holder, projectUUID, remaining)
            var still: [String] = []
            for id in remaining {
                if let blob = served[id],
                    (try? await store.putShard(
                        ciphertext: blob, expectedID: id, projectUUID: projectUUID)) != nil
                {
                    continue
                }
                still.append(id)
            }
            remaining = still
        }
        return remaining
    }

    // MARK: - Explicit back-fill

    private struct BackfillCandidate: Sendable {
        let peer: String
        let transportClass: TransportClass
        let heads: [HydrangeaStreamKey: HydrangeaHead]
        let conflictedKeys: Set<HydrangeaStreamKey>
    }

    private struct BackfillManifestEntry: Sendable {
        let id: String
        let manifest: HydrangeaManifest
        let stream: HydrangeaStreamKey
    }

    private struct BackfillClosure: Sendable {
        let head: HydrangeaHead
        let entries: [BackfillManifestEntry]  // newest to oldest
    }

    private enum BackfillShardOutcome {
        case complete
        case deferred(HydrangeaDirectLinkRequirement)
    }

    /// Lease-assumed entry: the caller must hold this project's store activity lease.
    func prepareRestoreWithActivity(
        projectUUID: UUID, sessionID: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        try Self.checkCancellation()
        progress(.discoveringHeads)
        let peers = try await refreshCandidateHeads(
            projectUUID: projectUUID, candidates: candidates)
        let localHeads = await store.heads(projectUUID: projectUUID)
        let worktreeKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
        guard let worktreeHead = try selectCurrentHead(
            for: worktreeKey, localHeads: localHeads, candidates: peers)
        else { return .nothingToRestore }

        let wantedKeys = [
            HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: sessionID),
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .nativeTranscript, sessionID: sessionID),
        ]
        var selected = [worktreeKey: worktreeHead]
        for key in wantedKeys {
            if let head = try selectCurrentHead(
                for: key, localHeads: localHeads, candidates: peers)
            {
                selected[key] = head
            }
        }
        return try await executeBackfill(
            projectUUID: projectUUID, selectedHeads: selected, localHeads: localHeads,
            candidates: peers, restoreKey: worktreeKey,
            requestedManifestID: manifestID, progress: progress)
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
        let localHeads = await store.heads(projectUUID: projectUUID)
        var keys = Set(localHeads.keys)
        for peer in peers { keys.formUnion(peer.heads.keys) }
        var selected: [HydrangeaStreamKey: HydrangeaHead] = [:]
        for key in keys where key.projectUUID == projectUUID {
            if let head = try selectCurrentHead(
                for: key, localHeads: localHeads, candidates: peers)
            {
                selected[key] = head
            }
        }
        guard !selected.isEmpty else { return .nothingToRestore }
        let restoreKey = selected.keys
            .filter { $0.stream == .worktreeSnapshot }
            .sorted(by: Self.streamKeyLessThan).last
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

    private func selectCurrentHead(
        for key: HydrangeaStreamKey,
        localHeads: [HydrangeaStreamKey: HydrangeaHead], candidates: [BackfillCandidate]
    ) throws -> HydrangeaHead? {
        if candidates.contains(where: { $0.conflictedKeys.contains(key) }) {
            throw HydrangeaBackfillError.conflictingHeads(key)
        }
        var contenders: [HydrangeaHead] = []
        if let local = localHeads[key] { contenders.append(local) }
        contenders += candidates.compactMap { $0.heads[key] }
        guard let newest = contenders.max(by: { Self.headIsBehind($0, $1) }) else {
            return nil
        }
        let peersAtPosition = contenders.filter { Self.samePosition($0, newest) }
        guard peersAtPosition.allSatisfy({ Self.sameHeadIdentity($0, newest) }) else {
            throw HydrangeaBackfillError.conflictingHeads(key)
        }
        if let local = localHeads[key], Self.sameHeadIdentity(local, newest) { return local }
        return newest
    }

    private func executeBackfill(
        projectUUID: UUID, selectedHeads: [HydrangeaStreamKey: HydrangeaHead],
        localHeads: [HydrangeaStreamKey: HydrangeaHead], candidates: [BackfillCandidate],
        restoreKey: HydrangeaStreamKey?, requestedManifestID: String?,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaBackfillPreparation {
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        var closures: [BackfillClosure] = []
        var discoveredCounts: [HydrangeaStreamKey: Int] = [:]
        var restoreReachable = requestedManifestID == nil

        for head in selectedHeads.values.sorted(by: Self.headLessThan) {
            try Self.checkCancellation()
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
                        ownerGeneration: root.ownerGeneration, snapshotSeq: root.snapshotSeq)
                    let closure = try await walkBackfillChain(
                        from: rootHead, projectUUID: projectUUID, crypto: crypto,
                        candidates: orderedCandidates(candidates, claiming: head),
                        honestLocalHead: nil,
                        discovered: discoveredCounts[head.key, default: 0], progress: progress)
                    discoveredCounts[head.key] = closure.discovered
                    closures.append(BackfillClosure(head: rootHead, entries: closure.entries))
                    if head.key == restoreKey,
                        closure.entries.contains(where: { $0.id == requestedManifestID })
                    {
                        restoreReachable = true
                    }
                }
            }

            let mustProveOlderLocator = head.key == restoreKey && requestedManifestID != nil
            let closure = try await walkBackfillChain(
                from: head, projectUUID: projectUUID, crypto: crypto,
                candidates: orderedCandidates(candidates, claiming: head),
                honestLocalHead: mustProveOlderLocator ? nil : localHeads[head.key],
                discovered: discoveredCounts[head.key, default: 0], progress: progress)
            discoveredCounts[head.key] = closure.discovered
            closures.append(BackfillClosure(head: head, entries: closure.entries))
            if head.key == restoreKey,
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
            selectedHeads: Array(selectedHeads.values), progress: progress)
        {
        case .deferred(let requirement):
            deferredAwaitingDirect.formUnion(requirement.streams)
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
        let advances = selectedHeads.values.filter { candidate in
            guard let local = localHeads[candidate.key] else { return true }
            return Self.headIsBehind(local, candidate)
        }.sorted { lhs, rhs in
            if lhs.key == restoreKey { return false }
            if rhs.key == restoreKey { return true }
            return Self.headLessThan(lhs, rhs)
        }
        for head in advances {
            try Self.checkCancellation()
            do {
                try await store.advanceHead(head)
            } catch HydrangeaStoreError.staleHead(let current, _) {
                if Self.samePosition(current, head), !Self.sameHeadIdentity(current, head) {
                    throw HydrangeaBackfillError.conflictingHeads(head.key)
                }
                // A concurrent monotonic winner is already at-or-past this target.
            }
        }
        deferredAwaitingDirect.subtract(selectedHeads.keys)
        progress(.materializing)

        let locator: String
        if let requestedManifestID {
            locator = requestedManifestID
        } else if let restoreKey, let head = selectedHeads[restoreKey] {
            locator = head.manifestID
        } else {
            locator = selectedHeads.values.sorted(by: Self.headLessThan).last!.manifestID
        }
        return .ready(manifestID: locator)
    }

    private func walkBackfillChain(
        from head: HydrangeaHead, projectUUID: UUID, crypto: HydrangeaCrypto,
        candidates: [BackfillCandidate], honestLocalHead: HydrangeaHead?, discovered: Int,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> (entries: [BackfillManifestEntry], discovered: Int) {
        var entries: [BackfillManifestEntry] = []
        var cursor: String? = head.manifestID
        var childPosition: (UInt64, UInt64)?
        var seen = Set<String>()
        var count = discovered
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
                childPosition.map({
                    (manifest.ownerGeneration, manifest.snapshotSeq) < $0
                }) ?? (
                    manifest.ownerGeneration == head.ownerGeneration
                        && manifest.snapshotSeq == head.snapshotSeq
                )
            else { throw HydrangeaBackfillError.manifestNotReachable(id) }
            entries.append(BackfillManifestEntry(id: id, manifest: manifest, stream: head.key))
            count += 1
            progress(.discoveringManifests(stream: head.key, discovered: count))
            if honestLocalHead?.manifestID == id { break }
            childPosition = (manifest.ownerGeneration, manifest.snapshotSeq)
            cursor = manifest.parentManifest
        }
        return (entries, count)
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

        let headsByKey = Dictionary(uniqueKeysWithValues: selectedHeads.map { ($0.key, $0) })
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
                    streams: Set(deferredEntries.map(\.stream)),
                    largestDeferredPayloadBytes: deferredEntries
                        .map { Self.payloadBytes($0.manifest) }.max() ?? 0))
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
        headsByKey: [HydrangeaStreamKey: HydrangeaHead],
        candidates: [BackfillCandidate], transportClass: TransportClass,
        remaining initialRemaining: Set<String>, projectUUID: UUID, completed initialCompleted: Int,
        total: Int, progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> (remaining: Set<String>, completed: Int) {
        var remaining = initialRemaining
        var completed = initialCompleted
        for entry in entries {
            try Self.checkCancellation()
            guard let head = headsByKey[entry.stream] else { continue }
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
        _ candidates: [BackfillCandidate], claiming head: HydrangeaHead
    ) -> [BackfillCandidate] {
        candidates.sorted { lhs, rhs in
            let left = candidateRank(lhs, claiming: head)
            let right = candidateRank(rhs, claiming: head)
            return left == right ? lhs.peer < rhs.peer : left < right
        }
    }

    private func candidateRank(_ candidate: BackfillCandidate, claiming head: HydrangeaHead) -> Int {
        let claims = !candidate.conflictedKeys.contains(head.key)
            && candidate.heads[head.key].map { Self.sameHeadIdentity($0, head) } == true
        return (candidate.transportClass == .direct ? 0 : 2) + (claims ? 0 : 1)
    }

    private static func headIsBehind(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        (lhs.ownerGeneration, lhs.snapshotSeq) < (rhs.ownerGeneration, rhs.snapshotSeq)
    }

    private static func headLessThan(_ lhs: HydrangeaHead, _ rhs: HydrangeaHead) -> Bool {
        if streamKeyLessThan(lhs.key, rhs.key) { return true }
        if streamKeyLessThan(rhs.key, lhs.key) { return false }
        if headIsBehind(lhs, rhs) { return true }
        if headIsBehind(rhs, lhs) { return false }
        return lhs.manifestID < rhs.manifestID
    }

    private static func streamKeyLessThan(
        _ lhs: HydrangeaStreamKey, _ rhs: HydrangeaStreamKey
    ) -> Bool {
        (lhs.stream.rawValue, lhs.sessionID ?? "") < (rhs.stream.rawValue, rhs.sessionID ?? "")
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
