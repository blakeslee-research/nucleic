import Foundation
import HydrangeaProtocol

/// The one definition of "tokens used by a session" behind the chat header's `… tok` readout.
///
/// Counted from `.turnCompleted` only — `runFinished` carries a copy of the same numbers, so
/// tallying both would double-count — and only the `input + output` halves of the turn's usage.
/// That is deliberately narrower than ``Usage/totalTokens`` (which also folds cache reads/writes
/// and reasoning and drives the home dashboard): the header is a running spend tally, not a
/// throughput figure.
///
/// This lives here rather than beside the header so the supervisor's own count and the subagent
/// counts summed into it (`AppStore.sessionTokenTotals`) can never drift apart — an Orchestra
/// header adds the two together and a mismatch would silently produce a wrong total.
public enum SessionTokenTally {
    /// One event's contribution, or `nil` if it reports no usage at all (the distinction the
    /// header needs: no usage anywhere means "unknown", which renders as no counter rather
    /// than as `0 tok`).
    public static func contribution(of event: AgentEvent) -> Int? {
        guard case .turnCompleted(let turn) = event.kind, let usage = turn.usage else { return nil }
        return (usage.inputTokens ?? 0) + (usage.outputTokens ?? 0)
    }

    /// Fold a whole transcript. Returns 0 for a transcript that never reported usage; callers
    /// that need the "unknown" distinction use ``contribution(of:)`` directly.
    public static func total(in events: [AgentEvent]) -> Int {
        events.reduce(0) { $0 + (contribution(of: $1) ?? 0) }
    }
}
