import Foundation

public enum HydrangeaHoldingReason: String, Codable, Sendable, Equatable {
    /// This device owns at least one verified project-content writer lane. Other writers may still
    /// impose replica or pinned obligations on the aggregate project decision.
    case owner
    /// A durable local tenancy holds this project's content here: a live Project row, a
    /// materialized namespace binding, a registered applied-pin marker, or an in-flight
    /// acquisition journal. Assigned like `.owner`, exempt from the cap for the same reason
    /// (it is the user's own work, not a replication obligation), and never a whole-project
    /// eviction candidate while any of that tenancy survives. Only durable tenancy may enter
    /// this reason — a placement decision cannot synthesize it.
    case materialized
    case pinned
    case replica
    case unassigned
    case unknown

    /// Holding ledgers outlive the build that wrote them. A downgraded reader therefore maps a
    /// reason introduced by a newer build to `.unknown`, which is fail-closed for eviction. This
    /// raw-value enum has no storage for the unrecognised spelling, so the original string cannot
    /// be preserved; re-encoding intentionally writes the stable `"unknown"` fallback instead.
    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct HydrangeaHoldingLedger: Codable, Sendable, Equatable {
    public static let version = 1

    public let v: Int
    public let projectUUID: UUID
    public var holdingReason: HydrangeaHoldingReason
    public var previousAssignedReason: HydrangeaHoldingReason?
    public var unassignedSince: Date?
    public var lastAcceptedHeadAt: Date?
    public var updatedAt: Date

    public init(
        projectUUID: UUID,
        holdingReason: HydrangeaHoldingReason,
        previousAssignedReason: HydrangeaHoldingReason? = nil,
        unassignedSince: Date? = nil,
        lastAcceptedHeadAt: Date? = nil,
        updatedAt: Date
    ) {
        self.v = Self.version
        self.projectUUID = projectUUID
        self.holdingReason = holdingReason
        self.previousAssignedReason = previousAssignedReason
        self.unassignedSince = unassignedSince
        self.lastAcceptedHeadAt = lastAcceptedHeadAt
        self.updatedAt = updatedAt
    }

    public func validated() throws -> HydrangeaHoldingLedger {
        guard v == Self.version else {
            throw HydrangeaHoldingLedgerValidationError.invalidVersion(v)
        }
        guard updatedAt.timeIntervalSinceReferenceDate.isFinite,
              unassignedSince?.timeIntervalSinceReferenceDate.isFinite != false,
              lastAcceptedHeadAt?.timeIntervalSinceReferenceDate.isFinite != false
        else {
            throw HydrangeaHoldingLedgerValidationError.invalidTimestamp
        }
        if let unassignedSince, unassignedSince > updatedAt {
            throw HydrangeaHoldingLedgerValidationError.invalidTimestamp
        }
        if let lastAcceptedHeadAt, lastAcceptedHeadAt > updatedAt {
            throw HydrangeaHoldingLedgerValidationError.invalidTimestamp
        }

        switch holdingReason {
        case .unassigned:
            guard unassignedSince != nil else {
                throw HydrangeaHoldingLedgerValidationError.inconsistentAssignment
            }
            if let previousAssignedReason,
               !Self.isAssigned(previousAssignedReason)
            {
                throw HydrangeaHoldingLedgerValidationError.inconsistentAssignment
            }
        case .owner, .materialized, .pinned, .replica:
            guard unassignedSince == nil, previousAssignedReason == nil else {
                throw HydrangeaHoldingLedgerValidationError.inconsistentAssignment
            }
        case .unknown:
            guard unassignedSince == nil, previousAssignedReason == nil else {
                throw HydrangeaHoldingLedgerValidationError.inconsistentAssignment
            }
        }
        return self
    }

    public func transitioned(
        to reason: HydrangeaHoldingReason, now: Date
    ) -> HydrangeaHoldingLedger {
        switch reason {
        case .unassigned:
            let prior: HydrangeaHoldingReason?
            if holdingReason == .unassigned {
                prior = previousAssignedReason
            } else if Self.isAssigned(holdingReason) {
                prior = holdingReason
            } else {
                prior = nil
            }
            return HydrangeaHoldingLedger(
                projectUUID: projectUUID,
                holdingReason: .unassigned,
                previousAssignedReason: prior,
                unassignedSince: holdingReason == .unassigned ? (unassignedSince ?? now) : now,
                lastAcceptedHeadAt: lastAcceptedHeadAt,
                updatedAt: now)
        case .owner, .materialized, .pinned, .replica:
            return HydrangeaHoldingLedger(
                projectUUID: projectUUID,
                holdingReason: reason,
                lastAcceptedHeadAt: lastAcceptedHeadAt,
                updatedAt: now)
        case .unknown:
            return HydrangeaHoldingLedger(
                projectUUID: projectUUID,
                holdingReason: .unknown,
                lastAcceptedHeadAt: lastAcceptedHeadAt,
                updatedAt: now)
        }
    }

    private static func isAssigned(_ reason: HydrangeaHoldingReason) -> Bool {
        switch reason {
        case .owner, .materialized, .pinned, .replica: true
        case .unassigned, .unknown: false
        }
    }
}

enum HydrangeaHoldingLedgerValidationError: Error {
    case invalidVersion(Int)
    case invalidTimestamp
    case inconsistentAssignment
}

public enum HydrangeaHoldingLedgerState: Sendable {
    case absent
    case present(HydrangeaHoldingLedger)
    case unreadable(String)
}

public struct HydrangeaEvictionRecord: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case prepared
        case completed
    }

    public let id: UUID
    public let projectUUID: UUID
    public let preparedAt: Date
    public var completedAt: Date?
    public let bytesBefore: UInt64
    public var bytesFreed: UInt64?
    public var state: State
    public var backfilledAt: Date?
}

public struct HydrangeaEvictionHistory: Codable, Sendable, Equatable {
    public static let version = 1

    public let v: Int
    public var records: [HydrangeaEvictionRecord]
}

public enum HydrangeaEvictionHistoryState: Sendable {
    case absent
    case present(HydrangeaEvictionHistory)
    case unreadable(String)
}
