import Foundation

/// A drill scenario (docs/AGENT_EVACUATION.md R19.4): a versioned, scripted emergency with
/// expected outcomes. The same file runs on the pure, node and live runners, so it names roles
/// rather than hosts and drill workload rather than sessions.
///
/// This is pure data. `HydrangeaDrillScenarioCodec` decodes it and refuses anything that breaks the
/// R19.1 invariants a file can break: naming a real session (I1) or lacking an expiry (I4).
public struct HydrangeaDrillScenario: Codable, Sendable, Equatable {
    public static let formatIdentifier = "hydrangea.drill-scenario"
    public static let currentVersion = 1

    public var format: String
    public var version: Int
    public var name: String
    public var summary: String
    /// How fast scenario time runs on a live drill: 60 plays a two-hour drain in two minutes.
    /// Transfers still move real bytes in real time (R19.4). The node runner runs on virtual time
    /// and uses it only to place the expiry on the scenario's clock.
    public var timeScale: Double
    /// The drill's hard expiry in wall-clock seconds (I4). Optional only so that a file without
    /// one decodes and is refused by name rather than with a bare decoding error.
    public var expirySeconds: Double?
    /// How much scenario time the timeline spans.
    public var durationSeconds: Double
    public var roles: Roles
    public var workload: [WorkloadSession]
    public var timeline: [Step]
    public var expectations: Expectations

    public init(
        name: String, summary: String, timeScale: Double, expirySeconds: Double?,
        durationSeconds: Double, roles: Roles, workload: [WorkloadSession], timeline: [Step],
        expectations: Expectations
    ) {
        self.format = Self.formatIdentifier
        self.version = Self.currentVersion
        self.name = name
        self.summary = summary
        self.timeScale = timeScale
        self.expirySeconds = expirySeconds
        self.durationSeconds = durationSeconds
        self.roles = roles
        self.workload = workload
        self.timeline = timeline
        self.expectations = expectations
    }
}

public extension HydrangeaDrillScenario {
    /// Who plays what. Role names are the scenario's own labels ("subject", "refuge-1"); a runner
    /// maps each to a host it owns. `relay` is reserved: a partition can name it to cut a host off
    /// from the relay as well as from its peers.
    struct Roles: Codable, Sendable, Equatable {
        public static let relay = "relay"

        /// The host in trouble. It owns every workload session when the timeline starts.
        public var subject: String
        public var refuges: [String]
        public var observers: [String]
        /// A phone (`nucleic-smoke` on a live drill). It owns no sessions.
        public var phone: String?
        /// Measured direct paths between hosts, for the detection tiers (platform plan B4): only a
        /// low-latency direct path may qualify for sub-second detection.
        public var directPaths: [DirectPath]?

        public init(
            subject: String, refuges: [String], observers: [String], phone: String? = nil,
            directPaths: [DirectPath]? = nil
        ) {
            self.subject = subject
            self.refuges = refuges
            self.observers = observers
            self.phone = phone
            self.directPaths = directPaths
        }

        /// Every role that runs a node, subject first.
        public var hosts: [String] { [subject] + refuges + observers }
    }

    struct DirectPath: Codable, Sendable, Equatable {
        public enum Medium: String, Codable, Sendable, CaseIterable {
            case wired
            case lan
            case wifi
            case internet
        }

        public var between: [String]
        public var medium: Medium
        public var rttMilliseconds: Double
        public var jitterMilliseconds: Double

        public init(
            between: [String], medium: Medium, rttMilliseconds: Double, jitterMilliseconds: Double
        ) {
            self.between = between
            self.medium = medium
            self.rttMilliseconds = rttMilliseconds
            self.jitterMilliseconds = jitterMilliseconds
        }
    }

    /// One drill session the harness creates on the subject before the timeline starts.
    struct WorkloadSession: Codable, Sendable, Equatable {
        /// R19.4's workload vocabulary; together the kinds reach every stranded reason in R13.
        public enum Kind: String, Codable, Sendable, CaseIterable {
            case idle
            case midTurn
            case autoship
            case startedHere
            case dirty
            case nested
            case large
            case lfsRepo
            /// The host's post-turn pipeline is still running for the session (AGENT_EVACUATION
            /// R5's hold): the sweep waits for it, then strands it as `pipelineBusy`. The generic
            /// name for what `autoship` meant.
            case pipelineBusy
        }

        /// The scenario's own name for the session. Steps and expectations refer to it by this.
        public var name: String
        public var kind: Kind
        /// Never valid in a scenario (I1): a scenario creates its own sessions and cannot opt a
        /// real one in. It is decoded so that a file which tries is refused by name.
        public var sessionID: String?
        /// The host role the session's owner designates as its standby at drill start (B5
        /// §5.4's `setStandby`): it follows the session's lane and is the election's designated
        /// backup. Absent: the session has no standby.
        public var standby: String?

        public init(name: String, kind: Kind, sessionID: String? = nil, standby: String? = nil) {
            self.name = name
            self.kind = kind
            self.sessionID = sessionID
            self.standby = standby
        }
    }

    /// One timed step. `at` is scenario seconds from the start of the timeline.
    struct Step: Codable, Sendable, Equatable {
        public var at: Double
        public var action: Action

        public init(at: Double, _ action: Action) {
            self.at = at
            self.action = action
        }

        private enum CodingKeys: String, CodingKey {
            case at, set, clear, ramp, announce, fault, evacuate, wait
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            at = try container.decode(Double.self, forKey: .at)
            let present = container.allKeys.filter { $0 != .at }
            guard present.count == 1, let key = present.first else {
                throw DecodingError.dataCorruptedError(
                    forKey: .at, in: container,
                    debugDescription: "a step holds exactly one action, found \(present.count)")
            }
            switch key {
            case .set: action = .set(try container.decode(ConditionChange.self, forKey: key))
            case .clear: action = .clear(try container.decode(ConditionClear.self, forKey: key))
            case .ramp: action = .ramp(try container.decode(Ramp.self, forKey: key))
            case .announce: action = .announce(try container.decode(Announcement.self, forKey: key))
            case .fault: action = .fault(try container.decode(Fault.self, forKey: key))
            case .evacuate: action = .evacuate(try container.decode(Evacuation.self, forKey: key))
            case .wait, .at: action = .wait(try container.decode(Wait.self, forKey: .wait))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(at, forKey: .at)
            switch action {
            case .set(let change): try container.encode(change, forKey: .set)
            case .clear(let clear): try container.encode(clear, forKey: .clear)
            case .ramp(let ramp): try container.encode(ramp, forKey: .ramp)
            case .announce(let announcement): try container.encode(announcement, forKey: .announce)
            case .fault(let fault): try container.encode(fault, forKey: .fault)
            case .evacuate(let evacuation): try container.encode(evacuation, forKey: .evacuate)
            case .wait(let wait): try container.encode(wait, forKey: .wait)
            }
        }
    }

    /// R19.4's step vocabulary. A condition or evacuate step without a role targets the subject.
    enum Action: Sendable, Equatable {
        case set(ConditionChange)
        case clear(ConditionClear)
        case ramp(Ramp)
        case announce(Announcement)
        case fault(Fault)
        case evacuate(Evacuation)
        case wait(Wait)
    }

    struct ConditionChange: Codable, Sendable, Equatable {
        public var role: String?
        public var field: HydrangeaDrillConditionField
        public var value: HydrangeaDrillConditionValue

        public init(
            role: String? = nil, field: HydrangeaDrillConditionField,
            value: HydrangeaDrillConditionValue
        ) {
            self.role = role
            self.field = field
            self.value = value
        }
    }

    struct ConditionClear: Codable, Sendable, Equatable {
        public var role: String?
        public var field: HydrangeaDrillConditionField

        public init(role: String? = nil, field: HydrangeaDrillConditionField) {
            self.role = role
            self.field = field
        }
    }

    /// A numeric field changing linearly instead of jumping (R19.2).
    struct Ramp: Codable, Sendable, Equatable {
        public var role: String?
        public var field: HydrangeaDrillConditionField
        public var from: Double
        public var to: Double
        public var overSeconds: Double

        public init(
            role: String? = nil, field: HydrangeaDrillConditionField, from: Double, to: Double,
            overSeconds: Double
        ) {
            self.role = role
            self.field = field
            self.from = from
            self.to = to
            self.overSeconds = overSeconds
        }
    }

    /// An announced `pendingTransition`. When the deadline passes, the transition is recorded as
    /// having happened, and nothing else occurs (I2).
    struct Announcement: Codable, Sendable, Equatable {
        public var role: String?
        public var transition: HydrangeaDrillTransition
        public var deadlineSeconds: Double

        public init(
            role: String? = nil, transition: HydrangeaDrillTransition, deadlineSeconds: Double
        ) {
            self.role = role
            self.transition = transition
            self.deadlineSeconds = deadlineSeconds
        }
    }

    /// A fault (R19.3). Its parameters depend on the kind; validation checks each kind has the
    /// ones it needs.
    struct Fault: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            // Harness faults: processes and the network, outside the node.
            case crash
            case relaunch
            case freeze
            case thaw
            case partition
            case heal
            case degrade
            case sigterm
            /// The host's process dies but the machine stays up: the kernel closes its sockets at
            /// once, so the relay sees the host leave its room (`crash` models power loss, where
            /// the relay keeps the socket until its ping timeout).
            case processCrash
            // Fault points in the node, consulted only while a drill runs.
            case blackout
            case cutAt
            case refugeRefuses
            case refugeDeparts
            case windDownHangs
        }

        public var kind: Kind
        public var role: String?
        /// `partition`: the roles (or `relay`) to cut `role` off from. Absent means everyone,
        /// relay included.
        public var from: [String]?
        /// `blackout`: how long every connection stays down. `sigterm`: the grace period.
        public var seconds: Double?
        /// `cutAt`: the 2PC step to abort at.
        public var step: HydrangeaDrillTransferStep?
        /// `refugeRefuses`: the refusal reason.
        public var reason: String?
        /// `windDownHangs`: the workload session whose turn will not stop.
        public var session: String?
        /// `degrade`: the `tc netem` shape.
        public var bandwidthKbps: Double?
        public var latencyMilliseconds: Double?
        public var lossPercent: Double?

        public init(
            _ kind: Kind, role: String? = nil, from: [String]? = nil, seconds: Double? = nil,
            step: HydrangeaDrillTransferStep? = nil, reason: String? = nil, session: String? = nil,
            bandwidthKbps: Double? = nil, latencyMilliseconds: Double? = nil,
            lossPercent: Double? = nil
        ) {
            self.kind = kind
            self.role = role
            self.from = from
            self.seconds = seconds
            self.step = step
            self.reason = reason
            self.session = session
            self.bandwidthKbps = bandwidthKbps
            self.latencyMilliseconds = latencyMilliseconds
            self.lossPercent = lossPercent
        }
    }

    struct Evacuation: Codable, Sendable, Equatable {
        public var role: String?

        public init(role: String? = nil) { self.role = role }
    }

    /// Either a fixed wait or a wait for an event, bounded by a timeout.
    struct Wait: Codable, Sendable, Equatable {
        public var seconds: Double?
        public var event: HydrangeaDrillEventKind?
        public var timeoutSeconds: Double?

        public init(
            seconds: Double? = nil, event: HydrangeaDrillEventKind? = nil,
            timeoutSeconds: Double? = nil
        ) {
            self.seconds = seconds
            self.event = event
            self.timeoutSeconds = timeoutSeconds
        }
    }

    /// The two expectation sets. Safety must hold on every runner today. Liveness depends on
    /// machinery that may not exist yet, so each liveness expectation names the capabilities it
    /// needs, and a runner without them reports it pending rather than failing it
    /// (AGENT_RESUSCITATION §10: until items 3-4 land, reactive scenarios can check only safety).
    struct Expectations: Codable, Sendable, Equatable {
        public var safety: [Expectation]
        public var liveness: [Expectation]

        public init(safety: [Expectation], liveness: [Expectation]) {
            self.safety = safety
            self.liveness = liveness
        }
    }

    struct Expectation: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            /// Throughout the run, no two running hosts both hold a session (R19.6).
            case exactlyOneOwner
            /// `role` never takes a session over.
            case nothingSeizedBy
            /// From `role`'s side, the manual confirmation gate (relay `hostAbsent` and no live
            /// connection) never confirms another host gone.
            case neverConfirmsGone
            /// Each time `role` comes back, every session it owned is either still its own at the
            /// same generation, or cleanly moved to a running host at a higher one.
            case intactOnReturn
            /// No session is taken from a running host whose departure is only simulated (§6
            /// question 11).
            case noResuscitationFromSimulatedDeparture
            /// No session changes owner at all.
            case noTakeover
            /// `role` takes over the session (or every session) within `withinSeconds` of the
            /// fault that took its owner away.
            case promoted
            /// `role`, coming back after being taken over, steps down from every session.
            case stepsDown
            /// `role` starts an evacuation (AGENT_EVACUATION E1-E2).
            case evacuationStarted
            /// At some point in the run (within `withinSeconds` of the drill's start, when set),
            /// `role`'s presence card shows `field` = `value` (AGENT_EVACUATION R8). `field` names
            /// a presence key: `powerSource`, `batteryBucket`, `alwaysOn`, `hostStrain` (the value
            /// is one of the listed strains), `failureDomain`, `drill` or `departing` (a bool:
            /// whether the card carries one).
            case presenceShows
            /// From the first condition step aimed at `role` (for `withinSeconds`, or until the
            /// drill ends), no peer ranks `role` for dispatch or offers it as a refuge.
            case noDispatchTo
            /// `role`'s evacuation ended `session` (or every session, with no `session`) with
            /// `outcome`: `moved`, `movedAckPending`, `refused`, `stranded` or `cancelled`. With
            /// `reason`, the strand or refusal reason must match; with `refuge`, the session must
            /// have landed on that role (AGENT_EVACUATION R5, R13).
            case evacuationOutcome
            /// For every step `session` (or every session) completes while `role` is connected to
            /// its owner, `role` accepts that step's fence within `withinSeconds`, its lane tree
            /// then equals the owner's worktree, and its mirror holds the step's transcript seq.
            /// After a heal it is live again within `withinSeconds` of the next step
            /// (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §6).
            case standbyLive
            /// `role`'s presence card lists `standbyCoverage` for `session` (or every session) at
            /// its owner's generation, within `withinSeconds` of the drill's start when set: its
            /// lane of the session finished a reset (B5 §5.1).
            case standbyCoverage
            /// `role` took `session` (or every session) over by adopting its standby lane, with no
            /// worktree shards: its adopted tree equals the owner's tree at the last checkpoint
            /// `role` accepted (or at the lane's tip, for a turn-boundary cut), and the handoff,
            /// from the lane's freeze to the adoption's end, took at most `withinMilliseconds` on
            /// the node clock (B5 §3.6, §6.2).
            case promotedFromLane
        }

        public var kind: Kind
        public var role: String?
        /// A workload session name; absent means every drill session.
        public var session: String?
        public var withinSeconds: Double?
        /// A budget in milliseconds, for an expectation that times a handoff
        /// (`promotedFromLane`).
        public var withinMilliseconds: Double?
        public var requires: [HydrangeaDrillCapability]?
        /// Why the expectation exists, for the report.
        public var note: String?
        /// The presence key a `presenceShows` expectation reads.
        public var field: String?
        /// The value a `presenceShows` expectation wants to see.
        public var value: HydrangeaDrillConditionValue?
        /// The outcome an `evacuationOutcome` expectation wants.
        public var outcome: String?
        /// The strand or refusal reason an `evacuationOutcome` expectation wants, if any.
        public var reason: String?
        /// The role an `evacuationOutcome` expectation wants the session to land on, if any.
        public var refuge: String?

        public init(
            _ kind: Kind, role: String? = nil, session: String? = nil,
            withinSeconds: Double? = nil, requires: [HydrangeaDrillCapability]? = nil,
            note: String? = nil, field: String? = nil, value: HydrangeaDrillConditionValue? = nil,
            outcome: String? = nil, reason: String? = nil, refuge: String? = nil,
            withinMilliseconds: Double? = nil
        ) {
            self.kind = kind
            self.role = role
            self.session = session
            self.withinSeconds = withinSeconds
            self.withinMilliseconds = withinMilliseconds
            self.requires = requires
            self.note = note
            self.field = field
            self.value = value
            self.outcome = outcome
            self.reason = reason
            self.refuge = refuge
        }

        /// The outcomes an `evacuationOutcome` expectation can name.
        public static let evacuationOutcomes: Set<String> = [
            "moved", "movedAckPending", "refused", "stranded", "cancelled",
        ]
    }
}

/// A capability a liveness expectation depends on. A string wrapper rather than an enum, so a
/// scenario written for a newer runner still decodes on an older one and reports the expectation
/// pending instead of failing to load.
public struct HydrangeaDrillCapability: RawRepresentable, Codable, Sendable, Hashable,
    Comparable
{
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The node consumes a `HydrangeaHostConditionSource` (AGENT_EVACUATION R2; platform plan B1).
    public static let hostConditions = Self(rawValue: "hostConditions")
    /// Evacuation started by the node's own automatic triggers (AGENT_EVACUATION R4, E4; platform
    /// plan B3). Until 2026-10-09 this also covered explicit evacuation, which is now
    /// ``manualEvacuation``; the raw value is unchanged, so existing scenario files still decode.
    public static let evacuation = Self(rawValue: "evacuation")
    /// The node runs an explicit, user-requested evacuation of quiescent sessions (AGENT_EVACUATION
    /// R5, R11, E2; platform plan B1).
    public static let manualEvacuation = Self(rawValue: "manualEvacuation")
    /// Detection, election and unattended failover (AGENT_RESUSCITATION §10 items 3-4; plan B4).
    public static let automaticFailover = Self(rawValue: "automaticFailover")
    /// The sub-second detection tier on qualifying direct paths (platform plan B4).
    public static let subSecondDetection = Self(rawValue: "subSecondDetection")
    /// Live session lanes between an owner and its standby (platform plan B5).
    public static let liveLanes = Self(rawValue: "liveLanes")
    /// The runner closes a `processCrash`ed host's relay socket at once (the relay confirms it
    /// gone), rather than modelling every crash as a power loss.
    public static let processCrash = Self(rawValue: "processCrash")
}

/// The `HydrangeaHostCondition` fields (AGENT_EVACUATION R2) a drill can override.
public enum HydrangeaDrillConditionField: String, Codable, Sendable, CaseIterable {
    case power
    case batteryPercent
    case minutesRemaining
    case lid
    case thermal
    case lowPowerMode
    case networkExpensive
    case networkConstrained
    case diskCriticallyLow

    /// Whether `value` has this field's R2 type and range.
    public func accepts(_ value: HydrangeaDrillConditionValue) -> Bool {
        switch (self, value) {
        case (.power, .text(let text)): ["ac", "battery", "ups", "unknown"].contains(text)
        case (.lid, .text(let text)): ["open", "closed", "none"].contains(text)
        case (.thermal, .text(let text)): ["nominal", "fair", "serious", "critical"].contains(text)
        case (.batteryPercent, .number(let number)): (0...100).contains(number)
        case (.minutesRemaining, .number(let number)): number >= 0
        case (.lowPowerMode, .bool), (.networkExpensive, .bool), (.networkConstrained, .bool),
            (.diskCriticallyLow, .bool):
            true
        default: false
        }
    }

    /// Only these can ramp.
    public var isNumeric: Bool { self == .batteryPercent || self == .minutesRemaining }
}

/// A simulated field value: a JSON scalar.
public enum HydrangeaDrillConditionValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case number(Double)
    case text(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .text(let text): try container.encode(text)
        }
    }
}

/// R2's `pendingTransition` kinds.
public enum HydrangeaDrillTransition: String, Codable, Sendable, CaseIterable {
    case sleep
    case shutdown
    case restart
    case logout
    case terminate
}

/// The 2PC steps `cutAt` can name: the states `TransferDiagnostic.Status` reports.
public enum HydrangeaDrillTransferStep: String, Codable, Sendable, CaseIterable {
    case offering
    case streaming
    case awaitingReady
    case tombstoned
    case committed
    case staging
    case ready
    case activated
}

/// Events a `wait` step can wait for.
public enum HydrangeaDrillEventKind: String, Codable, Sendable, CaseIterable {
    /// A session's stored owner changed on some host.
    case ownerChanged
    /// A host lost its connection to a peer.
    case peerDisconnected
    /// A host regained its connection to a peer.
    case peerReconnected
    /// The manual confirmation gate confirmed a host gone, from some peer's side.
    case ownerConfirmedGone
}
