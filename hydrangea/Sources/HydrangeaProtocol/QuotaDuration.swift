import Foundation

/// How a "resets in …" interval reads. Shared so the quota cards, the Intelligence routing
/// notes, and anything else that has to say when a window frees up all phrase it identically.
public enum QuotaDuration {
    /// "6d 23h" / "2h 14m" / "14m" — rolls every 24h into days (a weekly window can be
    /// hundreds of hours out), and drops the finest unit once days are shown since minutes are
    /// noise at that scale. Coarse on purpose: the views that show it refresh every 30s.
    public static func short(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "<1m"
    }
}
