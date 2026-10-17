import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// Truth tables for every §2.2 placement rule (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md).
@Suite struct HydrangeaTraceCorrelatorTests {
    typealias Ref = HydrangeaTraceStepRef

    private static func started(_ index: Int, call: String? = nil) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: call, toolName: "Bash"))
    }

    private static func completed(_ index: Int, call: String? = nil) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: call, toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 10)))
    }

    private func expect(
        _ placed: (turn: Int?, step: Ref), turn: Int?, index: Int?, phase: Ref.Phase,
        basis: Ref.Basis, overlaps: [Int]? = nil, after: Int? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(placed.turn == turn, sourceLocation: sourceLocation)
        #expect(placed.step.index == index, sourceLocation: sourceLocation)
        #expect(placed.step.phase == phase, sourceLocation: sourceLocation)
        #expect(placed.step.basis == basis, sourceLocation: sourceLocation)
        #expect(placed.step.overlaps == overlaps, sourceLocation: sourceLocation)
        #expect(placed.step.after == after, sourceLocation: sourceLocation)
    }

    @Test func a4MarkersOpenAndCloseStepsByTheirOwnIndex() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        let start = clock.apply(Self.started(3, call: "c1"), atMs: 100)
        #expect(start.step.index == 3)
        #expect(start.step.clock == .a4)
        #expect(start.body.phase == .stepStarted)
        expect(clock.place(atMs: 200), turn: 0, index: 3, phase: .inStep, basis: .window)
        let done = clock.apply(Self.completed(3, call: "c1"), atMs: 300)
        #expect(done.body.durability == HydrangeaTraceDurability(source: .known(.claudeJSONL), byteOffset: 10))
        #expect(clock.openSteps.isEmpty)
    }

    /// The host names the turn: the number survives a restart (a clock that starts afresh would
    /// restart at 0 and collide with the turns already in the chain) and a mid-turn move.
    @Test func aTurnNamedByTheHostKeepsThatIndex() {
        var clock = HydrangeaTraceStepClock()
        let first = clock.apply(.turnStarted(turnIndex: 7), atMs: 0)
        #expect(first.turn == 7 && first.body.phase == .turnStarted)
        _ = clock.apply(Self.started(0), atMs: 10)
        #expect(clock.place(atMs: 20).turn == 7)
        _ = clock.apply(.turnCompleted, atMs: 30)
        // A relative start counts on from the host's number; a named one replaces it.
        #expect(clock.apply(.runStarted, atMs: 5_000).turn == 8)
        #expect(clock.apply(.turnStarted(turnIndex: 12), atMs: 6_000).turn == 12)
        // Steps restart with the turn.
        #expect(clock.openSteps.isEmpty)
    }

    @Test func toolCallsNumberStepsFromZeroWhenNoA4Markers() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        let first = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        #expect(first.step.index == 0)
        #expect(first.step.clock == .toolCall)
        _ = clock.apply(.toolResult(toolCallID: "a", isError: false), atMs: 20)
        let second = clock.apply(.toolCallStarted(toolCallID: "b", toolName: "Edit"), atMs: 5_000)
        #expect(second.step.index == 1)
        expect(clock.place(atMs: 5_100), turn: 0, index: 1, phase: .inStep, basis: .window)
    }

    @Test func anA4MarkerRekeysTheToolStepForTheSameCall() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "x", toolName: "Bash"), atMs: 10)
        _ = clock.apply(Self.started(0, call: "x"), atMs: 11)
        #expect(clock.openSteps == [0])
        // From now on tool calls do not open steps; their result maps onto the A4 step.
        let result = clock.apply(.toolResult(toolCallID: "x", isError: false), atMs: 12)
        #expect(result.step.index == 0)
        #expect(clock.openSteps == [0])
    }

    @Test func severalOpenStepsChargeEveryOneOfThem() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        _ = clock.apply(.toolCallStarted(toolCallID: "b", toolName: "Bash"), atMs: 11)
        expect(clock.place(atMs: 12), turn: 0, index: nil, phase: .inStep, basis: .window, overlaps: [0, 1])
    }

    @Test func lateGraceChargesTheStepThatJustClosed() {
        var clock = HydrangeaTraceStepClock(lateGraceMs: 1_500)
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        _ = clock.apply(.toolResult(toolCallID: "a", isError: false), atMs: 1_000)
        expect(clock.place(atMs: 2_500), turn: 0, index: 0, phase: .inStep, basis: .late)
        expect(clock.place(atMs: 2_501), turn: 0, index: nil, phase: .betweenSteps, basis: .none, after: 0)
    }

    @Test func twoStepsClosingTogetherAreBothLate() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        _ = clock.apply(.toolCallStarted(toolCallID: "b", toolName: "Bash"), atMs: 11)
        _ = clock.apply(.toolResult(toolCallID: "a", isError: false), atMs: 100)
        _ = clock.apply(.toolResult(toolCallID: "b", isError: false), atMs: 110)
        expect(clock.place(atMs: 500), turn: 0, index: nil, phase: .inStep, basis: .late, overlaps: [0, 1])
    }

    @Test func preambleIsTheTurnBeforeItsFirstStep() {
        var clock = HydrangeaTraceStepClock()
        expect(clock.place(atMs: 0), turn: nil, index: nil, phase: .outsideTurn, basis: .none)
        _ = clock.apply(.runStarted, atMs: 1)
        expect(clock.place(atMs: 2), turn: 0, index: nil, phase: .beforeFirstStep, basis: .none)
    }

    @Test func outsideTurnAfterTheGraceUnderTheLastTurnIndex() {
        var clock = HydrangeaTraceStepClock(lateGraceMs: 1_500)
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        let end = clock.apply(.turnCompleted, atMs: 100)
        #expect(end.body.phase == .turnEnded)
        // The open step closed at the turn's end, so the grace charges it…
        expect(clock.place(atMs: 1_000), turn: 0, index: 0, phase: .inStep, basis: .late)
        // …and after the grace the event is outside the turn.
        expect(clock.place(atMs: 1_700), turn: 0, index: nil, phase: .outsideTurn, basis: .none)
        _ = clock.apply(.runStarted, atMs: 2_000)
        expect(clock.place(atMs: 2_001), turn: 1, index: nil, phase: .beforeFirstStep, basis: .none)
    }

    @Test func shellLineagePinsABackgroundShellToItsStep() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        expect(clock.place(atMs: 20, shellID: "bg"), turn: 0, index: 0, phase: .inStep, basis: .window)
        _ = clock.apply(.toolResult(toolCallID: "a", isError: false), atMs: 30)
        // Long after the step closed, the background shell's events still go to step 0.
        expect(clock.place(atMs: 60_000, shellID: "bg"), turn: 0, index: 0, phase: .inStep, basis: .shellLineage)
        // While a later step is open, that step is charged too (overlaps), never left clean.
        _ = clock.apply(.toolCallStarted(toolCallID: "b", toolName: "Bash"), atMs: 70_000)
        expect(
            clock.place(atMs: 70_001, shellID: "bg"), turn: 0, index: 0, phase: .inStep,
            basis: .shellLineage, overlaps: [0, 1])
        // A shell first seen inside step 1 pins there.
        expect(clock.place(atMs: 70_002, shellID: "fg"), turn: 0, index: 1, phase: .inStep, basis: .window)
    }

    @Test func aShellFirstSeenOutsideAStepIsNeverPinned() {
        var clock = HydrangeaTraceStepClock()
        _ = clock.apply(.runStarted, atMs: 0)
        expect(clock.place(atMs: 1, shellID: "s"), turn: 0, index: nil, phase: .beforeFirstStep, basis: .none)
        _ = clock.apply(.toolCallStarted(toolCallID: "a", toolName: "Bash"), atMs: 10)
        expect(clock.place(atMs: 11, shellID: "s"), turn: 0, index: 0, phase: .inStep, basis: .window)
    }

    @Test func lockIdentityMarksOtherMembersWithAnOpenStep() {
        var correlator = HydrangeaTraceCorrelator()
        let supervisor = SessionID(rawValue: "sup")
        let worker = SessionID(rawValue: "wrk")
        let idle = SessionID(rawValue: "idle")
        _ = correlator.apply(.runStarted, sessionID: worker, atMs: 0)
        _ = correlator.apply(
            .toolCallStarted(toolCallID: "w", toolName: "Bash"), sessionID: worker, atMs: 10)
        _ = correlator.apply(.runStarted, sessionID: idle, atMs: 0)
        let marked = correlator.sharedSubjectMembers(
            filedUnder: supervisor, members: [supervisor, worker, idle], atMs: 20)
        #expect(marked == [worker])
        #expect(HydrangeaTraceCorrelator.precision(memberCount: 1) == .exact)
        #expect(HydrangeaTraceCorrelator.precision(memberCount: 2) == .lockIdentity)
    }
}
