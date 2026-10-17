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

    @Test func aTailWithoutTheLaneFieldsEncodesAsBefore() throws {
        let t = Self.interruptedStep()
        let tail = HydrangeaTraceTail(
            sessionID: TraceTestEvents.session, generation: 1, events: t.events, liveThroughMs: 10_030)
        let object = try #require(
            JSONSerialization.jsonObject(with: ProtocolJSON.encode(tail)) as? [String: Any])
        #expect(Set(object.keys) == ["traceFormat", "sessionID", "generation", "events", "liveThroughMs"])
        let decoded = try ProtocolJSON.decode(HydrangeaTraceTail.self, from: ProtocolJSON.encode(tail))
        #expect(decoded == tail)
        #expect(decoded.afterSeq == nil)
        #expect(!decoded.partial)
    }

    @Test func theLaneFieldsRoundTripAndAnOlderTailDecodesWithoutThem() throws {
        let t = Self.interruptedStep()
        let tail = HydrangeaTraceTail(
            sessionID: TraceTestEvents.session, generation: 3, events: Array(t.events.suffix(2)),
            liveThroughMs: 10_030, afterSeq: 2, partial: true)
        let wire = try ProtocolJSON.encode(tail)
        let object = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(object["afterSeq"] as? Int == 2)
        #expect(object["partial"] as? Bool == true)
        #expect(try ProtocolJSON.decode(HydrangeaTraceTail.self, from: wire) == tail)

        let older = Data(#"{"events":[],"generation":1,"liveThroughMs":5,"sessionID":"s","traceFormat":1}"#.utf8)
        let decoded = try ProtocolJSON.decode(HydrangeaTraceTail.self, from: older)
        #expect(decoded.afterSeq == nil)
        #expect(!decoded.partial)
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
