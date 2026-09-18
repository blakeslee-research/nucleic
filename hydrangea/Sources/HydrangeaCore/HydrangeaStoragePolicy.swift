import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum HydrangeaStorageRole: String, Codable, Sendable, Equatable {
    case all
    case optimize
}

public enum HydrangeaHoldDecision: String, Codable, Sendable, Equatable {
    case owner
    case pinned
    case replica
    case notAssigned
    case unknown
}

/// The placement-relevant portion of one member's roster advertisement. Remaining bytes are
/// deliberately diagnostic only: placement consumes the bucket-independent acceptance boolean.
///
/// The two capability booleans are carried separately rather than pre-folded into a single
/// `pinned` flag: eligibility is `canMirror ∧ (allCopies ∨ accepts)` while pinning is
/// `eligible ∧ (alwaysOn ∨ allCopies)`, and folding them at the edge loses the distinction that
/// an always-on Optimized peer which has stopped accepting placements is *not* eligible.
public struct HydrangeaPlacementPeerAdvertisement: Sendable, Equatable, Hashable {
    public let deviceID: String
    public let canMirrorHydrangea: Bool
    /// The member advertises storage mode `.all`: it holds every project unconditionally, so it is
    /// eligible and pinned regardless of its acceptance boolean.
    public let allCopies: Bool
    /// The member advertises itself as always on. Pins an otherwise eligible member; on its own it
    /// never makes an Optimized member that declines placements eligible.
    public let alwaysOn: Bool
    public let acceptsNewPlacements: Bool
    /// Bucketed free capacity for diagnostics; never a placement weight or ordering input.
    public let advertisedRemainingBytes: UInt64?

    public init(
        deviceID: String,
        canMirrorHydrangea: Bool,
        allCopies: Bool,
        alwaysOn: Bool,
        acceptsNewPlacements: Bool,
        advertisedRemainingBytes: UInt64?
    ) {
        self.deviceID = deviceID
        self.canMirrorHydrangea = canMirrorHydrangea
        self.allCopies = allCopies
        self.alwaysOn = alwaysOn
        self.acceptsNewPlacements = acceptsNewPlacements
        self.advertisedRemainingBytes = advertisedRemainingBytes
    }

    /// §Placement: `eligible = canMirror ∧ (allCopies ∨ accepts)`.
    public var isPlacementEligible: Bool {
        canMirrorHydrangea && (allCopies || acceptsNewPlacements)
    }

    /// §Placement: `pinned = eligible ∧ (alwaysOn ∨ allCopies)`.
    public var isPinned: Bool {
        isPlacementEligible && (alwaysOn || allCopies)
    }
}

/// A deterministic placement roster. The digest excludes remaining-byte buckets so a diagnostic
/// capacity update cannot perturb placement identity or rendezvous results.
public struct HydrangeaPlacementRosterSnapshot: Sendable, Equatable {
    public let members: [HydrangeaPlacementPeerAdvertisement]
    public let rosterDigest: String

    public init(members: [HydrangeaPlacementPeerAdvertisement]) {
        self.members = members
        let canonical = members.sorted(by: Self.precedes).map { member in
            "\(member.deviceID.utf8.count):\(member.deviceID)"
                + (member.canMirrorHydrangea ? "1" : "0")
                + (member.allCopies ? "1" : "0")
                + (member.alwaysOn ? "1" : "0")
                + (member.acceptsNewPlacements ? "1" : "0")
        }.joined()
        rosterDigest = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func precedes(
        _ lhs: HydrangeaPlacementPeerAdvertisement,
        _ rhs: HydrangeaPlacementPeerAdvertisement
    ) -> Bool {
        if lhs.deviceID != rhs.deviceID { return lhs.deviceID < rhs.deviceID }
        if lhs.canMirrorHydrangea != rhs.canMirrorHydrangea {
            return !lhs.canMirrorHydrangea
        }
        if lhs.allCopies != rhs.allCopies { return !lhs.allCopies }
        if lhs.alwaysOn != rhs.alwaysOn { return !lhs.alwaysOn }
        // Remaining-byte buckets are deliberately absent: ordering feeds the roster digest, and a
        // diagnostic capacity change must not perturb placement identity.
        return !lhs.acceptsNewPlacements && rhs.acceptsNewPlacements
    }
}

/// Stateful production policy around the pure `HydrangeaPlacement` rendezvous primitive.
/// Verified manifest owners are writer devices, retained independently of roster updates. Each
/// writer gets its own placement calculation; unknown ownership and absent rosters fail closed
/// rather than trusting the sender of a head advertisement.
public actor HydrangeaStoragePolicy {
    /// This device's id, resolved at decision time rather than captured at construction. The
    /// service that owns this policy is built and warmed before the node has loaded the host
    /// identity, so an unresolved self is a normal early-lifetime state: every decision that
    /// needs it answers `.unknown` (or nil), which is the fail-closed shape — never a trap.
    private let resolveSelfDeviceID: @Sendable () -> String?
    private var roster: HydrangeaPlacementRosterSnapshot?
    private var ownersByProject: [UUID: Set<String>] = [:]

    public init(selfDeviceID: String) {
        self.init(resolvingSelfDeviceID: { selfDeviceID })
    }

    public init(resolvingSelfDeviceID: @escaping @Sendable () -> String?) {
        resolveSelfDeviceID = resolvingSelfDeviceID
    }

    public func replaceRoster(
        _ roster: HydrangeaPlacementRosterSnapshot,
        selfAdvertisement: HydrangeaPlacementPeerAdvertisement
    ) {
        let peers = roster.members.filter { $0.deviceID != selfAdvertisement.deviceID }
        self.roster = HydrangeaPlacementRosterSnapshot(members: peers + [selfAdvertisement])
    }

    public func currentRosterDigest() -> String? {
        roster?.rosterDigest
    }

    public func noteVerifiedOwner(projectUUID: UUID, ownerDeviceID: String) {
        guard !ownerDeviceID.isEmpty else { return }
        ownersByProject[projectUUID, default: []].insert(ownerDeviceID)
    }

    public func knownOwners(projectUUID: UUID) -> Set<String> {
        ownersByProject[projectUUID] ?? []
    }

    public func holdDecision(
        projectUUID: UUID,
        ownerDeviceID: String
    ) -> HydrangeaHoldDecision {
        guard let roster, let selfDeviceID = resolveSelfDeviceID() else { return .unknown }
        if selfDeviceID == ownerDeviceID { return .owner }

        let placementMembers = Self.placementMembers(from: roster.members)
        if placementMembers.contains(where: {
            $0.hostID == selfDeviceID && $0.alwaysOn
        }) {
            return .pinned
        }
        let replicas = HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID,
            members: placementMembers,
            ownerHostID: ownerDeviceID)
        return replicas.contains(selfDeviceID) ? .replica : .notAssigned
    }

    public func replicaSet(projectUUID: UUID, ownerDeviceID: String) -> Set<String>? {
        guard let roster else { return nil }
        return HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID,
            members: Self.placementMembers(from: roster.members),
            ownerHostID: ownerDeviceID)
    }

    /// The compatibility project-level answer folds every verified writer lane. Two orderings
    /// matter and both
    /// used to be wrong: unknown outranks everything (an absent roster cannot be answered even for
    /// a project we own), and a replica/pinned obligation for *another* owner's chain outranks our
    /// own ownership — otherwise eviction would treat a project we also mirror for someone else as
    /// freely owner-evictable.
    public func holdDecision(projectUUID: UUID) -> HydrangeaHoldDecision {
        let owners = knownOwners(projectUUID: projectUUID)
        guard !owners.isEmpty else { return .unknown }
        guard roster != nil, let selfDeviceID = resolveSelfDeviceID() else { return .unknown }

        let decisions = owners.filter { $0 != selfDeviceID }.map {
            holdDecision(projectUUID: projectUUID, ownerDeviceID: $0)
        }
        if decisions.contains(.unknown) { return .unknown }
        if !decisions.isEmpty, decisions.allSatisfy({ $0 == .pinned }) { return .pinned }
        if decisions.contains(.replica) || decisions.contains(.pinned) { return .replica }
        if owners.contains(selfDeviceID) { return .owner }
        return .notAssigned
    }

    public func replicaSet(projectUUID: UUID) -> Set<String>? {
        let owners = knownOwners(projectUUID: projectUUID)
        guard !owners.isEmpty, roster != nil else { return nil }
        // Conservative compatibility projection: whole-project callers inherit every writer's
        // independent placement obligation rather than selecting one writer as representative.
        return owners.reduce(into: Set<String>()) { result, owner in
            result.formUnion(replicaSet(projectUUID: projectUUID, ownerDeviceID: owner) ?? [])
        }
    }

    private static func placementMembers(
        from advertisements: [HydrangeaPlacementPeerAdvertisement]
    ) -> [HydrangeaPlacement.Member] {
        advertisements.compactMap { advertisement in
            guard advertisement.isPlacementEligible else { return nil }
            return HydrangeaPlacement.Member(
                hostID: advertisement.deviceID,
                canMirrorHydrangea: advertisement.canMirrorHydrangea,
                holdsProjectKey: advertisement.canMirrorHydrangea,
                alwaysOn: advertisement.isPinned)
        }
    }
}

public struct HydrangeaStorageBudgetSnapshot: Codable, Sendable, Equatable {
    public let bytesUsedTotal: UInt64
    public let bytesCountedAgainstCap: UInt64
    public let capBytes: UInt64?
    public let volumeFreeBytes: UInt64?
    public let effectiveRemainingBytes: UInt64
    public let advertisedRemainingBytes: UInt64
    public let acceptsNewPlacements: Bool
    public let overCap: Bool

    public init(
        bytesUsedTotal: UInt64,
        bytesCountedAgainstCap: UInt64,
        capBytes: UInt64?,
        volumeFreeBytes: UInt64?,
        effectiveRemainingBytes: UInt64,
        advertisedRemainingBytes: UInt64,
        acceptsNewPlacements: Bool,
        overCap: Bool
    ) {
        self.bytesUsedTotal = bytesUsedTotal
        self.bytesCountedAgainstCap = bytesCountedAgainstCap
        self.capBytes = capBytes
        self.volumeFreeBytes = volumeFreeBytes
        self.effectiveRemainingBytes = effectiveRemainingBytes
        self.advertisedRemainingBytes = advertisedRemainingBytes
        self.acceptsNewPlacements = acceptsNewPlacements
        self.overCap = overCap
    }
}

public enum HydrangeaStorageBudget {
    public static let bucketBytes: UInt64 = 268_435_456
    public static let lowWaterBytes: UInt64 = 268_435_456
    public static let highWaterBytes: UInt64 = 536_870_912

    /// Computes capacity and hysteresis. `.all` callers remain pinned regardless of the returned
    /// acceptance boolean, but the boolean is still derived from disk space for diagnostics.
    public static func evaluate(
        role: HydrangeaStorageRole,
        capBytes: UInt64?,
        bytesUsedTotal: UInt64,
        bytesCountedAgainstCap: UInt64,
        volumeFreeBytes: UInt64?,
        previouslyAccepting: Bool?
    ) -> HydrangeaStorageBudgetSnapshot {
        let capRemaining = capBytes.map {
            $0 > bytesCountedAgainstCap ? $0 - bytesCountedAgainstCap : 0
        }
        let effectiveRemainingBytes: UInt64
        switch role {
        case .all:
            effectiveRemainingBytes = volumeFreeBytes ?? 0
        case .optimize:
            effectiveRemainingBytes = min(capRemaining ?? 0, volumeFreeBytes ?? 0)
        }
        let advertisedRemainingBytes =
            (effectiveRemainingBytes / bucketBytes) * bucketBytes
        let threshold = previouslyAccepting == true ? lowWaterBytes : highWaterBytes
        let acceptsNewPlacements = effectiveRemainingBytes >= threshold
        let overCap = capBytes.map { bytesCountedAgainstCap > $0 } ?? false

        return HydrangeaStorageBudgetSnapshot(
            bytesUsedTotal: bytesUsedTotal,
            bytesCountedAgainstCap: bytesCountedAgainstCap,
            capBytes: capBytes,
            volumeFreeBytes: volumeFreeBytes,
            effectiveRemainingBytes: effectiveRemainingBytes,
            advertisedRemainingBytes: advertisedRemainingBytes,
            acceptsNewPlacements: acceptsNewPlacements,
            overCap: overCap)
    }
}

public struct HydrangeaStorageAdvertisement: Sendable, Equatable, Hashable {
    public let role: HydrangeaStorageRole
    public let advertisedRemainingBytes: UInt64
    public let acceptsNewPlacements: Bool
    public let alwaysOn: Bool

    public init(
        role: HydrangeaStorageRole,
        advertisedRemainingBytes: UInt64,
        acceptsNewPlacements: Bool,
        alwaysOn: Bool
    ) {
        self.role = role
        self.advertisedRemainingBytes = advertisedRemainingBytes
        self.acceptsNewPlacements = acceptsNewPlacements
        self.alwaysOn = alwaysOn
    }
}
