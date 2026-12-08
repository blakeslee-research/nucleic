import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// The tail DTO's additive lane fields (B5 lane tail), and how the summarizer reads the
/// completeness a standby's tail earns for the interrupted step it was built for.
@Suite struct HydrangeaTraceTailTests {
    static func interruptedStep() -> TraceTestEvents {
        var t = TraceTestEvents()
        t.agent(.turnStarted(turnIndex: 0), at: 10_000)
        t.attach(.containerWithShell, at: 10_001)
        t.agent(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "Bash")), at: 10_010)
        t.observe(
            .fileWrite(HydrangeaTraceFileWrite(path: "/wt/a", op: .known(.create), scope: .known(.worktree))),
            at: 10_020)
        return t
    }

    /// What the standby's reads hand the summarizer: a joined tail vouches for the interrupted
    /// step (`liveThrough(ownerClock)`); a tail the owner had not finished sending does not
    /// (`openTail`); with no tail only the seal speaks (`sealedThrough`).
    @Test func aJoinedTailCoversTheInterruptedStepWhereASealOrAPartialTailDoesNot() {
        let t = Self.interruptedStep()
        let summarizer = HydrangeaTraceSummarizer()
        let covered = summarizer.summary(
            t.events, turn: 0, step: 0, completeness: .liveThrough(ms: 10_030))
        #expect(covered.networkReach == .notObserved)
        #expect(covered.outsideWorktreeWrite == .notObserved)
        let partial = summarizer.summary(
            t.events, turn: 0, step: 0, completeness: .openTail(lastMs: 10_020))
        #expect(partial.networkReach == .unknown([.openTail]))
        let sealed = summarizer.summary(
            t.events, turn: 0, step: 0, completeness: .sealedThrough(t.events.last!.cursor))
        #expect(sealed.networkReach == .unknown([.openTail]))
    }
}
