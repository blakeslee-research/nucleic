import Foundation
import NucleicCore

/// The chat header's "N tok" readout.
///
/// For an ordinary chat this is just the session's own tally. For an Orchestra supervisor it is
/// that tally *plus* everything its workers spent: the supervisor delegates the work, so its own
/// turns account for a small fraction of what the run actually costs, and a header reporting only
/// them reads as though a twelve-worker fan-out were a cheap chat. Both halves are folded by the
/// same rule (`Usage.headerTokens` — input + output across completed turns), so the sum means
/// something; the tooltip breaks it back apart.
struct SessionTokenReadout: Equatable, Sendable {
    /// Tokens this chat spent on its own turns.
    let own: Int
    /// Tokens spent by the chat's Orchestra workers, and how many there are. `nil` when it has
    /// spawned none — an ordinary chat then reads exactly as it always has.
    let workers: WorkerTokenRollup?

    /// The number shown in the header.
    var total: Int { own + (workers?.tokens ?? 0) }

    /// Compact token count, e.g. `1.2k` / `3.4M`.
    static func format(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    var label: String { "\(Self.format(total)) tok" }

    /// The tooltip. Names the split only when there is one, so a plain chat keeps its original
    /// one-line explanation instead of a breakdown of nothing.
    var help: String {
        guard let workers, workers.tokens > 0 else {
            return "Total tokens (input + output) used this session"
        }
        let subagents = workers.workers == 1 ? "1 subagent" : "\(workers.workers) subagents"
        return "Total tokens (input + output): \(Self.format(own)) here + "
            + "\(Self.format(workers.tokens)) across \(subagents)"
    }

    /// The readout for a chat, or `nil` when there is nothing to report yet — no turn of its own
    /// has reported usage and no worker has spent anything.
    static func make(own: Int?, workers: WorkerTokenRollup?) -> SessionTokenReadout? {
        let workerTokens = workers?.tokens ?? 0
        guard own != nil || workerTokens > 0 else { return nil }
        return SessionTokenReadout(own: own ?? 0, workers: workers)
    }
}
