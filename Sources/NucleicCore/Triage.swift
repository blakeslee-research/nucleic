import Foundation

// MARK: - To-do triage (AI-ranked inbox)

/// How pressing an idea is, after triage. Ordered by `severity` (critical = hottest).
/// Drives the row's colored badge and, via `TriageItem.rank`, the list order.
public enum TriageLevel: String, Sendable, Codable, CaseIterable {
    case critical
    case high
    case medium
    case low

    /// Short, capitalized label for the badge.
    public var label: String {
        switch self {
        case .critical: "Critical"
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        }
    }

    /// Higher = more pressing. For thresholding and ordering.
    public var severity: Int {
        switch self {
        case .critical: 3
        case .high: 2
        case .medium: 1
        case .low: 0
        }
    }

    /// Lenient parse of a model-emitted token ("CRITICAL", " high ", "Med") into a
    /// level, or nil if it isn't one — used when reading the model's triage lines.
    public init?(token: String) {
        switch token.lowercased().trimmingCharacters(in: .whitespaces) {
        case "critical", "crit": self = .critical
        case "high": self = .high
        case "medium", "med": self = .medium
        case "low": self = .low
        default: return nil
        }
    }
}

/// One idea handed to the triage provider: just its identity and text (the provider
/// needn't see the rest of the `Todo`).
public struct TriageInput: Sendable, Equatable {
    public let id: TodoID
    public let text: String
    public init(id: TodoID, text: String) {
        self.id = id
        self.text = text
    }
}

/// A triage verdict for one idea: where it lands in the ranked list (`rank`, 0 = top),
/// how hot it is (`level`, drives the color), and a short why (`reason`, shown on hover).
public struct TriageItem: Sendable, Equatable, Identifiable {
    public let id: TodoID
    public let level: TriageLevel
    public let rank: Int
    public let reason: String?
    public init(id: TodoID, level: TriageLevel, rank: Int, reason: String? = nil) {
        self.id = id
        self.level = level
        self.rank = rank
        self.reason = reason
    }
}

/// Model-free triage: scores each idea for IMPACT — how much lasting value finishing
/// it delivers — with a strong nudge for genuinely urgent/risky work, then returns the
/// ideas ranked most-pressing first, each bucketed into a level. Deterministic: the
/// fallback when Intelligence is off/unavailable, and the floor the model refines.
public enum HeuristicTriage {
    /// Signals that an idea is high-impact / strategic.
    private static let impactWords: [String] = [
        "refactor", "architecture", "redesign", "performance", "scale", "scalability",
        "revenue", "billing", "payment", "onboarding", "retention", "conversion",
        "core", "foundation", "infrastructure", "launch", "ship", "release",
        "users", "customer", "growth", "adoption", "accessibility", "reliability",
    ]
    /// Signals of genuine urgency — these nudge an idea up even when impact words are
    /// sparse (a blocker hurts more than a nice-to-have refactor).
    private static let urgentWords: [String] = [
        "urgent", "asap", "immediately", "deadline", "blocker", "blocking",
        "broken", "regression", "bug", "failing", "fails", "fix",
    ]
    /// The most severe signals — outages, data loss, security. Any of these pins the
    /// idea to the top regardless of impact, so extreme urgency always wins.
    private static let criticalWords: [String] = [
        "crash", "data loss", "corruption", "security", "vulnerability", "exploit",
        "outage", "production", "leak", "deadlock", "hang", "down",
    ]

    public static func triage(_ items: [TriageInput]) -> [TriageItem] {
        guard !items.isEmpty else { return [] }
        // Keep the input (FIFO) order as a stable tiebreak via `offset`.
        let scored = items.enumerated().map { offset, item -> (item: TriageInput, score: Double, critical: Bool, offset: Int) in
            let s = score(item.text)
            return (item, s.score, s.critical, offset)
        }
        let ordered = scored.sorted { a, b in
            // Extreme urgency always outranks mere impact.
            if a.critical != b.critical { return a.critical && !b.critical }
            if a.score != b.score { return a.score > b.score }
            return a.offset < b.offset
        }
        return ordered.enumerated().map { rank, entry in
            TriageItem(id: entry.item.id,
                       level: level(score: entry.score, critical: entry.critical),
                       rank: rank)
        }
    }

    /// Impact-weighted score with an urgency nudge; `critical` flags a top-pinning
    /// signal (outage / data loss / security).
    static func score(_ text: String) -> (score: Double, critical: Bool) {
        let lower = text.lowercased()
        func hits(_ words: [String]) -> Int { words.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) } }
        let impact = hits(impactWords)
        let urgent = hits(urgentWords)
        let crit = hits(criticalWords)
        // Impact leads; urgency is a secondary nudge; a critical signal dominates.
        let score = Double(impact) * 1.0 + Double(urgent) * 0.6 + Double(crit) * 2.0
        return (score, crit > 0)
    }

    private static func level(score: Double, critical: Bool) -> TriageLevel {
        if critical { return .critical }
        if score >= 2.0 { return .high }
        if score >= 1.0 { return .medium }
        return .low
    }
}
