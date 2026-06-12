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

/// Builds a glanceable summary string from the transcript alone.
public enum HeuristicSummary {
    /// A compact, sectioned (Markdown) summary so it's glanceable at a glance.
    public static func text(session: Session, events: [AgentEvent]) -> String {
        let userTurns = events.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        if userTurns == 0 {
            return "**New chat** — send a message to get started."
        }

        var lines = ["**Now:** \(session.status.displayName.lowercased()) · \(userTurns) message\(userTurns == 1 ? "" : "s")"]
        let lastAssistant = events.reversed().compactMap { event -> String? in
            if case .assistantText(let chunk) = event.kind, !chunk.isPartial { return chunk.text }
            return nil
        }.first
        if let last = lastAssistant {
            let snippet = last.replacingOccurrences(of: "\n", with: " ").prefix(160)
            lines.append("**Last reply:** \(snippet)\(last.count > 160 ? "…" : "")")
        }
        if let diff = session.diffStat, diff.filesChanged > 0 {
            lines.append("**Changes:** \(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") (+\(diff.added) −\(diff.removed))")
        }
        return lines.joined(separator: "\n")
    }

    /// Compact transcript text for feeding a model (recent turns, length-capped).
    public static func recentTranscriptText(_ events: [AgentEvent], maxEvents: Int = 16) -> String {
        let recent = events.suffix(maxEvents)
        var lines: [String] = []
        for event in recent {
            switch event.kind {
            case .userText(let chunk):
                lines.append("User: \(chunk.text)")
            case .assistantText(let chunk) where !chunk.isPartial:
                lines.append("Assistant: \(chunk.text)")
            case .toolCallCompleted(let call):
                lines.append("Tool: \(call.name)")
            case .fileChange(let change):
                lines.append("File \(change.kind.rawValue): \(change.path)")
            case .runFinished(let finished):
                lines.append("(turn \(finished.outcome.rawValue))")
            default:
                break
            }
        }
        let joined = lines.joined(separator: "\n")
        return String(joined.suffix(4000))
    }
}
