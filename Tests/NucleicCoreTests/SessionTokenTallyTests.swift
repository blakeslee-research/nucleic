import Foundation
import Testing

@testable import NucleicCore

/// What the chat header's `… tok` readout counts.
@MainActor
@Suite("Session token tally", .serialized, .isolatedContainerSettings)
struct SessionTokenTallyTests {
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    private func event(_ kind: AgentEvent.Kind, seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "s"), seq: seq, at: now(),
            backend: .claudeCode, nativeType: nil, kind: kind)
    }

    /// The definition itself: input + output of each completed turn, and nothing else. Cache
    /// reads/writes and reasoning are deliberately excluded (that is `Usage.totalTokens`, which
    /// the home dashboard uses), and `runFinished` carries a copy of the same turn's numbers — so
    /// counting it too would double every turn.
    @Test func tallyCountsCompletedTurnsOnceAndIgnoresCopies() {
        let usage = Usage(
            inputTokens: 100, cachedInputTokens: 900, cacheCreationInputTokens: 50,
            outputTokens: 20, reasoningTokens: 7)
        let events = [
            event(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: usage)), seq: 1),
            event(.runFinished(RunFinished(outcome: .completed, totalUsage: usage)), seq: 2),
            event(.usage(usage), seq: 3),
            event(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)), seq: 4),
            event(.turnCompleted(TurnCompleted(
                stopReason: "end_turn", usage: Usage(inputTokens: 5, outputTokens: 1))), seq: 5),
        ]

        #expect(SessionTokenTally.total(in: events) == 126)  // (100 + 20) + (5 + 1)
        #expect(SessionTokenTally.contribution(of: events[1]) == nil)  // runFinished: a copy
        #expect(SessionTokenTally.contribution(of: events[2]) == nil)  // usage: a copy
        #expect(SessionTokenTally.contribution(of: events[3]) == nil)  // turnCompleted with no usage: unknown, not 0
    }

    // Integration rollup test removed 2026-08-12: referenced AppStore token-total API that was never committed (see f9c1a487a); restore alongside that API.
}
