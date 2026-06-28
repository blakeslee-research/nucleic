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

    /// Renderings of `count` from most detailed to least, widest first — for a `ViewThatFits`
    /// that shows the fullest number the available width allows and falls back to the compact
    /// form (the last entry, always the narrowest) when space is tight. Duplicate rungs (small
    /// values render identically everywhere) are collapsed.
    ///
    /// e.g. `1_632_451_000` → `["1,632,451,000", "1,632M", "1.6B"]`,
    ///      `4_532_100` → `["4,532,100", "4,532K", "4.5M"]`,
    ///      `12_345` → `["12,345", "12.3K"]`.
    public static func adaptiveCandidates(_ count: Int) -> [String] {
        let n = max(0, count)
        var candidates = [n.formatted()]   // full, grouped — the most digits
        // A middle rung for billions/millions: group at the unit one step below the compact one,
        // so a wide-but-not-huge card shows real digits instead of jumping straight to "1.6B".
        if n >= 1_000_000_000 {
            candidates.append((n / 1_000_000).formatted() + "M")
        } else if n >= 1_000_000 {
            candidates.append((n / 1_000).formatted() + "K")
        }
        candidates.append(abbreviated(n))   // narrowest fallback
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private static func scaled(_ n: Int, by divisor: Int, suffix: String) -> String {
        // One decimal, but drop a pointless ".0" so round magnitudes read cleanly (and so a value
        // that rounds *up* to a whole — 12.95 → "13.0" → "13" — doesn't keep a stray decimal).
        var text = String(format: "%.1f", Double(n) / Double(divisor))
        if text.hasSuffix(".0") { text = String(text.dropLast(2)) }
        return text + suffix
    }
}
