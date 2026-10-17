import Foundation
import HydrangeaProtocol

/// Step slices, step summaries and the step index, computed from a session's events in
/// `(generation, seq)` order (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.3).
///
/// **The slice of step N** in turn T: every event charged to N (its index, its `overlaps`, or a
/// `late` placement), plus the `betweenSteps` events after N that arrived before the next step of
/// the turn started. The slice is *closed* once a later step starts or the turn ends; an
/// interrupted step's slice runs to the end of what was received.
///
/// **Evidence is tri-state.** `observed` lists the event ids that show the effect. Otherwise it is
/// `notObserved` only when all three hold: every environment active in the slice has the facet,
/// no gap (or shared-subject mark) falls in the window, and the reader's completeness covers the
/// slice. Anything less is `unknown`, with every reason that applied.
public struct HydrangeaTraceSummarizer: Sendable {
    public let lateGraceMs: UInt64

    public init(lateGraceMs: UInt64 = HydrangeaTraceStepClock.defaultLateGraceMs) {
        self.lateGraceMs = lateGraceMs
    }

    // MARK: Slices

    struct Bounds {
        var start: HydrangeaTraceEvent?
        /// The event that ends the slice's `betweenSteps` tail: the next step's start, or the
        /// turn's end.
        var boundary: HydrangeaTraceEvent?
        /// The event that closed step N itself: its A4 completion, its tool result on a tool-call
        /// clock, or the turn's end.
        var closer: HydrangeaTraceEvent?

        /// The later of the two, once both exist: nothing more can be charged to the step after
        /// it. Nil while the slice is still open.
        var through: HydrangeaTraceEvent? {
            guard let boundary, let closer else { return nil }
            return boundary.cursor > closer.cursor ? boundary : closer
        }
    }

    func bounds(_ events: [HydrangeaTraceEvent], turn: Int, step: Int) -> Bounds {
        var bounds = Bounds()
        for event in events {
            if let eventTurn = event.attribution.turn, eventTurn > turn, bounds.start != nil {
                bounds.boundary = bounds.boundary ?? event
                bounds.closer = bounds.closer ?? event
                break
            }
            guard event.attribution.turn == turn else { continue }
            if bounds.start == nil, event.attribution.step.charges(step) {
                bounds.start = event
                continue
            }
            guard bounds.start != nil, case .agentStep(let agent) = event.body else { continue }
            switch agent.phase.known {
            case .stepStarted?, .toolCall?:
                if bounds.boundary == nil,
                    let index = agent.stepIndex ?? event.attribution.step.index, index > step
                {
                    bounds.boundary = event
                }
            case .stepCompleted?:
                if bounds.closer == nil, agent.stepIndex == step { bounds.closer = event }
            case .toolResult?:
                if bounds.closer == nil, event.attribution.step.index == step,
                    event.attribution.step.clock == .toolCall
                {
                    bounds.closer = event
                }
            case .turnEnded?:
                bounds.boundary = bounds.boundary ?? event
                bounds.closer = bounds.closer ?? event
            default:
                break
            }
            if bounds.boundary != nil, bounds.closer != nil { break }
        }
        return bounds
    }

    public func slice(
        _ events: [HydrangeaTraceEvent], turn: Int, step: Int
    ) -> HydrangeaTraceStepSlice {
        let bounds = bounds(events, turn: turn, step: step)
        let members = events.filter { member($0, turn: turn, step: step, boundary: bounds.boundary) }
        return HydrangeaTraceStepSlice(
            turn: turn, step: step, events: members, closed: bounds.through != nil)
    }

    private func member(
        _ event: HydrangeaTraceEvent, turn: Int, step: Int, boundary: HydrangeaTraceEvent?
    ) -> Bool {
        guard event.attribution.turn == turn else { return false }
        let ref = event.attribution.step
        if ref.charges(step) { return true }
        guard ref.phase == .betweenSteps, ref.after == step else { return false }
        return boundary.map { event.cursor < $0.cursor } ?? true
    }

    // MARK: Summary

    public func summary(
        _ events: [HydrangeaTraceEvent], turn: Int, step: Int,
        completeness: HydrangeaTraceCompleteness
    ) -> HydrangeaTraceStepSummary {
        let bounds = bounds(events, turn: turn, step: step)
        let slice = events.filter { member($0, turn: turn, step: step, boundary: bounds.boundary) }
        let windowEnd = (bounds.through ?? bounds.boundary)?.cursor
        let windowStart = bounds.start?.cursor

        var toolNames: [String] = []
        for event in slice {
            if case .agentStep(let agent) = event.body, let name = agent.toolName,
                !toolNames.contains(name)
            {
                toolNames.append(name)
            }
        }

        // Environments active in the slice: those its events came from, and every environment
        // attached to the session by the slice's end, each at its newest declared coverage.
        var coverageByEnvironment: [String: HydrangeaTraceCoverage] = [:]
        for event in events {
            if let windowEnd, event.cursor >= windowEnd { break }
            if case .environment(let environment) = event.body {
                coverageByEnvironment[environment.environment.id] = environment.coverage
            }
        }
        for event in slice where event.attribution.source != .agent {
            let id = event.attribution.environment.id
            let declared = coverageByEnvironment[id] ?? event.attribution.coverage
            coverageByEnvironment[id] = declared.intersection(event.attribution.coverage)
        }
        let environments = coverageByEnvironment.keys.sorted()
        let coverage = environments.isEmpty
            ? HydrangeaTraceCoverage.unknown
            : environments.dropFirst().reduce(coverageByEnvironment[environments[0]]!) {
                $0.intersection(coverageByEnvironment[$1]!)
            }

        // Gaps in the window: placed in the slice, or sequenced between the step's start and its
        // boundary wherever they were placed.
        var gapReasons: [HydrangeaTraceUnknownReason] = []
        for event in events {
            guard case .gap(let gap) = event.body else { continue }
            let inSlice = slice.contains { $0.cursor == event.cursor }
            let inWindow = windowStart.map { start in
                event.cursor >= start && (windowEnd.map { event.cursor < $0 } ?? true)
            } ?? false
            guard inSlice || inWindow else { continue }
            let reason: HydrangeaTraceUnknownReason =
                gap.reason == .sharedSubject ? .sharedSubject : .gap
            if !gapReasons.contains(reason) { gapReasons.append(reason) }
        }

        let covered = covers(completeness, boundary: bounds.through)
        let clock = (bounds.start ?? slice.first)?.attribution.step.clock
        var common: [HydrangeaTraceUnknownReason] = gapReasons
        if !covered { common.append(.openTail) }
        if clock != .a4 { common.append(.basisNotA4) }

        func evidence(
            facet: HydrangeaTraceCoverage.Facet, matches: (HydrangeaTraceEvent) -> Bool
        ) -> HydrangeaTraceEvidence {
            let hits = slice.filter { event in
                event.attribution.verdict != .denied && matches(event)
            }
            if !hits.isEmpty { return .observed(hits.map(\.id)) }
            var reasons: [HydrangeaTraceUnknownReason] = []
            if environments.isEmpty { reasons.append(.noEnvironment) }
            for id in environments where !(coverageByEnvironment[id]!.has(facet)) {
                reasons.append(.facetMissing(environment: id))
            }
            reasons += common
            return reasons.isEmpty ? .notObserved : .unknown(reasons)
        }

        let networkReach = evidence(facet: .network) { event in
            guard case .networkConnect(let connect) = event.body,
                event.attribution.process?.role != .agentRuntime
            else { return false }
            switch connect.scope {
            case .known(.privateNetwork), .known(.internet), .known(.unknown), .unknown: return true
            case .known(.unix), .known(.loopback), .known(.hostService): return false
            }
        }
        let outsideWorktreeWrite = evidence(facet: .fileWrites) { event in
            // The backend CLI's own transcript and settings writes land in the agent home, a
            // shared mount: they are not a tool's side effect (§2.5).
            guard case .fileWrite(let write) = event.body,
                event.attribution.process?.role != .agentRuntime
            else { return false }
            switch write.scope {
            case .known(.sharedMount), .known(.host), .known(.unknown), .unknown: return true
            case .known(.worktree), .known(.gitDir), .known(.containerLocal): return false
            }
        }
        let gitDirWrite = evidence(facet: .fileWrites) { event in
            guard case .fileWrite(let write) = event.body else { return false }
            return write.scope == .gitDir
        }
        let credentialRead = evidence(facet: .credentialReads) { event in
            // The CLI reading its own login is not a tool reading a credential (§2.5).
            guard case .credentialRead = event.body,
                event.attribution.process?.role != .agentRuntime
            else { return false }
            return true
        }
        let refusals = slice.filter {
            $0.attribution.verdict == .wouldDeny || $0.attribution.verdict == .denied
        }.count

        return HydrangeaTraceStepSummary(
            turn: turn, step: step, toolNames: toolNames, networkReach: networkReach,
            outsideWorktreeWrite: outsideWorktreeWrite, gitDirWrite: gitDirWrite,
            credentialRead: credentialRead, refusals: refusals, coverage: coverage,
            completeness: completeness)
    }

    /// Whether what the reader holds covers the slice. A closed slice (`boundary` is the later of
    /// the next step's start and the step's own close) is covered by a seal through it, or a live
    /// tail past it plus the late grace. An open (interrupted) slice is covered only by a live tail:
    /// the residual window is that tail's cadence (§4.3).
    func covers(
        _ completeness: HydrangeaTraceCompleteness, boundary: HydrangeaTraceEvent?
    ) -> Bool {
        switch (completeness, boundary) {
        case (.sealedThrough(let cursor), let boundary?):
            return cursor >= boundary.cursor
        case (.liveThrough(let ms), let boundary?):
            return ms >= boundary.atMs + lateGraceMs
        case (.liveThrough, nil):
            return true
        case (.sealedThrough, nil), (.openTail, _):
            return false
        }
    }

    // MARK: Step index

    /// One entry per step that has a start event, in order.
    public func stepIndex(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceStepIndexEntry] {
        var keys: [HydrangeaTraceStepKey] = []
        var seen = Set<HydrangeaTraceStepKey>()
        for event in events {
            guard let turn = event.attribution.turn, case .agentStep(let agent) = event.body,
                agent.phase == .stepStarted || agent.phase == .toolCall,
                let index = event.attribution.step.index
            else { continue }
            let key = HydrangeaTraceStepKey(turn: turn, index: index)
            if seen.insert(key).inserted { keys.append(key) }
        }
        return keys.map { key in
            let bounds = bounds(events, turn: key.turn, step: key.index)
            let slice = events.filter {
                member($0, turn: key.turn, step: key.index, boundary: bounds.boundary)
            }
            var counts: [String: Int] = [:]
            var flags = HydrangeaTraceStepFlags()
            var toolName: String?
            var toolCallID: String?
            for event in slice {
                // The backend CLI's own traffic and writes stay in the counts but raise no flag.
                let runtime = event.attribution.process?.role == .agentRuntime
                counts[event.body.type, default: 0] += 1
                if let verdict = event.attribution.verdict, verdict != .observed {
                    flags.refusal = true
                }
                switch event.body {
                case .agentStep(let agent):
                    toolName = toolName ?? agent.toolName
                    toolCallID = toolCallID ?? agent.toolCallID
                case .networkConnect(let connect):
                    if !runtime, connect.scope == .privateNetwork || connect.scope == .internet {
                        flags.network = true
                    }
                case .fileWrite(let write):
                    if !runtime, write.scope != .worktree && write.scope != .containerLocal {
                        flags.outsideWorktreeWrite = true
                    }
                case .credentialRead: if !runtime { flags.credentialRead = true }
                case .gap: flags.gap = true
                default: break
                }
            }
            return HydrangeaTraceStepIndexEntry(
                turn: key.turn, index: key.index, clock: bounds.start?.attribution.step.clock,
                toolName: toolName, toolCallID: toolCallID,
                start: bounds.start?.cursor ?? slice.first!.cursor, end: bounds.through?.cursor,
                counts: counts, flags: flags)
        }
    }
}

/// The recommended B7 mapping from a step summary (§4.3). The decision is B7's: this is the
/// table the plan recommends, with B7's tool-name lists as inputs.
public struct HydrangeaTraceRedoPolicy: Sendable {
    public enum Recommendation: Sendable, Hashable {
        case rerun
        case ask([Reason])
    }

    public enum Reason: Sendable, Hashable {
        /// The trace shows the effect.
        case observed(Effect)
        /// The trace cannot rule the effect out, and the step's tool can act.
        case unknown(Effect, [HydrangeaTraceUnknownReason])
        /// The tool acts inside the agent's own process, so it leaves no tool evidence (§2.5).
        case inProcessTool(String)
    }

    public enum Effect: String, Sendable, Hashable {
        case networkReach, outsideWorktreeWrite, gitDirWrite, credentialRead
    }

    /// Read-only in-process tools: `unknown` evidence does not make them ask.
    public var pureTools: Set<String>
    /// In-process tools that reach the network: always ask.
    public var inProcessNetworkTools: Set<String>
    /// Whether a git dir write asks (open point 5; B7 decides).
    public var gitDirWritesAsk: Bool

    public init(
        pureTools: Set<String> = ["Read", "Grep", "Glob", "LS", "TodoWrite"],
        inProcessNetworkTools: Set<String> = ["WebFetch", "WebSearch"],
        gitDirWritesAsk: Bool = true
    ) {
        self.pureTools = pureTools
        self.inProcessNetworkTools = inProcessNetworkTools
        self.gitDirWritesAsk = gitDirWritesAsk
    }

    public func recommend(_ summary: HydrangeaTraceStepSummary) -> Recommendation {
        var reasons: [Reason] = summary.toolNames
            .filter { inProcessNetworkTools.contains($0) }
            .map { .inProcessTool($0) }
        let pure = !summary.toolNames.isEmpty && summary.toolNames.allSatisfy(pureTools.contains)
        var effects: [(Effect, HydrangeaTraceEvidence)] = [
            (.networkReach, summary.networkReach),
            (.outsideWorktreeWrite, summary.outsideWorktreeWrite),
            (.credentialRead, summary.credentialRead),
        ]
        if gitDirWritesAsk { effects.append((.gitDirWrite, summary.gitDirWrite)) }
        for (effect, evidence) in effects {
            switch evidence {
            case .observed: reasons.append(.observed(effect))
            case .unknown(let why) where !pure: reasons.append(.unknown(effect, why))
            case .unknown, .notObserved: break
            }
        }
        return reasons.isEmpty ? .rerun : .ask(reasons)
    }
}
