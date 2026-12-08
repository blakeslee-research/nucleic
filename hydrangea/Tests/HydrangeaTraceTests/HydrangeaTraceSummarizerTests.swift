import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// §4.3: slices, tri-state evidence (notObserved only under all three conditions), and the
/// recommended B7 mapping.
@Suite struct HydrangeaTraceSummarizerTests {
    private static func started(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: "Bash"))
    }

    private static func completed(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    /// Turn 0: step 0 (clean worktree write), then step 1 (open, or closed by step 2 at 20 s).
    private func a4Session(
        coverage: HydrangeaTraceCoverage = .containerWithShell.adding(.credentialReads),
        closeStep1: Bool = true
    ) -> TraceTestEvents {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.attach(coverage, at: 1)
        t.agent(Self.started(0), at: 10)
        t.observe(TraceTestEvents.write("/wt/a", .worktree), at: 11)
        t.agent(Self.completed(0), at: 20)
        t.agent(Self.started(1), at: 10_000)
        if closeStep1 {
            t.agent(Self.completed(1), at: 11_000)
            t.agent(Self.started(2), at: 20_000)
        }
        return t
    }

    private func sealedThroughAll(_ t: TraceTestEvents) -> HydrangeaTraceCompleteness {
        .sealedThrough(t.events.last!.cursor)
    }

    @Test func aCleanCoveredClosedA4StepIsNotObservedEverywhere() {
        let t = a4Session()
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 0, completeness: sealedThroughAll(t))
        #expect(s.networkReach == .notObserved)
        #expect(s.outsideWorktreeWrite == .notObserved)
        #expect(s.gitDirWrite == .notObserved)
        #expect(s.credentialRead == .notObserved)
        #expect(s.toolNames == ["Bash"])
        #expect(HydrangeaTraceRedoPolicy().recommend(s) == .rerun)
    }

    @Test func aGapInTheWindowIsUnknown() {
        var t = a4Session()
        // A loss placed outside any step, but sequenced inside step 0's window.
        t.events.insert(
            HydrangeaTraceEvent(
                seq: 4, generation: 1, atMs: 12, sessionID: TraceTestEvents.session,
                attribution: HydrangeaTraceAttribution(
                    turn: 0, step: HydrangeaTraceStepRef(
                        index: nil, phase: .known(.outsideTurn), basis: .known(.none)),
                    host: "host-a", environment: TraceTestEvents.container, source: .known(.ingest),
                    coverage: .containerWithShell),
                body: .gap(HydrangeaTraceGap(source: .known(.kernel), reason: .known(.kernelRing), count: 3))),
            at: 4)
        let resequenced = t.events.enumerated().map { $0.element.sequenced(seq: UInt64($0.offset + 1), generation: 1) }
        let s = HydrangeaTraceSummarizer().summary(
            resequenced, turn: 0, step: 0, completeness: .sealedThrough(resequenced.last!.cursor))
        #expect(s.networkReach == .unknown([.gap]))
    }

}

extension HydrangeaTraceCoverage {
    func adding(_ facet: Facet) -> HydrangeaTraceCoverage {
        HydrangeaTraceCoverage(facets: (facets ?? []) + [.known(facet)])
    }
}
