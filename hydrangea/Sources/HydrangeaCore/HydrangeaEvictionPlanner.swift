import Foundation

/// A complete, point-in-time inventory of the projects and sessions known to the app. The
/// destructive policy consumes this Core-owned value so an unavailable Node/app inventory can
/// only fail closed.
public struct HydrangeaStorageInventorySnapshot: Sendable, Equatable {
    public struct Session: Sendable, Equatable {
        public let sessionID: String
        public let projectUUID: UUID
        public let isOpen: Bool
        public let lastActiveAt: Date?

        public init(
            sessionID: String, projectUUID: UUID, isOpen: Bool, lastActiveAt: Date?
        ) {
            self.sessionID = sessionID
            self.projectUUID = projectUUID
            self.isOpen = isOpen
            self.lastActiveAt = lastActiveAt
        }
    }

    public let capturedAt: Date
    public let isComplete: Bool
    public let ownedProjectUUIDs: Set<UUID>
    public let openProjectUUIDs: Set<UUID>
    public let sessions: [Session]
    /// Projects whose content this device holds because something durable here *tenants* it: a
    /// live Project row, a materialized namespace binding, a nonterminal acquisition journal, or
    /// a registered applied-pin marker. Tenancy is not a placement decision and not an activity
    /// signal — it is user data that happens to live in the shard store, so it is refused as an
    /// eviction candidate outright rather than weighed against age, pressure, or replica cover.
    ///
    /// Appended with a default so a legacy complete inventory still compiles, but every
    /// production producer derives it explicitly; only tests and old embedders may rely on empty.
    public let tenantedProjectUUIDs: Set<UUID>

    public init(
        capturedAt: Date,
        isComplete: Bool,
        ownedProjectUUIDs: Set<UUID>,
        openProjectUUIDs: Set<UUID>,
        sessions: [Session],
        tenantedProjectUUIDs: Set<UUID> = []
    ) {
        self.capturedAt = capturedAt
        self.isComplete = isComplete
        self.ownedProjectUUIDs = ownedProjectUUIDs
        self.openProjectUUIDs = openProjectUUIDs
        self.sessions = sessions
        self.tenantedProjectUUIDs = tenantedProjectUUIDs
    }
}

public enum HydrangeaEvictionCandidateReason: String, Sendable, Equatable {
    case graceElapsed
    case capPressure
}

public enum HydrangeaEvictionKeepReason: String, Sendable, Equatable {
    case protectedOpen
    case protectedRecent
    case protectedUnknownActivity
    case inventoryUnavailable
    case inventoryIncomplete
    /// A durable local tenancy claims this project (§7.2). Tested before every activity, holder,
    /// and replica-cover question, because none of those can make user data collectable.
    case tenanted
    case decisionPinned
    case decisionReplica
    case decisionUnknown
    case ledgerAbsent
    case ledgerUnreadable
    case headsUnreadable
    case headsEmpty
    case replicaSetUnknown
    case replicaSetEmpty
    case graceNotElapsed
    /// Owner-held data never ages into eviction. It is eligible only while the storage budget is
    /// over cap or under disk pressure, because a valid owner ledger intentionally has no
    /// `unassignedSince` timestamp.
    case ownerNotUnderPressure
    case confirmationInsufficient
    case confirmationDisconnected
    case projectBusy
    case headsChanged
    case projectMissing
}

/// One writer lane's independent confirmation requirement. Lanes are never folded together before
/// they are tested — peers that confirm writer A's lane prove nothing about writer B's — so the
/// planner hands back one requirement per live lane and no aggregate to test against.
public struct HydrangeaEvictionLaneRequirement: Sendable, Equatable {
    /// How many *other* devices must confirm this exact lane before the project may be dropped.
    public let required: Int
    /// Peers worth polling for this lane: its own placement set plus the project's verified
    /// owners, restricted to connected peers and never including this device. This is a poll
    /// list, not a decision — every reply is still counted lane by lane against `required`.
    public let confirmationCandidates: Set<String>

    public init(required: Int, confirmationCandidates: Set<String>) {
        self.required = required
        self.confirmationCandidates = confirmationCandidates
    }
}

public enum HydrangeaEvictionVerdict: Sendable, Equatable {
    case candidate(
        lanes: [HydrangeaStoredHeadKey: HydrangeaEvictionLaneRequirement],
        reason: HydrangeaEvictionCandidateReason
    )
    case keep(HydrangeaEvictionKeepReason)
}

public struct HydrangeaEvictionPassReport: Sendable, Equatable {
    public struct Kept: Sendable, Equatable {
        public let projectUUID: UUID
        public let reason: HydrangeaEvictionKeepReason

        public init(projectUUID: UUID, reason: HydrangeaEvictionKeepReason) {
            self.projectUUID = projectUUID
            self.reason = reason
        }
    }

    public struct Evicted: Sendable, Equatable {
        public let projectUUID: UUID
        public let bytesFreed: UInt64

        public init(projectUUID: UUID, bytesFreed: UInt64) {
            self.projectUUID = projectUUID
            self.bytesFreed = bytesFreed
        }
    }

    public struct Failure: Sendable, Equatable {
        public let projectUUID: UUID?
        public let message: String

        public init(projectUUID: UUID?, message: String) {
            self.projectUUID = projectUUID
            self.message = message
        }
    }

    public let inspected: [UUID]
    public let kept: [Kept]
    public let evicted: Evicted?
    public let errors: [Failure]

    public init(
        inspected: [UUID] = [],
        kept: [Kept] = [],
        evicted: Evicted? = nil,
        errors: [Failure] = []
    ) {
        self.inspected = inspected
        self.kept = kept
        self.evicted = evicted
        self.errors = errors
    }
}

/// Pure, conservative eligibility policy for whole-project eviction. Unknown inventory,
/// ownership, heads, replica placement, or activity always returns `keep`. Owner-held projects do
/// not use the unassigned grace clock: they become candidates only under cap or disk pressure.
public enum HydrangeaEvictionPlanner {
    public static let recencyWindow: TimeInterval = 14 * 24 * 3600
    public static let graceInterval: TimeInterval = 14 * 24 * 3600

    public struct Candidate: Sendable {
        public let projectUUID: UUID
        public let decision: HydrangeaHoldDecision
        public let ledgerState: HydrangeaHoldingLedgerState
        public let headsDigest: String?
        public let headCount: Int
        public let knownOwners: Set<String>
        public let connectedPeers: Set<String>
        public let inventory: HydrangeaStorageInventorySnapshot?
        public let overCap: Bool
        public let diskPressure: Bool
        /// Required, not optional: the self identity is what excludes this device from its own
        /// confirmation round and what proves we are assigned to hold the project. A nil here
        /// silently disabled both checks.
        public let selfDeviceID: String
        public let now: Date
        /// The placement set of every live writer lane, keyed by that lane. This is the only
        /// placement input the planner decides on: lanes are independent, so a lane missing here
        /// is unknown placement and keeps the project.
        public let replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]?

        /// Diagnostic only. The union across lanes is never a decision input — it would let one
        /// well-placed lane vouch for a lane that is placed nowhere — so nothing in `evaluate`
        /// reads it. Log it, do not test it.
        public var laneReplicaSetSupersetForDiagnostics: Set<String>? {
            replicaSetsByLane.map { lanes in
                lanes.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            }
        }

        @available(
            *, deprecated,
            message: """
                Eviction decides per writer lane. Populate `replicaSetsByLane` instead; this \
                union is diagnostic and is never read by `evaluate`.
                """
        )
        public var replicaSet: Set<String>? { laneReplicaSetSupersetForDiagnostics }

        public init(
            projectUUID: UUID,
            decision: HydrangeaHoldDecision,
            ledgerState: HydrangeaHoldingLedgerState,
            headsDigest: String?,
            headCount: Int,
            knownOwners: Set<String>,
            connectedPeers: Set<String>,
            inventory: HydrangeaStorageInventorySnapshot?,
            overCap: Bool,
            diskPressure: Bool = false,
            selfDeviceID: String,
            now: Date,
            replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]?
        ) {
            self.projectUUID = projectUUID
            self.decision = decision
            self.ledgerState = ledgerState
            self.headsDigest = headsDigest
            self.headCount = headCount
            self.knownOwners = knownOwners
            self.connectedPeers = connectedPeers
            self.inventory = inventory
            self.overCap = overCap
            self.diskPressure = diskPressure
            self.selfDeviceID = selfDeviceID
            self.now = now
            self.replicaSetsByLane = replicaSetsByLane
        }
    }

    /// A project the user deleted locally: absent from a *complete* inventory even though this
    /// device is one of its verified owners. Nothing else ever reclaims such a directory, so its
    /// decision is downgraded to `.notAssigned` and its ledger moves to `.unassigned`, which starts
    /// the grace clock and subjects it to the ordinary grace-or-pressure plus holder-confirmation
    /// path. Only an `.owner` decision is downgraded — a replica or pinned obligation for someone
    /// else's chain still holds even after we delete our own copy.
    public static func decisionForRelinquishedProject(
        _ decision: HydrangeaHoldDecision,
        projectUUID: UUID,
        inventory: HydrangeaStorageInventorySnapshot?,
        knownOwners: Set<String>,
        selfDeviceID: String
    ) -> HydrangeaHoldDecision {
        guard decision == .owner,
              let inventory,
              inventory.isComplete,
              !inventory.ownedProjectUUIDs.contains(projectUUID),
              knownOwners.contains(selfDeviceID)
        else { return decision }
        return .notAssigned
    }

    public static func evaluate(_ candidate: Candidate) -> HydrangeaEvictionVerdict {
        guard let inventory = candidate.inventory else { return .keep(.inventoryUnavailable) }
        guard inventory.isComplete else { return .keep(.inventoryIncomplete) }
        guard !inventory.ownedProjectUUIDs.isEmpty || !inventory.sessions.isEmpty
                || !inventory.openProjectUUIDs.isEmpty
        else { return .keep(.inventoryUnavailable) }
        // §7.2: tenancy is checked the instant the inventory is known to be complete, ahead of
        // every activity, holder, and replica-cover question below. A tenanted project is user
        // data this device is keeping on purpose; letting it reach the placement logic would let
        // "well covered elsewhere" or "idle for fourteen days" argue for deleting it.
        guard !inventory.tenantedProjectUUIDs.contains(candidate.projectUUID) else {
            return .keep(.tenanted)
        }

        let sessions = inventory.sessions.filter { $0.projectUUID == candidate.projectUUID }
        if inventory.openProjectUUIDs.contains(candidate.projectUUID)
            || sessions.contains(where: \.isOpen)
        {
            return .keep(.protectedOpen)
        }
        if sessions.contains(where: { $0.lastActiveAt == nil }) {
            return .keep(.protectedUnknownActivity)
        }
        if sessions.contains(where: {
            guard let lastActiveAt = $0.lastActiveAt else { return false }
            return lastActiveAt.addingTimeInterval(recencyWindow) > candidate.now
        }) {
            return .keep(.protectedRecent)
        }

        let decision = decisionForRelinquishedProject(
            candidate.decision,
            projectUUID: candidate.projectUUID,
            inventory: inventory,
            knownOwners: candidate.knownOwners,
            selfDeviceID: candidate.selfDeviceID)

        switch decision {
        case .pinned: return .keep(.decisionPinned)
        case .replica: return .keep(.decisionReplica)
        case .unknown: return .keep(.decisionUnknown)
        case .owner, .notAssigned: break
        }

        let ledger: HydrangeaHoldingLedger
        switch candidate.ledgerState {
        case .absent: return .keep(.ledgerAbsent)
        case .unreadable: return .keep(.ledgerUnreadable)
        case .present(let value): ledger = value
        }
        // Reconciliation initializes a legacy absent ledger as `.unknown`. Keep that project for
        // the current pass; the next reconciliation may transition it to a trusted reason.
        guard ledger.holdingReason != .unknown else { return .keep(.ledgerAbsent) }

        guard candidate.headsDigest != nil else { return .keep(.headsUnreadable) }
        guard candidate.headCount > 0 else { return .keep(.headsEmpty) }
        guard let replicaSetsByLane = candidate.replicaSetsByLane,
            replicaSetsByLane.count == candidate.headCount,
            !replicaSetsByLane.keys.contains(where: {
                HydrangeaStoredHeadKey.isWriterDiscriminated($0.streamKey)
                    && $0.writerDeviceID == nil
            })
        else { return .keep(.replicaSetUnknown) }
        guard replicaSetsByLane.values.allSatisfy({ !$0.isEmpty })
        else { return .keep(.replicaSetEmpty) }
        // Placement itself assigned any live lane to us. Whatever the folded project decision
        // says, a member of even one lane's replica set never drops the whole project.
        guard !replicaSetsByLane.values.contains(where: { $0.contains(candidate.selfDeviceID) })
        else { return .keep(.decisionReplica) }

        let pressure = candidate.overCap || candidate.diskPressure
        let reason: HydrangeaEvictionCandidateReason
        switch decision {
        case .owner:
            guard pressure else { return .keep(.ownerNotUnderPressure) }
            reason = .capPressure
        case .notAssigned:
            if pressure {
                reason = .capPressure
            } else {
                guard let unassignedSince = ledger.unassignedSince,
                      unassignedSince.addingTimeInterval(graceInterval) <= candidate.now
                else { return .keep(.graceNotElapsed) }
                reason = .graceElapsed
            }
        case .pinned, .replica, .unknown:
            preconditionFailure("hold decision was handled above")
        }

        // One requirement per lane, computed only from that lane's own placement set. Unioning the
        // lanes first and testing the union once would let confirmations of a well-replicated lane
        // stand in for a lane no peer holds, so the sets are never folded together here.
        var lanes: [HydrangeaStoredHeadKey: HydrangeaEvictionLaneRequirement] = [:]
        lanes.reserveCapacity(replicaSetsByLane.count)
        for (storedKey, laneSet) in replicaSetsByLane {
            var laneCandidates = laneSet.union(candidate.knownOwners)
                .intersection(candidate.connectedPeers)
            laneCandidates.remove(candidate.selfDeviceID)
            lanes[storedKey] = HydrangeaEvictionLaneRequirement(
                required: min(2, laneSet.count),
                confirmationCandidates: laneCandidates)
        }
        return .candidate(lanes: lanes, reason: reason)
    }
}
