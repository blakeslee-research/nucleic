import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// §5.2: a resolver answer remembers the sessions whose step was open when it arrived, so the
/// `nameResolution` it may become 30 s later is filed there.
@Suite struct HydrangeaTraceResolverPlacementTests {
    static let busy = SessionID(rawValue: "placement-busy")
    static let idle = SessionID(rawValue: "placement-idle")
    static let unknown = SessionID(rawValue: "placement-unknown")

    private static func correlator() -> HydrangeaTraceCorrelator {
        var correlator = HydrangeaTraceCorrelator()
        _ = correlator.apply(.runStarted, sessionID: busy, atMs: 0)
        _ = correlator.apply(
            .toolCallStarted(toolCallID: "call-1", toolName: "Bash"), sessionID: busy, atMs: 10)
        _ = correlator.apply(.runStarted, sessionID: idle, atMs: 0)
        return correlator
    }

    @Test func onlyMembersWithAnOpenStepGetAPlacement() {
        let correlator = Self.correlator()
        let placements = correlator.openStepPlacements(
            members: [Self.unknown, Self.idle, Self.busy], atMs: 100)
        #expect(placements.map(\.sessionID) == [Self.busy])
        #expect(placements[0].turn == 0 && placements[0].step.index == 0)
        #expect(placements[0].step.clock == .known(.toolCall))
        // A session with no clock, or a turn but no step, is not charged.
        #expect(correlator.openStepPlacements(members: [Self.unknown, Self.idle], atMs: 100).isEmpty)
    }

    @Test func membersAreOrderedByIDWhateverTheCallersOrder() {
        var correlator = Self.correlator()
        _ = correlator.apply(.runStarted, sessionID: Self.unknown, atMs: 0)
        _ = correlator.apply(
            .toolCallStarted(toolCallID: "call-2", toolName: "Bash"), sessionID: Self.unknown, atMs: 10)
        let placements = correlator.openStepPlacements(
            members: [Self.unknown, Self.busy], atMs: 100)
        #expect(placements.map(\.sessionID.rawValue) == ["placement-busy", "placement-unknown"])
    }

    @Test func anUnusedAnswerCarriesItsArrivalPlacementsWhenDrained() {
        var correlator = Self.correlator()
        let placements = correlator.openStepPlacements(members: [Self.busy], atMs: 100)
        var join = HydrangeaTraceResolverJoin()
        join.record(
            .init(qname: "leak.test", addresses: [], ttlSeconds: 0, rcode: 3), sourceSeq: 1, atMs: 100,
            placements: placements)
        join.record(
            .init(qname: "used.test", addresses: ["9.9.9.9"], ttlSeconds: 60), sourceSeq: 1, atMs: 101,
            placements: placements)
        _ = join.join(address: "9.9.9.9", sourceSeq: 2, atMs: 200)
        // The step closes long before the lookup is reported.
        _ = correlator.apply(.toolResult(toolCallID: "call-1", isError: false), sessionID: Self.busy, atMs: 150)
        #expect(join.drainUnusedAnswers(nowMs: 29_000).isEmpty)
        let unused = join.drainUnusedAnswers(nowMs: 40_000)
        #expect(unused.count == 1)
        #expect(unused[0].atMs == 100 && unused[0].placements == placements)
        #expect(unused[0].body == HydrangeaTraceNameResolution(qname: "leak.test", answers: [], rcode: 3))
        #expect(join.drainUnusedAnswers(nowMs: 90_000).isEmpty)
    }
}
