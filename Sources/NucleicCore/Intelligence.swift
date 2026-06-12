import Foundation

/// On-device/cloud "intelligence" the UI uses for soft features: glanceable
/// conversation summaries and auto-generated session names. The app provides an
/// Apple Foundation Models implementation; `HeuristicIntelligence` is the
/// dependency-free fallback (also used in tests and when AFM is unavailable/off).
public protocol IntelligenceProviding: Sendable {
    /// A short "what just happened" blurb for the conversation summary card.
    func summarize(session: Session, events: [AgentEvent]) async -> String
    /// A concise title derived from the session's first user message, or nil to
    /// keep the existing (e.g. randomly generated) name.
    func sessionName(fromFirstMessage message: String) async -> String?
}

/// Pure, local fallback — no model required.
public struct HeuristicIntelligence: IntelligenceProviding {
    public init() {}

    public func summarize(session: Session, events: [AgentEvent]) async -> String {
        HeuristicSummary.text(session: session, events: events)
    }

    public func sessionName(fromFirstMessage message: String) async -> String? {
        nil  // keep the existing name when there's no model to generate a better one
    }
}

/// Derives a readable title from a message without a model — the reliable fallback
/// when the model is off or returns something that isn't a title.
public enum HeuristicTitle {
    public static func fromMessage(_ message: String) -> String {
        let firstLine = message.split(whereSeparator: \.isNewline).first.map(String.init)
            ?? message
        let words = firstLine
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
            .prefix(6)
        guard !words.isEmpty else { return "New chat" }
        let cased = words.map { word -> String in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        let trimmed = cased.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,:;\"'`"))
        return trimmed.isEmpty ? "New chat" : String(trimmed.prefix(48))
    }

    /// Whether a model-produced string is plausibly a title (vs. a refusal/answer).
    public static func looksLikeTitle(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else { return false }
        if trimmed.contains("\n") { return false }
        let words = trimmed.split(separator: " ")
        if words.count > 9 { return false }
        let lowered = trimmed.lowercased()
        let badMarkers = [
            "not applicable", "cannot", "can't", "i'm sorry", "sorry", "as an ai",
            "i can", "unable", "n/a", "gpt", "language model", "apple",
        ]
        return !badMarkers.contains { lowered.contains($0) }
    }
}

/// Builds a glanceable summary string, grounded in the AGENT'S OWN ACTIONS in the
/// latest turn (the tools it ran, files it touched) rather than the prose it wrote —
/// otherwise a summary of e.g. "what's in this repo" reports the repo's contents as
/// if the agent accomplished them.
public enum HeuristicSummary {
    /// One turn's worth of grounded signal: the user's request, the agent's concrete
    /// actions, and the gist of its reply.
    public struct Turn {
        public var request: String?
        public var actions: [String]
        public var reply: String?
    }

    /// Extracts the most recent turn (everything since the last user message).
    public static func lastTurn(_ events: [AgentEvent]) -> Turn {
        var start = events.startIndex
        for index in events.indices {
            if case .userText = events[index].kind { start = index }
        }
        var turn = Turn(request: nil, actions: [], reply: nil)
        var seen = Set<String>()
        for event in events[start...] {
            switch event.kind {
            case .userText(let chunk):
                turn.request = chunk.text
            case .toolCallCompleted(let call):
                if let action = actionDescription(call), seen.insert(action).inserted {
                    turn.actions.append(action)
                }
            case .fileChange(let change):
                let action = "\(change.kind.rawValue) \(change.path)"
                if seen.insert(action).inserted { turn.actions.append(action) }
            case .assistantText(let chunk) where !chunk.isPartial:
                turn.reply = chunk.text  // keep the last one
            default:
                break
            }
        }
        return turn
    }

    /// Short, action-first description of a completed tool call.
    public static func actionDescription(_ call: ToolCall) -> String? {
        func path(_ key: String) -> String? { call.input[key]?.stringValue }
        switch call.name {
        case "Read": return path("file_path").map { "read \($0)" }
        case "Write": return path("file_path").map { "wrote \($0)" }
        case "Edit", "MultiEdit": return path("file_path").map { "edited \($0)" }
        case "NotebookEdit": return path("notebook_path").map { "edited \($0)" }
        case "Bash": return path("command").map { "ran `\($0.prefix(80))`" }
        case "Grep": return path("pattern").map { "searched for “\($0)”" }
        case "Glob": return path("pattern").map { "listed \($0)" }
        case "WebFetch": return path("url").map { "fetched \($0)" }
        case "WebSearch": return path("query").map { "web-searched “\($0)”" }
        case "Task": return "ran a subagent"
        default: return call.name
        }
    }

    /// A compact, sectioned (Markdown) heuristic summary of the latest turn.
    public static func text(session: Session, events: [AgentEvent]) -> String {
        let userTurns = events.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        if userTurns == 0 {
            return "**New chat** — send a message to get started."
        }

        let turn = lastTurn(events)
        var lines = ["**Now:** \(session.status.displayName.lowercased()) · \(userTurns) message\(userTurns == 1 ? "" : "s")"]
        if !turn.actions.isEmpty {
            lines.append("**Did:**")
            for action in turn.actions.prefix(6) { lines.append("- \(action)") }
        } else if turn.reply != nil {
            lines.append("**Did:** replied (no tools used)")
        }
        if let diff = session.diffStat, diff.filesChanged > 0 {
            lines.append("**Changes:** \(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") (+\(diff.added) −\(diff.removed))")
        }
        return lines.joined(separator: "\n")
    }

    /// A model-facing digest of the latest turn that foregrounds the agent's own
    /// actions, so the model summarizes what the agent DID, not what it talked about.
    public static func lastTurnDigest(_ events: [AgentEvent]) -> String {
        let turn = lastTurn(events)
        var lines: [String] = []
        if let request = turn.request {
            lines.append("The user asked: \(request.replacingOccurrences(of: "\n", with: " ").prefix(300))")
        }
        if turn.actions.isEmpty {
            lines.append("The agent took no tool actions this turn (text-only reply).")
        } else {
            lines.append("The agent's actions this turn (tools it ran / files it changed):")
            for action in turn.actions.prefix(20) { lines.append("- \(action)") }
        }
        if let reply = turn.reply {
            lines.append("The agent's reply (for context only, do not summarize its contents as work done): \(reply.replacingOccurrences(of: "\n", with: " ").prefix(400))")
        }
        return lines.joined(separator: "\n")
    }
}
