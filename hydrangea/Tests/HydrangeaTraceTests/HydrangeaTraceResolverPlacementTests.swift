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
}
