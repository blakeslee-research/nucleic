import SwiftUI
import NucleicCore

/// A compact, account-wide subscription-quota indicator for the window toolbar.
///
/// Primary source is `AppStore.subscriptionUsage` — the real Pro/Max plan utilization
/// (rolling 5-hour + weekly windows, as percentages) from the OAuth usage endpoint. It
/// shows the most-constrained window's `%` with a gauge glyph that escalates calm →
/// amber → red, and breaks every window down in the tooltip. When that endpoint is
/// unavailable (logged out, offline, token expired), it falls back to the coarse
/// `rate_limit_event` status. Renders nothing until one of the two has data.
struct QuotaIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette`: the palette environment is
    /// injected inside `RootView`'s body, which doesn't reliably reach toolbar content.
    let palette: AppPalette

    var body: some View {
        // Re-evaluate every 30s so the "resets in" countdowns stay current without a
        // tight per-second timer.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let usage = store.subscriptionUsage, let peak = usage.peakUtilization {
                Label {
                    Text(usageText(usage))
                } icon: {
                    Image(systemName: gauge(forPercent: peak))
                }
                .font(.caption)
                .foregroundStyle(color(forPercent: peak))
                .help(usageHelp(usage, now: context.date))
            } else if let rl = store.latestRateLimit {
                Label {
                    Text(statusText(rl, now: context.date))
                } icon: {
                    Image(systemName: gauge(forStatus: rl.status))
                }
                .font(.caption)
                .foregroundStyle(color(forStatus: rl.status))
                .help(statusHelp(rl, now: context.date))
            }
        }
    }

    // MARK: - Subscription usage (primary)

    /// Headline pill: the two main windows' utilization, e.g. "5h 37% · wk 14%".
    private func usageText(_ u: SubscriptionUsage) -> String {
        var parts: [String] = []
        if let f = u.fiveHour { parts.append("5h \(percent(f.utilization))") }
        if let w = u.sevenDay { parts.append("wk \(percent(w.utilization))") }
        // Degenerate case (only a per-model window present): show the peak.
        if parts.isEmpty, let peak = u.peakUtilization { parts.append(percent(peak)) }
        return parts.joined(separator: " · ")
    }

    private func usageHelp(_ u: SubscriptionUsage, now: Date) -> String {
        var lines = ["Claude subscription usage"]
        func line(_ name: String, _ w: UsageWindow?) {
            guard let w else { return }
            var s = "\(name): \(percent(w.utilization)) used"
            if let r = w.resetsAt {
                let remaining = r.timeIntervalSince(now)
                if remaining > 0 { s += " · resets in \(duration(remaining))" }
            }
            lines.append(s)
        }
        line("5-hour", u.fiveHour)
        line("Weekly", u.sevenDay)
        line("Weekly · Opus", u.sevenDayOpus)
        line("Weekly · Sonnet", u.sevenDaySonnet)
        return lines.joined(separator: "\n")
    }

    private func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    private func gauge(forPercent value: Double) -> String {
        switch value {
        case ..<34: return "gauge.with.dots.needle.33percent"
        case ..<67: return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.100percent"
        }
    }

    private func color(forPercent value: Double) -> Color {
        switch value {
        case ..<75: return .secondary
        case ..<90: return palette.attention
        default: return palette.danger
        }
    }

    // MARK: - Rate-limit status (fallback)

    private func statusText(_ rl: RateLimit, now: Date) -> String {
        let window = windowLabel(rl.rateLimitType)
        guard let resetsAt = rl.resetsAt else { return window }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return window }
        return "\(window) · \(duration(remaining)) left"
    }

    private func statusHelp(_ rl: RateLimit, now: Date) -> String {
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

    private func gauge(forStatus status: String?) -> String {
        switch status {
        case "rejected": return "gauge.with.dots.needle.100percent"
        case "allowed_warning": return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.33percent"
        }
    }

    private func color(forStatus status: String?) -> Color {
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

    // MARK: - Shared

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
