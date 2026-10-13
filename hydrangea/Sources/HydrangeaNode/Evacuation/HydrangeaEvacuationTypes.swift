import Foundation
import HydrangeaProtocol

// The evacuation vocabulary (docs/AGENT_EVACUATION.md R5, R11, R13): what a caller asks for, the
// plan the node proposes, and how each session ends. Plain Codable values, so the app's sheet can
// hand a previewed plan back to `evacuate`.

/// Which sessions an evacuation covers.
public enum HydrangeaEvacuationScope: Sendable, Codable, Equatable {
    /// Every session this host owns.
    case all
    /// Exactly these sessions ("Send to another Mac…" with a selection).
    case sessions([SessionID])

    public func contains(_ id: SessionID) -> Bool {
        switch self {
        case .all: true
        case .sessions(let ids): ids.contains(id)
        }
    }
}

/// Why an evacuation runs: `userRequested`, or the departure reason of the R4 row that fired
/// (`lowBattery`, `thermal`, `sleep`, `shutdown`, `restart`, `logout`, `terminate`, `ups`). The raw
/// values equal `HydrangeaDepartureReason`'s, so the run's reason is the notice's.
public struct HydrangeaEvacuationReason: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let userRequested = Self(rawValue: "userRequested")
}

/// Why a session stays behind (R13). Raw-string-backed: the transfer engine's own reasons keep
/// their `TransferRejectReason` raw values, so the user sees the same reason either way.
public struct HydrangeaStrandReason: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The transfer engine's reason, under its own raw value (`notQuiescent`, `nestedOrParent`,
    /// `noWorktree`, the shared-trunk reason, and the repo-shape reasons).
    public init(_ reason: TransferRejectReason) { self.init(rawValue: reason.rawValue) }

    public static let notQuiescent = Self(TransferRejectReason.notQuiescent)
    public static let nestedOrParent = Self(TransferRejectReason.nestedOrParent)
    public static let noWorktree = Self(TransferRejectReason.noWorktree)
    public static let shallowRepo = Self(TransferRejectReason.shallowRepo)
    public static let partialClone = Self(TransferRejectReason.partialClone)
    public static let lfsRepo = Self(TransferRejectReason.lfsRepo)
    public static let submoduleRepo = Self(TransferRejectReason.submoduleRepo)

    /// No refuge passed R6's hard filters.
    public static let noRefuge = Self(rawValue: "noRefuge")
    /// Every ranked refuge refused the move.
    public static let refusedEverywhere = Self(rawValue: "refusedEverywhere")
    /// The post-turn pipeline did not finish in time.
    public static let pipelineBusy = Self(rawValue: "pipelineBusy")
    /// The move itself failed.
    public static let transferFailed = Self(rawValue: "transferFailed")
    /// The run was cancelled before this session's move started.
    public static let cancelled = Self(rawValue: "cancelled")
    /// Another move of this session is still in progress, or past its tombstone and owned by
    /// recovery. A session is never moved twice (R5, R14).
    public static let inFlight = Self(rawValue: "inFlight")
    // Reserved for B2 and B3.
    public static let budget = Self(rawValue: "budget")
    public static let windDownFailed = Self(rawValue: "windDownFailed")
    public static let sleep = Self(rawValue: "sleep")
}

/// Something that makes a movable session wait or need the user's say (R5).
public struct HydrangeaEvacuationHold: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The post-turn pipeline is still running: the sweep waits up to 60 s for it, then strands
    /// the session as `pipelineBusy`.
    public static let pipelineBusy = Self(rawValue: "pipelineBusy")
    /// A follow-up is being typed: the session moves only if the user ticked it in the sheet.
    public static let composerDraft = Self(rawValue: "composerDraft")
}

/// What a caller asks the node to evacuate (R5, R11).
public struct HydrangeaEvacuationRequest: Sendable, Codable, Equatable {
    public var scope: HydrangeaEvacuationScope
    /// `explicit` for a person's request; `soon` and `imminent` for the R4 triggers. Urgency sets
    /// the planner's capacity softness (R6); it does not change what a quiescent move does.
    public var urgency: HydrangeaEvacuationUrgency
    public var reason: HydrangeaEvacuationReason
    /// The user's per-row refuge picks in the R11 sheet. A pick replaces the ranking for that row.
    public var refugeOverride: [SessionID: String]
    /// The sheet's "Send everything to …" choice.
    public var sendAllTo: String?
    /// When present, a run executes exactly the plan the user previewed, after checking it is
    /// still valid.
    public var plan: HydrangeaEvacuationPlan?

    public init(
        scope: HydrangeaEvacuationScope = .all, urgency: HydrangeaEvacuationUrgency = .explicit,
        reason: HydrangeaEvacuationReason = .userRequested,
        refugeOverride: [SessionID: String] = [:], sendAllTo: String? = nil,
        plan: HydrangeaEvacuationPlan? = nil
    ) {
        self.scope = scope
        self.urgency = urgency
        self.reason = reason
        self.refugeOverride = refugeOverride
        self.sendAllTo = sendAllTo
        self.plan = plan
    }
}

/// The node's proposal: one row per candidate, movable rows first in the order they would move,
/// then the stranded ones.
public struct HydrangeaEvacuationPlan: Sendable, Codable, Equatable {
    public struct Row: Sendable, Codable, Equatable {
        public var sessionID: SessionID
        /// Ranked refuge host IDs, best first. Empty when the session is stranded.
        public var refuges: [String]
        public var stranded: HydrangeaStrandReason?
        public var holds: [HydrangeaEvacuationHold]

        public init(
            sessionID: SessionID, refuges: [String] = [], stranded: HydrangeaStrandReason? = nil,
            holds: [HydrangeaEvacuationHold] = []
        ) {
            self.sessionID = sessionID
            self.refuges = refuges
            self.stranded = stranded
            self.holds = holds
        }
    }

    public var id: HydrangeaEvacuationID
    public var rows: [Row]

    public init(id: HydrangeaEvacuationID, rows: [Row]) {
        self.id = id
        self.rows = rows
    }

    public var movable: [Row] { rows.filter { $0.stranded == nil } }
    public var stranded: [Row] { rows.filter { $0.stranded != nil } }
}

/// How one evacuee ended (R5).
public enum HydrangeaEvacuationOutcome: Sendable, Codable, Equatable {
    case moved(refuge: String)
    /// The transfer committed but the destination's acknowledgement did not arrive. It counts as
    /// moved, and recovery finishes it; it is never moved again.
    case movedAckPending(refuge: String)
    /// Every ranked refuge refused; `reason` is the last refusal's.
    case refused(reason: TransferRejectReason)
    case stranded(HydrangeaStrandReason)
    case cancelled

    public var countsAsMoved: Bool {
        switch self {
        case .moved, .movedAckPending: true
        case .refused, .stranded, .cancelled: false
        }
    }
}

/// A finished (or interrupted) run, as the delegate hears it once (R16).
public struct HydrangeaEvacuationRun: Sendable, Codable, Equatable {
    public var id: HydrangeaEvacuationID
    public var request: HydrangeaEvacuationRequest
    public var outcomes: [SessionID: HydrangeaEvacuationOutcome]
    public var startedAt: Date
    public var finishedAt: Date?
    /// The plan the run executed: its rows in move order, then the stranded ones.
    public var plan: HydrangeaEvacuationPlan?
    /// Cancel was requested while the run was in progress.
    public var cancelled: Bool

    public init(
        id: HydrangeaEvacuationID, request: HydrangeaEvacuationRequest,
        outcomes: [SessionID: HydrangeaEvacuationOutcome] = [:], startedAt: Date,
        finishedAt: Date? = nil, plan: HydrangeaEvacuationPlan? = nil, cancelled: Bool = false
    ) {
        self.id = id
        self.request = request
        self.outcomes = outcomes
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.plan = plan
        self.cancelled = cancelled
    }

    public var movedCount: Int { outcomes.values.filter(\.countsAsMoved).count }
    public var strandedCount: Int { outcomes.count - movedCount }
}

/// Progress a run reports, on `HydrangeaNode.evacuationEvents` and as
/// `HydrangeaNode.Event.evacuation` (R11's sheet reads it). Every run yields exactly one
/// `started` and one `finished`, and each row of its plan ends in one `moved` or `stranded`.
public enum HydrangeaEvacuationEvent: Sendable, Codable, Equatable {
    /// A run began with this plan.
    case started(HydrangeaEvacuationPlan)
    /// A move to `refuge` began.
    case moving(sessionID: SessionID, refuge: String)
    /// The session landed: `moved`, or `movedAckPending`.
    case moved(sessionID: SessionID, outcome: HydrangeaEvacuationOutcome)
    /// The session stays here, and why.
    case stranded(sessionID: SessionID, reason: HydrangeaStrandReason)
    /// Cancel was requested: no new move starts, and moves in flight finish.
    case cancelled(HydrangeaEvacuationID)
    /// The run ended, with its totals.
    case finished(HydrangeaEvacuationRun)
}

public enum HydrangeaEvacuationError: Error, Sendable, Equatable {
    /// The host supplied no evacuation delegate.
    case unavailable
    /// Another run is in progress.
    case alreadyRunning(HydrangeaEvacuationID)
    /// Unused since B3: every urgency runs. Kept so an exhaustive switch in a host still compiles.
    case unsupportedUrgency(HydrangeaEvacuationUrgency)
}
