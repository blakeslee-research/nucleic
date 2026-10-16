import HydrangeaProtocol
import HydrangeaTrace

/// A step as the trace numbers it: the host's turn index and A4's 0-based step within it.
public struct HydrangeaRedoStep: Codable, Sendable, Hashable, Comparable {
    public var turn: Int
    public var step: Int

    public init(turn: Int, step: Int) {
        self.turn = turn
        self.step = step
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.turn, lhs.step) < (rhs.turn, rhs.step)
    }
}

/// Why a takeover asks the owner instead of re-running the interrupted step (B7).
public enum HydrangeaRedoReason: String, Codable, Sendable, Hashable, CaseIterable {
    /// The trace shows the step reached the network (a connect outside loopback, or an in-process
    /// network tool such as `WebFetch`).
    case networkReach
    /// The trace shows a write outside the worktree (a shared mount, the host, an unknown scope,
    /// or the repository's git dir while `gitDirWritesAsk`).
    case outsideWorktreeWrite
    /// The trace shows a tool read a credential.
    case credentialRead
    /// The trace cannot vouch for the step: no trace here, no data for the step, or evidence it
    /// could not rule out (a missing facet, a gap, an unsealed tail).
    case traceUnavailable
}

/// What a takeover does about the step the dead owner was in (B7): re-run it from the last
/// accepted checkpoint, or ask the owner first.
public struct HydrangeaRedoDecision: Codable, Sendable, Hashable {
    public enum Action: String, Codable, Sendable, Hashable {
        case rerun
        case ask
    }

    public var action: Action
    /// The accepted checkpoint a re-run resumes from; nil when the checkpoint names no turn.
    public var after: HydrangeaRedoStep?
    /// The steps after the checkpoint that a re-run repeats, as the trace holds them.
    public var steps: [HydrangeaRedoStep]
    /// Empty exactly when `action` is `.rerun`; otherwise in `HydrangeaRedoReason` order.
    public var reasons: [HydrangeaRedoReason]
    /// The tools those steps called, for the owner's prompt.
    public var toolNames: [String]
    /// Why the evidence was unknown, when `traceUnavailable` came from the summaries.
    public var unknown: [HydrangeaTraceUnknownReason]
    /// The trace event ids behind the observed reasons.
    public var evidence: [String]

    public init(
        action: Action, after: HydrangeaRedoStep?, steps: [HydrangeaRedoStep] = [],
        reasons: [HydrangeaRedoReason] = [], toolNames: [String] = [],
        unknown: [HydrangeaTraceUnknownReason] = [], evidence: [String] = []
    ) {
        self.action = action
        self.after = after
        self.steps = steps
        self.reasons = reasons
        self.toolNames = toolNames
        self.unknown = unknown
        self.evidence = evidence
    }

    public var reruns: Bool { action == .rerun }
}

/// What the trace holds about a session's turn, as the redo policy reads it: the turn's step index
/// and a summary for each step after the checkpoint (`HydrangeaNodeTrace.steps`/`stepSummary`).
public struct HydrangeaRedoTraceView: Sendable, Hashable {
    public var index: [HydrangeaTraceStepIndexEntry]
    public var summaries: [Int: HydrangeaTraceStepSummary]

    public init(
        index: [HydrangeaTraceStepIndexEntry], summaries: [Int: HydrangeaTraceStepSummary]
    ) {
        self.index = index
        self.summaries = summaries
    }
}

/// The owner's B7 rule (2026-10-08), as a pure function: after a takeover the new owner re-runs
/// the interrupted step unless the trace shows it reached the network or wrote outside the
/// worktree, in which case it asks the owner. A credential read the summary flags asks too.
///
/// Never a silent re-run without evidence: no trace, no step after the checkpoint in it, or a step
/// whose evidence is `unknown` (and whose tools are not all read-only) asks with
/// `traceUnavailable`. Each step's summary goes through `HydrangeaTraceRedoPolicy`, C3's table for
/// B7 (HYDRANGEA_TRACE_C3_PLAN §4.3), with this policy's tool lists.
public struct HydrangeaRedoPolicy: Codable, Sendable, Equatable {
    /// Off: a takeover decides nothing and the session waits for the user, as before B7.
    public var enabled: Bool
    /// Read-only in-process tools: `unknown` evidence does not make a step of only these ask.
    public var pureTools: [String]
    /// In-process tools that reach the network. They leave no kernel evidence, so their name
    /// alone asks with `networkReach`.
    public var inProcessNetworkTools: [String]
    /// Whether a write to the repository's git dir counts as outside the worktree (C3 open point
    /// 5). On until the owner settles it: a re-run could repeat a commit or a ref move.
    public var gitDirWritesAsk: Bool

    public static let defaultPureTools = ["Glob", "Grep", "LS", "Read", "TodoWrite"]
    public static let defaultInProcessNetworkTools = ["WebFetch", "WebSearch"]

    public init(
        enabled: Bool = true, pureTools: [String] = Self.defaultPureTools,
        inProcessNetworkTools: [String] = Self.defaultInProcessNetworkTools,
        gitDirWritesAsk: Bool = true
    ) {
        self.enabled = enabled
        self.pureTools = pureTools
        self.inProcessNetworkTools = inProcessNetworkTools
        self.gitDirWritesAsk = gitDirWritesAsk
    }

    /// Decides for the steps after `after` in its turn. `after` nil (the checkpoint names no turn)
    /// or `trace` nil (no trace here, or it could not be read) asks with `traceUnavailable`.
    public func decide(
        after: HydrangeaRedoStep?, trace: HydrangeaRedoTraceView?
    ) -> HydrangeaRedoDecision {
        guard let after, let trace else {
            return HydrangeaRedoDecision(action: .ask, after: after, reasons: [.traceUnavailable])
        }
        let entries = trace.index
            .filter { $0.turn == after.turn && $0.index > after.step }
            .sorted { $0.index < $1.index }
        let steps = entries.map { HydrangeaRedoStep(turn: $0.turn, step: $0.index) }
        guard !entries.isEmpty else {
            // The step never reached the trace: it may not have started, or its start never
            // replicated. Either way nothing vouches for it.
            return HydrangeaRedoDecision(action: .ask, after: after, reasons: [.traceUnavailable])
        }
        let table = HydrangeaTraceRedoPolicy(
            pureTools: Set(pureTools), inProcessNetworkTools: Set(inProcessNetworkTools),
            gitDirWritesAsk: gitDirWritesAsk)
        var reasons = Set<HydrangeaRedoReason>()
        var toolNames: [String] = []
        var unknown: [HydrangeaTraceUnknownReason] = []
        var evidence: [String] = []
        for entry in entries {
            guard let summary = trace.summaries[entry.index] else {
                reasons.insert(.traceUnavailable)
                if let name = entry.toolName, !toolNames.contains(name) { toolNames.append(name) }
                continue
            }
            for name in summary.toolNames where !toolNames.contains(name) { toolNames.append(name) }
            guard case .ask(let asks) = table.recommend(summary) else { continue }
            for ask in asks {
                switch ask {
                case .observed(let effect):
                    reasons.insert(Self.reason(for: effect))
                    for id in Self.eventIDs(effect, in: summary) where !evidence.contains(id) {
                        evidence.append(id)
                    }
                case .inProcessTool:
                    reasons.insert(.networkReach)
                case .unknown(_, let why):
                    reasons.insert(.traceUnavailable)
                    for reason in why where !unknown.contains(reason) { unknown.append(reason) }
                }
            }
        }
        let ordered = HydrangeaRedoReason.allCases.filter(reasons.contains)
        return HydrangeaRedoDecision(
            action: ordered.isEmpty ? .rerun : .ask, after: after, steps: steps, reasons: ordered,
            toolNames: toolNames, unknown: unknown, evidence: evidence)
    }

    static func reason(for effect: HydrangeaTraceRedoPolicy.Effect) -> HydrangeaRedoReason {
        switch effect {
        case .networkReach: return .networkReach
        case .outsideWorktreeWrite, .gitDirWrite: return .outsideWorktreeWrite
        case .credentialRead: return .credentialRead
        }
    }

    static func eventIDs(
        _ effect: HydrangeaTraceRedoPolicy.Effect, in summary: HydrangeaTraceStepSummary
    ) -> [String] {
        let evidence: HydrangeaTraceEvidence
        switch effect {
        case .networkReach: evidence = summary.networkReach
        case .outsideWorktreeWrite: evidence = summary.outsideWorktreeWrite
        case .gitDirWrite: evidence = summary.gitDirWrite
        case .credentialRead: evidence = summary.credentialRead
        }
        if case .observed(let ids) = evidence { return ids }
        return []
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case enabled, pureTools, inProcessNetworkTools, gitDirWritesAsk
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled,
            pureTools: try c.decodeIfPresent([String].self, forKey: .pureTools) ?? d.pureTools,
            inProcessNetworkTools: try c.decodeIfPresent(
                [String].self, forKey: .inProcessNetworkTools) ?? d.inProcessNetworkTools,
            gitDirWritesAsk: try c.decodeIfPresent(Bool.self, forKey: .gitDirWritesAsk)
                ?? d.gitDirWritesAsk)
    }

    /// Writes only what differs from the default, so a default policy encodes as `{}`.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        if enabled != d.enabled { try c.encode(enabled, forKey: .enabled) }
        if pureTools != d.pureTools { try c.encode(pureTools, forKey: .pureTools) }
        if inProcessNetworkTools != d.inProcessNetworkTools {
            try c.encode(inProcessNetworkTools, forKey: .inProcessNetworkTools)
        }
        if gitDirWritesAsk != d.gitDirWritesAsk {
            try c.encode(gitDirWritesAsk, forKey: .gitDirWritesAsk)
        }
    }
}
