import SwiftUI
import NucleicCore

/// A compact, account-wide quota indicator for the window toolbar. The Claude CLI
/// reports its usage-limit window out of band (`rate_limit_event`); since the quota
/// is per-account rather than per-session, `AppStore.latestRateLimit` holds the most
/// recent telemetry from any running agent and this view surfaces it: a gauge glyph
/// that escalates from calm → amber → red as the window approaches its cap, plus the
/// time until the window resets. It renders nothing until the first event arrives.
struct QuotaIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette`: the palette environment is
    /// injected inside `RootView`'s body, which doesn't reliably reach toolbar content.
    let palette: AppPalette

    var body: some View {
        if let rl = store.latestRateLimit {
            // Re-evaluate every 30s so the "resets in" countdown stays current without
            // a tight per-second timer.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Label {
                    Text(text(rl, now: context.date))
                } icon: {
                    Image(systemName: icon(for: rl.status))
                }
                .font(.caption)
                .foregroundStyle(color(for: rl.status))
                .help(helpText(rl, now: context.date))
            }
        }
    }

    /// Pill text: the window name plus the reset countdown when known.
    private func text(_ rl: RateLimit, now: Date) -> String {
        let window = windowLabel(rl.rateLimitType)
        guard let resetsAt = rl.resetsAt else { return window }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return window }
        return "\(window) · \(duration(remaining)) left"
    }

    private func helpText(_ rl: RateLimit, now: Date) -> String {
        var parts = ["Usage quota: \(statusLabel(rl.status))"]
        if let resetsAt = rl.resetsAt {
            let remaining = resetsAt.timeIntervalSince(now)
            if remaining > 0 {
                parts.append("\(windowLabel(rl.rateLimitType)) resets in \(duration(remaining))")
            } else {
                parts.append("\(windowLabel(rl.rateLimitType)) window reset")
            }
        }
        if rl.isUsingOverage == true { parts.append("Using overage") }
        return parts.joined(separator: " · ")
    }

    private func statusLabel(_ status: String?) -> String {
        switch status {
        case "rejected": return "limit reached"
        case "allowed_warning": return "running low"
        case "allowed": return "OK"
        default: return status ?? "unknown"
        }
    }

    private func icon(for status: String?) -> String {
        switch status {
        case "rejected": return "gauge.with.dots.needle.100percent"
        case "allowed_warning": return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.33percent"
        }
    }

    private func color(for status: String?) -> Color {
        switch status {
        case "rejected": return palette.danger
        case "allowed_warning": return palette.attention
        default: return .secondary
        }
    }

    private func windowLabel(_ type: String?) -> String {
        switch type {
        case "five_hour": return "5h"
        case "seven_day", "weekly": return "weekly"
        case .some(let t): return t.replacingOccurrences(of: "_", with: " ")
        case nil: return "quota"
        }
    }

    /// "2h 14m" / "14m" — coarse, since the pill only refreshes every 30s.
    private func duration(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "<1m"
    }
}
