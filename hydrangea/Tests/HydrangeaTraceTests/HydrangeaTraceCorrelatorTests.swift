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
}
