import Foundation

// The query surface's value types (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4): what a viewer
// asks for, what it gets back, and the per-step summary B7 decides on.

/// A filter over one session's trace. Every filter that is nil (or empty) matches everything.
public struct HydrangeaTraceQuery: Sendable, Hashable, Codable {
    public enum Order: String, Sendable, Hashable, Codable { case ascending, descending }

    public static let maxLimit = 1_000

    public let sessionID: SessionID
    public let turns: ClosedRange<Int>?
    /// Host-observed time window, in `atMs` (inclusive on both ends). Display time, not order: a
    /// viewer pages by cursor and filters by time.
    public let fromMs: UInt64?
    public let toMs: UInt64?
    /// Also matches events whose `overlaps` contains the step.
    public let step: HydrangeaTraceStepKey?
    public let kinds: Set<String>?
    public let verdicts: Set<String>?
    /// Matched componentwise against `fileWrite.path`, `credentialRead.path`, `processExec.path`
    /// and `shellCommand.cwd`.
    public let pathPrefix: String?
    public let fileScopes: Set<String>?
    public let networkScopes: Set<String>?
    public let environments: Set<String>?
    /// Process roles to include, so a viewer can hide `agentRuntime`.
    public let roles: Set<String>?
    /// A substring of `argv`, a path or a hostname.
    public let text: String?
    public let after: HydrangeaTraceCursor?
    public let limit: Int
    public let order: Order

    public init(
        sessionID: SessionID, turns: ClosedRange<Int>? = nil, step: HydrangeaTraceStepKey? = nil,
        kinds: Set<String>? = nil, verdicts: Set<String>? = nil, pathPrefix: String? = nil,
        fileScopes: Set<String>? = nil, networkScopes: Set<String>? = nil,
        environments: Set<String>? = nil, roles: Set<String>? = nil, text: String? = nil,
        after: HydrangeaTraceCursor? = nil, limit: Int = 200, order: Order = .ascending,
        fromMs: UInt64? = nil, toMs: UInt64? = nil
    ) {
        self.sessionID = sessionID
        self.turns = turns
        self.fromMs = fromMs
        self.toMs = toMs
        self.step = step
        self.kinds = kinds
        self.verdicts = verdicts
        self.pathPrefix = pathPrefix
        self.fileScopes = fileScopes
        self.networkScopes = networkScopes
        self.environments = environments
        self.roles = roles
        self.text = text
        self.after = after
        self.limit = min(max(limit, 1), Self.maxLimit)
        self.order = order
    }
}

/// One page of a query's answer.
public struct HydrangeaTracePage: Sendable, Hashable, Codable {
    public let traceFormat: Int
    public let events: [HydrangeaTraceEvent]
    public let nextCursor: HydrangeaTraceCursor?
    /// The `gap` events that intersect the page's range, whether or not the filter matched them.
    public let gaps: [HydrangeaTraceEvent]

    public init(
        traceFormat: Int = HydrangeaTraceFormat.current, events: [HydrangeaTraceEvent],
        nextCursor: HydrangeaTraceCursor?, gaps: [HydrangeaTraceEvent]
    ) {
        self.traceFormat = traceFormat
        self.events = events
        self.nextCursor = nextCursor
        self.gaps = gaps
    }
}

/// Flags a step index entry and a viewer row carry.
public struct HydrangeaTraceStepFlags: Sendable, Hashable, Codable {
    public var refusal: Bool
    public var network: Bool
    public var outsideWorktreeWrite: Bool
    public var credentialRead: Bool
    public var gap: Bool

    public init(
        refusal: Bool = false, network: Bool = false, outsideWorktreeWrite: Bool = false,
        credentialRead: Bool = false, gap: Bool = false
    ) {
        self.refusal = refusal
        self.network = network
        self.outsideWorktreeWrite = outsideWorktreeWrite
        self.credentialRead = credentialRead
        self.gap = gap
    }
}

/// One step in a session's step index (`steps()`): cheap to list, holds no content.
public struct HydrangeaTraceStepIndexEntry: Sendable, Hashable, Codable {
    public let turn: Int
    public let index: Int
    public let clock: HydrangeaTraceOpen<HydrangeaTraceStepRef.Clock>?
    public let toolName: String?
    public let toolCallID: String?
    public let start: HydrangeaTraceCursor
    public let end: HydrangeaTraceCursor?
    /// Event counts keyed by body `type`.
    public let counts: [String: Int]
    public let flags: HydrangeaTraceStepFlags

    public init(
        turn: Int, index: Int, clock: HydrangeaTraceOpen<HydrangeaTraceStepRef.Clock>?,
        toolName: String?, toolCallID: String?, start: HydrangeaTraceCursor,
        end: HydrangeaTraceCursor?, counts: [String: Int], flags: HydrangeaTraceStepFlags
    ) {
        self.turn = turn
        self.index = index
        self.clock = clock
        self.toolName = toolName
        self.toolCallID = toolCallID
        self.start = start
        self.end = end
        self.counts = counts
        self.flags = flags
    }
}

/// The events §4.3 charges to one step.
public struct HydrangeaTraceStepSlice: Sendable, Hashable, Codable {
    public let turn: Int
    public let step: Int
    public let events: [HydrangeaTraceEvent]
    /// Whether the slice is closed (the next step started, or the turn ended).
    public let closed: Bool

    public init(turn: Int, step: Int, events: [HydrangeaTraceEvent], closed: Bool) {
        self.turn = turn
        self.step = step
        self.events = events
        self.closed = closed
    }
}

/// How much of a trace the reader can vouch for.
public enum HydrangeaTraceCompleteness: Sendable, Hashable, Codable {
    /// Everything through this cursor is sealed.
    case sealedThrough(HydrangeaTraceCursor)
    /// A live tail (B5's frame) vouches for everything received through this time.
    case liveThrough(ms: UInt64)
    /// Events after the last one held may never have left the producer.
    case openTail(lastMs: UInt64)
}

/// Why evidence is unknown rather than absent.
public enum HydrangeaTraceUnknownReason: Sendable, Hashable, Codable {
    /// An environment active in the slice lacks the facet (its id).
    case facetMissing(environment: String)
    /// No environment is known for the slice at all.
    case noEnvironment
    /// A `gap` falls in the window.
    case gap
    /// Another member of a shared lock identity may have absorbed this window's kernel events.
    case sharedSubject
    /// The slice is not covered by what the reader holds.
    case openTail
    /// The step clock was not A4's, so the step's bounds are tool-call bounds.
    case basisNotA4
}

/// Tri-state evidence (§4.3): `notObserved` only when coverage, continuity and completeness all hold.
public enum HydrangeaTraceEvidence: Sendable, Hashable, Codable {
    /// Event ids.
    case observed([String])
    case notObserved
    case unknown([HydrangeaTraceUnknownReason])

    public var isObserved: Bool {
        if case .observed = self { return true }
        return false
    }
}

/// What B7 reads about one step.
public struct HydrangeaTraceStepSummary: Sendable, Hashable, Codable {
    public let turn: Int
    public let step: Int
    /// From `agentStep`: B7's tool-kind policy input (in-process tools leave no tool evidence).
    public let toolNames: [String]
    /// `privateNetwork` ∪ `internet`, from a process that is not the agent runtime.
    public let networkReach: HydrangeaTraceEvidence
    /// Scope ∈ {sharedMount, host, unknown}.
    public let outsideWorktreeWrite: HydrangeaTraceEvidence
    /// Reported separately; B7 decides (open point 5).
    public let gitDirWrite: HydrangeaTraceEvidence
    public let credentialRead: HydrangeaTraceEvidence
    public let refusals: Int
    /// The intersection over environments active in the slice.
    public let coverage: HydrangeaTraceCoverage
    public let completeness: HydrangeaTraceCompleteness

    public init(
        turn: Int, step: Int, toolNames: [String], networkReach: HydrangeaTraceEvidence,
        outsideWorktreeWrite: HydrangeaTraceEvidence, gitDirWrite: HydrangeaTraceEvidence,
        credentialRead: HydrangeaTraceEvidence, refusals: Int, coverage: HydrangeaTraceCoverage,
        completeness: HydrangeaTraceCompleteness
    ) {
        self.turn = turn
        self.step = step
        self.toolNames = toolNames
        self.networkReach = networkReach
        self.outsideWorktreeWrite = outsideWorktreeWrite
        self.gitDirWrite = gitDirWrite
        self.credentialRead = credentialRead
        self.refusals = refusals
        self.coverage = coverage
        self.completeness = completeness
    }
}

/// An environment's coverage over time, as `coverage(sessionID:)` reports it.
public struct HydrangeaTraceEnvironmentCoverage: Sendable, Hashable, Codable {
    public let environment: HydrangeaTraceEnvironmentRef
    public let coverage: HydrangeaTraceCoverage
    public let sinceMs: UInt64

    public init(
        environment: HydrangeaTraceEnvironmentRef, coverage: HydrangeaTraceCoverage, sinceMs: UInt64
    ) {
        self.environment = environment
        self.coverage = coverage
        self.sinceMs = sinceMs
    }
}
