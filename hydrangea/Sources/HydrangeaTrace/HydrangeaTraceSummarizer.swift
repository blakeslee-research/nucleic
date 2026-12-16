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

        // Environments active in the slice (owner's ruling X-8, "only what the step used"), each at
        // its newest declared coverage from the `environment` events before the window's end:
        //  (i)   an environment that produced a non-agent event in the slice;
        //  (ii)  the place the step's tool call ran, as the producer stated it on the call's event
        //        or on the event that started the step (see "Agent events" below);
        //  (iii) the session's container environments as of the window's end: the newest declared
        //        container, and any other container still live (declared coverage other than
        //        `none`, the stop mark). A live container a newer one has shadowed stays counted,
        //        so dropping it can never turn a step that acted there, unobserved, into
        //        `notObserved`.
        // An environment attached earlier and not used in the step (a `host_exec` in turn 0, a
        // macOS VM) no longer taints it. The wire has no detach event, so a background process an
        // earlier step left running in such an environment is not seen (the ruling's accepted risk).
        //
        // **Agent events.** A tool call is tied to its step by its call id, never by the order of
        // events: the adapters announce a call (`toolCallStarted`) before the event that starts
        // its step, so the announcement lands in the previous step while the step's own start
        // carries the same target (the node stamps both). A call event whose call id a stamped
        // start in ANOTHER step names is counted there only; one with no such start counts where
        // it was placed. A step start the node could not stamp (its in-memory table of pending
        // calls had lost the call: a paused and continued turn, a restart, more than 64 pending
        // calls; or the call was never announced: a Codex `fileChange`) is tied here instead (see
        // `tie`): to the stamped announcement of the same call id in this step, or else to the
        // newest one earlier in the trace that no step start of that id has followed yet (a call
        // id may be reused), unresolved when such announcements disagree; that stamp is counted
        // in this step. A start this build could not tie carries the "untied" value and is never
        // read by the older rule: with no tie it is unresolved. Each event that states a place is
        // read as one of:
        //  - a reference: that environment, at its declared coverage (`unknown` when it never
        //    declared one);
        //  - "own": the agent's own environment. Nothing extra only when a declared, live
        //    container carries the agent marker (the agent's pid on its `environment` event: the
        //    container that runs THIS session's agent; a scratch box never has one) FOR THIS RUN:
        //    the marked declaration must belong to the step's turn and come after the newest
        //    `turnStarted` of that turn before the step's window opens. The host starts a turn at the
        //    start of every backend run (and again when a run is continued after a takeover, with
        //    the same turn index), before the agent's process exists, so a marker from an earlier
        //    run, or from an earlier process of a continued turn, never vouches for a later run
        //    that may have moved to the host. Otherwise the agent may be running on the host, so
        //    the host is counted at its declared coverage (`unknown`: nothing observes it);
        //  - "unresolved": the call left the agent's own environment, to somewhere nothing can
        //    name. One environment that can never be covered is counted, so the step reads
        //    `unknown` whatever else was declared;
        //  - the producer's own host, with no declared coverage and none on the event (the
        //    placeholder): the event was recorded before places were stated. Such a step is read
        //    by the older rule: every environment declared before the window's end counts, at its
        //    declared coverage. The same holds for a step with nothing stating a place, unless a
        //    stamped event before the window proves the trace is newer (a step with no tool call
        //    at all). The decision is per step: a trace that continued across an upgrade has both
        //    kinds.
        // The older rule counts only environments that DECLARED themselves, and the host and the
        // unresolved value never do. So wherever it is applied to a step of a trace that states
        // places (a stamped event precedes the step) the host is counted too, at its declared
        // coverage or `unknown`. And a step start that stays untied in a trace that states places
        // (a stamped event precedes it) is never read by it: the call it started may have acted
        // anywhere, so it adds the unresolved environment. Every one of these can only turn a
        // `notObserved` into an `unknown`: a prompt too many, never one too few. A trace recorded
        // entirely by the older build (every tool-call event a placeholder, none stamped) reads
        // exactly as before, whatever is declared (the owner's decision: keep the old rule for
        // old traces).
        var declared: [String: HydrangeaTraceCoverage] = [:]
        var containers: [String] = []
        // The containers whose declaration carried the agent's pid IN THIS RUN: they run this
        // session's agent. A marked declaration vouches for the step only when it belongs to the
        // step's RUN: it is of the step's turn, it comes after the newest `turnStarted` of that turn
        // before the step's window opens (events are walked in cursor order, so a later one empties
        // the set), and it comes BEFORE the next `turnStarted` of that turn. A `turnStarted` at or
        // after the window's opening (a run continued after a takeover, with the same turn index,
        // perhaps in a container) starts the NEXT run: it neither takes the marker from the step that
        // was running when it came, nor lets anything that run declares vouch for that step (the step
        // may have run on the host). A marked declaration made inside the window but before any such
        // `turnStarted` is of the step's own run (the agent restarted, or its start reached the trace
        // after the step began), and counts. A marked declaration of another turn never counts.
        var agentContainers = Set<String>()
        var nextRunStarted = false
        let runBoundary = windowStart ?? windowEnd
        for event in events {
            if let windowEnd, event.cursor >= windowEnd { break }
            if event.attribution.turn == turn, case .agentStep(let agent) = event.body,
                agent.phase == .turnStarted
            {
                if runBoundary.map({ event.cursor < $0 }) ?? true {
                    agentContainers.removeAll()
                } else {
                    nextRunStarted = true
                }
                continue
            }
            guard case .environment(let environment) = event.body else { continue }
            let id = environment.environment.id
            declared[id] = environment.coverage
            if environment.environment.kind.known == .container {
                containers.removeAll { $0 == id }
                containers.append(id)
                if environment.agentPid != nil, event.attribution.turn == turn, !nextRunStarted {
                    agentContainers.insert(id)
                }
            }
        }
        var coverageByEnvironment: [String: HydrangeaTraceCoverage] = [:]
        for id in containers {
            if id == containers.last || declared[id] != HydrangeaTraceCoverage.none {
                coverageByEnvironment[id] = declared[id]
            }
        }
        for event in slice where event.attribution.source != .agent {
            let id = event.attribution.environment.id
            let known = coverageByEnvironment[id] ?? declared[id] ?? event.attribution.coverage
            coverageByEnvironment[id] = known.intersection(event.attribution.coverage)
        }

        enum Stamp { case placeholder, untied, own, unresolved, reference }
        func stamp(_ event: HydrangeaTraceEvent) -> Stamp {
            let attribution = event.attribution
            if attribution.environment.isUntiedToolTarget { return .untied }
            if attribution.environment.isUnresolvedToolTarget { return .unresolved }
            if attribution.environment.isOwnToolTarget { return .own }
            let producer = HydrangeaTraceEnvironmentRef(.host, id: attribution.host)
            let unattributed = attribution.environment == producer
                && declared[attribution.environment.id] == nil && !attribution.coverage.isKnown
            return unattributed ? .placeholder : .reference
        }
        func agentStep(_ event: HydrangeaTraceEvent) -> HydrangeaTraceAgentStep? {
            guard event.attribution.source == .agent, case .agentStep(let agent) = event.body
            else { return nil }
            return agent
        }
        // The calls whose own step start (another step than this one) states a place.
        var startedElsewhere: [String: HydrangeaTraceEnvironmentRef] = [:]
        for event in events where event.attribution.turn == turn {
            guard let agent = agentStep(event), agent.phase == .stepStarted,
                let callID = agent.toolCallID, let index = agent.stepIndex, index != step,
                stamp(event) != .placeholder, stamp(event) != .untied
            else { continue }
            startedElsewhere[callID] = event.attribution.environment
        }
        /// Whether an event that started a step or announced a call, and states a place, comes
        /// before `limit` (any such event when `limit` is nil): the trace states places from there on.
        func statedBefore(_ limit: HydrangeaTraceCursor?) -> Bool {
            events.contains { event in
                guard limit.map({ event.cursor < $0 }) ?? true, let agent = agentStep(event),
                    agent.phase == .toolCall || agent.phase == .stepStarted
                else { return false }
                return stamp(event) != .placeholder
            }
        }
        /// A stamped event that announces call `callID` (a placeholder, an untied or a start never does).
        func announcement(_ candidate: HydrangeaTraceEvent, _ callID: String) -> Bool {
            guard let other = agentStep(candidate), other.phase == .toolCall,
                other.toolCallID == callID
            else { return false }
            switch stamp(candidate) {
            case .placeholder, .untied: return false
            case .own, .unresolved, .reference: return true
            }
        }
        enum Tie { case announced(HydrangeaTraceEvent), ambiguous, none }
        /// The announcement a step start whose call the node could not tie is this step's. A call
        /// id is not trusted to be unique, so:
        ///  - an announcement INSIDE this step, placed after the start (the call announced after
        ///    its step started), is this step's, whatever older announcements of the id exist,
        ///    unless a step start of the same id in another step (stamped or not) follows it: then
        ///    it is that later start's (a reused id announced early, before its own step started;
        ///    review 6 F2). Two of this step's that disagree cannot be told apart: ambiguous;
        ///  - otherwise one announced earlier in the trace, but never one a step start of the same
        ///    id (another step, stamped or not) already followed: that announcement belonged to
        ///    that start. Of the announcements since the newest such start, the newest is this
        ///    step's; when they disagree about the place it cannot be told which: ambiguous.
        func tie(_ start: HydrangeaTraceEvent, _ agent: HydrangeaTraceAgentStep) -> Tie {
            guard let callID = agent.toolCallID else { return .none }
            /// A start of call `callID` in another step than this one.
            func startsAnotherStep(_ event: HydrangeaTraceEvent) -> Bool {
                guard let other = agentStep(event), other.phase == .stepStarted,
                    other.toolCallID == callID
                else { return false }
                return !(event.attribution.turn == turn
                    && (other.stepIndex ?? event.attribution.step.index) == step)
            }
            let later = slice.filter { candidate in
                candidate.cursor > start.cursor && announcement(candidate, callID)
                    && !events.contains { $0.cursor > candidate.cursor && startsAnotherStep($0) }
            }
            if let first = later.first {
                return later.allSatisfy { $0.attribution.environment == first.attribution.environment }
                    ? .announced(first) : .ambiguous
            }
            var candidates: [HydrangeaTraceEvent] = []
            for event in events where event.cursor < start.cursor {
                guard let other = agentStep(event), other.toolCallID == callID else { continue }
                if other.phase == .stepStarted {
                    guard startsAnotherStep(event) else { continue }
                    candidates.removeAll()
                } else if announcement(event, callID) {
                    candidates.append(event)
                }
            }
            guard let newest = candidates.last else { return .none }
            return candidates.allSatisfy {
                $0.attribution.environment == newest.attribution.environment
            } ? .announced(newest) : .ambiguous
        }
        var stated: [(event: HydrangeaTraceEvent, stamp: Stamp)] = []
        var placeholderToolCall = false
        var placeholderStart = false
        for event in slice {
            guard let agent = agentStep(event) else { continue }
            let kind = stamp(event)
            if kind != .placeholder, agent.phase == .toolCall, let callID = agent.toolCallID,
                startedElsewhere[callID] == event.attribution.environment
            {
                continue
            }
            if kind == .placeholder, agent.phase == .toolCall { placeholderToolCall = true }
            if kind == .placeholder || kind == .untied, agent.phase == .stepStarted {
                // A step start nothing stamped (the older placeholder), or that this build stamped
                // "untied". Tied first through the trace, to the stamped announcement of its call
                // id that is its own (see `tie`), which counts as this step's.
                switch tie(event, agent) {
                case .announced(let announced):
                    stated.append((announced, stamp(announced)))
                    continue
                case .ambiguous:
                    stated.append((event, .unresolved))
                    continue
                case .none:
                    break
                }
                // Untied. A start of this build says so ("untied"): the call may have acted
                // anywhere, whatever precedes it. A start of an older build (the placeholder),
                // in a trace that already states places, is read the same way; with nothing
                // stated before it, it keeps the older rule.
                if kind == .untied || statedBefore(event.cursor) {
                    stated.append((event, .unresolved))
                    continue
                }
                placeholderStart = true
            }
            stated.append((event, kind))
        }
        let stampedInStep = stated.contains { $0.stamp != .placeholder }
        let stampedBefore = statedBefore(windowEnd)
        let olderRule = placeholderToolCall
            || (!stampedInStep && (placeholderStart || !stampedBefore))
        // Where an agent that is not in a container runs: the host. Its id is the one the shell
        // feed and the app's host reference use.
        let hostID = "host"
        func countHost() {
            if coverageByEnvironment[hostID] == nil {
                coverageByEnvironment[hostID] = declared[hostID] ?? .unknown
            }
        }
        if olderRule {
            for (id, declaredCoverage) in declared where coverageByEnvironment[id] == nil {
                coverageByEnvironment[id] = declaredCoverage
            }
            // The host never declares, so the older rule alone would leave it out.
            if statedBefore(windowStart) { countHost() }
        }
        // A declared, live container that runs this session's agent: where "own" calls ran.
        let agentRunsInAContainer = containers.contains {
            agentContainers.contains($0) && declared[$0] != HydrangeaTraceCoverage.none
        }
        for (event, kind) in stated {
            switch kind {
            case .placeholder:
                break
            case .own:
                if !agentRunsInAContainer { countHost() }
            case .unresolved, .untied:
                coverageByEnvironment[HydrangeaTraceEnvironmentRef.unresolvedToolTarget.id] = .unknown
            case .reference:
                let id = event.attribution.environment.id
                if coverageByEnvironment[id] == nil {
                    coverageByEnvironment[id] = declared[id] ?? event.attribution.coverage
                }
            }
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
