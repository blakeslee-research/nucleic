import Foundation

/// Text truncation that never splits a word.
public enum WordBoundaryClip {
    /// Truncate to `max` characters without splitting a word: drops the trailing partial word
    /// ("Fix The Authentication Middlewar" → "Fix The Authentication") rather than leaving a mangled
    /// fragment, and hard-cuts a single over-long word. Surrounding blanks are trimmed. The host's
    /// title heuristic forwards here, so the rule has one home.
    public static func clip(_ raw: String, max: Int) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.count > max else { return s }
        let hard = String(s.prefix(max))
        if let lastSpace = hard.lastIndex(of: " ") {
            let onWordBoundary = hard[..<lastSpace].trimmingCharacters(in: .whitespaces)
            if !onWordBoundary.isEmpty { return String(onWordBoundary) }
        }
        return hard.trimmingCharacters(in: .whitespaces)
    }
}
