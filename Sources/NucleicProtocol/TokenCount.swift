import Foundation

/// Compact, human-readable rendering of token totals for the dashboards, where a day's usage can
/// run from a handful to many millions and a full grouped number (`12,345,678`) would overflow a
/// small stat card. Mirrors the GitHub-style "12.3K / 4.5M" abbreviation both clients show.
public enum TokenCount {
    /// `942` · `12.3K` · `4.5M` · `1.2B`. Exact below 1,000; thereafter one decimal, with a
    /// trailing `.0` trimmed (`5K`, not `5.0K`). Negative inputs clamp to `0`.
    public static func abbreviated(_ count: Int) -> String {
        let n = max(0, count)
        switch n {
        case ..<1_000:
            return "\(n)"
        case ..<1_000_000:
            return scaled(n, by: 1_000, suffix: "K")
        case ..<1_000_000_000:
            return scaled(n, by: 1_000_000, suffix: "M")
        default:
            return scaled(n, by: 1_000_000_000, suffix: "B")
        }
    }

    private static func scaled(_ n: Int, by divisor: Int, suffix: String) -> String {
        // One decimal, but drop a pointless ".0" so round magnitudes read cleanly (and so a value
        // that rounds *up* to a whole — 12.95 → "13.0" → "13" — doesn't keep a stray decimal).
        var text = String(format: "%.1f", Double(n) / Double(divisor))
        if text.hasSuffix(".0") { text = String(text.dropLast(2)) }
        return text + suffix
    }
}
