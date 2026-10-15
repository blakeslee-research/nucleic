import Foundation
import HydrangeaProtocol

/// One session's step clock (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §2.1), fed the session's
/// agent signals in order, and the placement of every other event against it (§2.2).
///
/// **The clock.** A4 markers, when present, open and close steps by their own 0-based index
/// (`clock: a4`). Otherwise a tool call's start opens the turn's next ordinal, numbered from 0 as
/// A4 numbers steps, and the result with the same call id closes it (`clock: toolCall`). Once any
/// A4 marker has been seen the tool-call signals stop opening steps; a tool step already open for
/// the same call id is re-keyed to the A4 index, so the two never count one call twice.
///
/// **Placement**, in order:
/// 1. *Shell lineage.* A shell process is pinned to the step(s) it was first seen in, and its later
///    events go there even after the step closes (background shells). If other steps of the same turn
///    are open when such an event arrives, they are charged too (`overlaps`), so a long-lived shell
///    reused by a later step cannot make that step look clean. A shell first seen outside any step is
///    never pinned and falls through to the window rules.
/// 2. *One open step* (`window`).
/// 3. *Several open steps*: `index` nil, every open index in `overlaps`.
/// 4. *No open step, within `lateGraceMs` of a close* (`late`): the step(s) that just closed.
/// 5. Otherwise no step: `betweenSteps` (with `after`), `beforeFirstStep` (the turn's preamble), or
///    `outsideTurn` under the last turn index. The turn's end also waits out the late grace.
public struct HydrangeaTraceStepClock: Sendable, Equatable {
    public typealias StepRef = HydrangeaTraceStepRef

    public static let defaultLateGraceMs: UInt64 = 1_500

    public let lateGraceMs: UInt64
    /// The current (or, outside a turn, the last) turn index.
    public private(set) var turn: Int?
    public private(set) var inTurn = false
    /// Whether any A4 marker has been seen: the clock is A4's from then on.
    public private(set) var a4 = false
    private var turnEndedAtMs: UInt64?
    /// Open step index → opened at.
    private var open: [Int: UInt64] = [:]
    /// Tool call id → step index, for the current turn.
    private var callSteps: [String: Int] = [:]
    private var nextOrdinal = 0
    /// Steps closed this turn, with when, newest last.
    private var closed: [(index: Int, atMs: UInt64)] = []
    /// Shell id → the turn and steps it was first seen in.
    private var shellPins: [String: (turn: Int, steps: [Int])] = [:]
    /// Shells first seen outside any step: never pinned afterwards.
    private var unpinnedShells: Set<String> = []

    public init(lateGraceMs: UInt64 = Self.defaultLateGraceMs, lastTurn: Int? = nil) {
        self.lateGraceMs = lateGraceMs
        self.turn = lastTurn
    }

    public var clock: HydrangeaTraceOpen<StepRef.Clock> { .known(a4 ? .a4 : .toolCall) }
    public var openSteps: [Int] { open.keys.sorted() }

    // MARK: Agent signals

    /// Advances the clock and returns the `agentStep` body the signal records, placed.
    public mutating func apply(
        _ signal: HydrangeaTraceAgentSignal, atMs: UInt64
    ) -> (turn: Int?, step: StepRef, body: HydrangeaTraceAgentStep) {
        switch signal {
        case .runStarted:
            startTurn()
            return (turn, Self.ref(phase: .beforeFirstStep, basis: .none),
                    HydrangeaTraceAgentStep(phase: .known(.turnStarted)))

        case .turnStarted(let turnIndex):
            startTurn(index: turnIndex)
            return (turn, Self.ref(phase: .beforeFirstStep, basis: .none),
                    HydrangeaTraceAgentStep(phase: .known(.turnStarted)))

        case .stepStarted(let marker):
            ensureTurn()
            a4 = true
            if let callID = marker.toolCallID, let toolStep = callSteps[callID],
                toolStep != marker.stepIndex
            {
                open[toolStep] = nil
            }
            open[marker.stepIndex] = atMs
            if let callID = marker.toolCallID { callSteps[callID] = marker.stepIndex }
            return (turn, inStep(marker.stepIndex),
                    HydrangeaTraceAgentStep(
                        phase: .known(.stepStarted), stepIndex: marker.stepIndex,
                        toolCallID: marker.toolCallID, toolName: marker.toolName))

        case .stepCompleted(let marker):
            ensureTurn()
            a4 = true
            close(marker.stepIndex, atMs: atMs)
            return (turn, inStep(marker.stepIndex),
                    HydrangeaTraceAgentStep(
                        phase: .known(.stepCompleted), stepIndex: marker.stepIndex,
                        toolCallID: marker.toolCallID, toolName: marker.toolName,
                        durability: HydrangeaTraceDurability(marker.durability)))

        case .toolCallStarted(let callID, let toolName):
            ensureTurn()
            let index: Int
            if a4 {
                guard let mapped = callSteps[callID] else {
                    let placed = window(atMs: atMs)
                    return (placed.turn, placed.step,
                            HydrangeaTraceAgentStep(
                                phase: .known(.toolCall), toolCallID: callID, toolName: toolName))
                }
                index = mapped
            } else {
                index = nextOrdinal
                nextOrdinal += 1
                open[index] = atMs
                callSteps[callID] = index
            }
            return (turn, inStep(index),
                    HydrangeaTraceAgentStep(
                        phase: .known(.toolCall), stepIndex: index, toolCallID: callID,
                        toolName: toolName))

        case .toolResult(let callID, let isError):
            ensureTurn()
            guard let index = callSteps[callID] else {
                let placed = window(atMs: atMs)
                return (placed.turn, placed.step,
                        HydrangeaTraceAgentStep(
                            phase: .known(.toolResult), toolCallID: callID, isError: isError))
            }
            if !a4 { close(index, atMs: atMs) }
            return (turn, inStep(index),
                    HydrangeaTraceAgentStep(
                        phase: .known(.toolResult), stepIndex: index, toolCallID: callID,
                        isError: isError))

        case .paused:
            let placed = window(atMs: atMs)
            return (placed.turn, placed.step, HydrangeaTraceAgentStep(phase: .known(.paused)))

        case .turnCompleted, .runFinished:
            let wasInTurn = inTurn
            for index in open.keys.sorted() { close(index, atMs: atMs) }
            if wasInTurn {
                inTurn = false
                turnEndedAtMs = atMs
            }
            return (turn, Self.ref(phase: wasInTurn ? .betweenSteps : .outsideTurn, basis: .none,
                                   after: wasInTurn ? closed.last?.index : nil),
                    HydrangeaTraceAgentStep(phase: .known(.turnEnded)))
        }
    }

    // MARK: Placement

    /// Places a non-agent event that arrived at `atMs`, from shell process `shellID` if known.
    public mutating func place(atMs: UInt64, shellID: String? = nil) -> (turn: Int?, step: StepRef) {
        let placed = window(atMs: atMs)
        guard let shellID, !shellID.isEmpty else { return placed }
        if let pin = shellPins[shellID] {
            var charged = Set(pin.steps)
            if pin.turn == turn {
                charged.formUnion(placed.step.index.map { [$0] } ?? [])
                charged.formUnion(placed.step.overlaps ?? [])
            }
            let steps = charged.sorted()
            if steps.count == 1 {
                return (pin.turn, StepRef(
                    index: steps[0], phase: .known(.inStep), basis: .known(.shellLineage),
                    clock: clock))
            }
            return (pin.turn, StepRef(
                index: pin.steps.count == 1 ? pin.steps[0] : nil, phase: .known(.inStep),
                basis: .known(.shellLineage), clock: clock, overlaps: steps))
        }
        if unpinnedShells.contains(shellID) { return placed }
        let steps = placed.step.index.map { [$0] } ?? placed.step.overlaps ?? []
        if let turn = placed.turn, !steps.isEmpty {
            shellPins[shellID] = (turn, steps)
        } else {
            unpinnedShells.insert(shellID)
        }
        return placed
    }

    /// The window placement (rules 2–5), without touching shell lineage.
    public func window(atMs: UInt64) -> (turn: Int?, step: StepRef) {
        let openSteps = self.openSteps
        if openSteps.count == 1 { return (turn, inStep(openSteps[0])) }
        if openSteps.count > 1 {
            return (turn, StepRef(
                index: nil, phase: .known(.inStep), basis: .known(.window), clock: clock,
                overlaps: openSteps))
        }
        let recent = closed.filter { atMs >= $0.atMs && atMs - $0.atMs <= lateGraceMs }
            .map(\.index)
        let recentSteps = Array(Set(recent)).sorted()
        if recentSteps.count == 1 {
            return (turn, StepRef(
                index: recentSteps[0], phase: .known(.inStep), basis: .known(.late), clock: clock))
        }
        if recentSteps.count > 1 {
            return (turn, StepRef(
                index: nil, phase: .known(.inStep), basis: .known(.late), clock: clock,
                overlaps: recentSteps))
        }
        let inTurnGrace = inTurn
            || (turnEndedAtMs.map { atMs >= $0 && atMs - $0 <= lateGraceMs } ?? false)
        if inTurnGrace {
            if let last = closed.last {
                return (turn, Self.ref(phase: .betweenSteps, basis: .none, after: last.index))
            }
            return (turn, Self.ref(phase: .beforeFirstStep, basis: .none))
        }
        return (turn, Self.ref(phase: .outsideTurn, basis: .none))
    }

    /// Whether an event arriving now would be charged to a step of this session (open, or within
    /// the late grace): §2.4's test for marking the other members of a shared subject.
    public func chargesAStep(atMs: UInt64) -> Bool {
        let step = window(atMs: atMs).step
        return step.index != nil || !(step.overlaps ?? []).isEmpty
    }

    // MARK: Internals

    private mutating func startTurn(index: Int? = nil) {
        for index in open.keys { open[index] = nil }
        turn = index ?? (turn ?? -1) + 1
        inTurn = true
        turnEndedAtMs = nil
        callSteps = [:]
        nextOrdinal = 0
        closed = []
    }

    /// A step signal outside a turn (the host missed the run start) opens one, rather than
    /// filing a step under `outsideTurn`.
    private mutating func ensureTurn() {
        if !inTurn { startTurn() }
    }

    private mutating func close(_ index: Int, atMs: UInt64) {
        guard open.removeValue(forKey: index) != nil else { return }
        closed.append((index, atMs))
    }

    private func inStep(_ index: Int) -> StepRef {
        StepRef(index: index, phase: .known(.inStep), basis: .known(.window), clock: clock)
    }

    private static func ref(
        phase: StepRef.Phase, basis: StepRef.Basis, after: Int? = nil
    ) -> StepRef {
        StepRef(index: nil, phase: .known(phase), basis: .known(basis), after: after)
    }

    public static func == (lhs: HydrangeaTraceStepClock, rhs: HydrangeaTraceStepClock) -> Bool {
        lhs.turn == rhs.turn && lhs.inTurn == rhs.inTurn && lhs.a4 == rhs.a4
            && lhs.open == rhs.open && lhs.openSteps == rhs.openSteps
    }
}

/// The step clocks of every session on this host, and §2.3–2.4's subject handling.
public struct HydrangeaTraceCorrelator: Sendable {
    public let lateGraceMs: UInt64
    public private(set) var clocks: [SessionID: HydrangeaTraceStepClock] = [:]

    public init(lateGraceMs: UInt64 = HydrangeaTraceStepClock.defaultLateGraceMs) {
        self.lateGraceMs = lateGraceMs
    }

    public mutating func apply(
        _ signal: HydrangeaTraceAgentSignal, sessionID: SessionID, atMs: UInt64
    ) -> (turn: Int?, step: HydrangeaTraceStepRef, body: HydrangeaTraceAgentStep) {
        var clock = clocks[sessionID] ?? HydrangeaTraceStepClock(lateGraceMs: lateGraceMs)
        let result = clock.apply(signal, atMs: atMs)
        clocks[sessionID] = clock
        return result
    }

    public mutating func place(
        sessionID: SessionID, atMs: UInt64, shellID: String? = nil
    ) -> (turn: Int?, step: HydrangeaTraceStepRef) {
        var clock = clocks[sessionID] ?? HydrangeaTraceStepClock(lateGraceMs: lateGraceMs)
        let result = clock.place(atMs: atMs, shellID: shellID)
        clocks[sessionID] = clock
        return result
    }

    /// `exact` when the subject has exactly one member session, `lockIdentity` otherwise (§2.3 v1).
    public static func precision(memberCount: Int) -> HydrangeaTraceSubject.Precision {
        memberCount == 1 ? .exact : .lockIdentity
    }

    /// Where each of `members` with an open step (or one within the late grace) puts an event at
    /// `atMs`: §5.2's open-step rule for filing a resolver answer as a `nameResolution`. A lookup
    /// nobody's step covers yields no placement and is not stored.
    public func openStepPlacements(
        members: [SessionID], atMs: UInt64
    ) -> [HydrangeaTraceResolverJoin.Placement] {
        members.sorted { $0.rawValue < $1.rawValue }.compactMap { member in
            guard let clock = clocks[member], clock.chargesAStep(atMs: atMs) else { return nil }
            let placed = clock.window(atMs: atMs)
            return HydrangeaTraceResolverJoin.Placement(
                sessionID: member, turn: placed.turn, step: placed.step)
        }
    }

    /// The other members of a shared subject whose step window covers an event filed under
    /// `filedUnder` (§2.4): each gets a `gap(reason: sharedSubject)` so its kernel coverage for
    /// the window reads unknown, never clean.
    public func sharedSubjectMembers(
        filedUnder: SessionID, members: [SessionID], atMs: UInt64
    ) -> [SessionID] {
        members.filter { member in
            member != filedUnder && (clocks[member]?.chargesAStep(atMs: atMs) ?? false)
        }
    }
}
