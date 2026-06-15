import SwiftUI
import NucleicCore

// MARK: - Shared formatting

/// Formatting + color helpers shared by the compact pill and the dashboard card, so
/// both read the same `AppStore` quota state identically.
private enum QuotaFormat {
    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    /// "2h 14m" / "14m" — coarse, since the views only refresh every 30s.
    static func duration(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "<1m"
    }

    static func resetCaption(_ window: UsageWindow, now: Date) -> String? {
        guard let resetsAt = window.resetsAt else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return "resetting…" }
        return "resets in \(duration(remaining))"
    }

    static func gauge(forPercent value: Double) -> String {
        switch value {
        case ..<34: return "gauge.with.dots.needle.33percent"
        case ..<67: return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.100percent"
        }
    }

    /// A filled-bar / glyph tint: calm accent until 75%, amber to 90%, red beyond.
    static func color(forPercent value: Double, palette: AppPalette) -> Color {
        switch value {
        case ..<75: return palette.accent
        case ..<90: return palette.attention
        default: return palette.danger
        }
    }

    static func statusLabel(_ status: String?) -> String {
        switch status {
        case "rejected": return "limit reached"
        case "allowed_warning": return "running low"
        case "allowed": return "OK"
        default: return status ?? "unknown"
        }
    }

    static func gauge(forStatus status: String?) -> String {
        switch status {
        case "rejected": return "gauge.with.dots.needle.100percent"
        case "allowed_warning": return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.33percent"
        }
    }

    static func color(forStatus status: String?, palette: AppPalette) -> Color {
        switch status {
        case "rejected": return palette.danger
        case "allowed_warning": return palette.attention
        default: return .secondary
        }
    }

    static func windowLabel(_ type: String?) -> String {
        switch type {
        case "five_hour": return "5h"
        case "seven_day", "weekly": return "weekly"
        case .some(let t): return t.replacingOccurrences(of: "_", with: " ")
        case nil: return "quota"
        }
    }
}

// MARK: - Compact pill

/// A compact, account-wide subscription-quota pill (used above the chat composer).
///
/// Primary source is `AppStore.subscriptionUsage` — real Pro/Max plan utilization
/// (rolling 5-hour + weekly windows, as percentages) from the OAuth usage endpoint —
/// shown as the most-constrained window's `%` with a gauge glyph that escalates calm →
/// amber → red, with a per-window breakdown in the tooltip. When that endpoint is
/// unavailable it falls back to the coarse `rate_limit_event` status, and before either
/// has data it shows a muted "Usage" placeholder so the control is always visible.
struct QuotaIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette`: the palette environment is
    /// injected inside `RootView`'s body, which doesn't reliably reach every host.
    let palette: AppPalette

    var body: some View {
        // Re-evaluate every 30s so the "resets in" countdown stays current without a
        // tight per-second timer.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(now: context.date)
                .font(.caption)
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if let usage = store.subscriptionUsage, let peak = usage.peakUtilization {
            Label {
                Text(usageText(usage))
            } icon: {
                Image(systemName: QuotaFormat.gauge(forPercent: peak))
            }
            .foregroundStyle(QuotaFormat.color(forPercent: peak, palette: palette))
            .help(usageHelp(usage, now: now))
        } else if let rl = store.latestRateLimit {
            Label {
                Text(statusText(rl, now: now))
            } icon: {
                Image(systemName: QuotaFormat.gauge(forStatus: rl.status))
            }
            .foregroundStyle(QuotaFormat.color(forStatus: rl.status, palette: palette))
            .help(statusHelp(rl, now: now))
        } else {
            Label("Usage", systemImage: "gauge.with.dots.needle.33percent")
                .foregroundStyle(.secondary)
                .help("Checking Claude subscription usage…")
        }
    }

    /// Headline: the two main windows' utilization, e.g. "5h 37% · wk 14%".
    private func usageText(_ u: SubscriptionUsage) -> String {
        var parts: [String] = []
        if let f = u.fiveHour { parts.append("5h \(QuotaFormat.percent(f.utilization))") }
        if let w = u.sevenDay { parts.append("wk \(QuotaFormat.percent(w.utilization))") }
        if parts.isEmpty, let peak = u.peakUtilization { parts.append(QuotaFormat.percent(peak)) }
        return parts.joined(separator: " · ")
    }

    private func usageHelp(_ u: SubscriptionUsage, now: Date) -> String {
        var lines = ["Claude subscription usage"]
        func line(_ name: String, _ w: UsageWindow?) {
            guard let w else { return }
            var s = "\(name): \(QuotaFormat.percent(w.utilization)) used"
            if let caption = QuotaFormat.resetCaption(w, now: now) { s += " · \(caption)" }
            lines.append(s)
        }
        line("5-hour", u.fiveHour)
        line("Weekly", u.sevenDay)
        line("Weekly · Opus", u.sevenDayOpus)
        line("Weekly · Sonnet", u.sevenDaySonnet)
        return lines.joined(separator: "\n")
    }

    private func statusText(_ rl: RateLimit, now: Date) -> String {
        let window = QuotaFormat.windowLabel(rl.rateLimitType)
        guard let resetsAt = rl.resetsAt else { return window }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return window }
        return "\(window) · \(QuotaFormat.duration(remaining)) left"
    }

    private func statusHelp(_ rl: RateLimit, now: Date) -> String {
        var parts = ["Usage quota: \(QuotaFormat.statusLabel(rl.status))"]
        if let resetsAt = rl.resetsAt {
            let remaining = resetsAt.timeIntervalSince(now)
            if remaining > 0 {
                parts.append("\(QuotaFormat.windowLabel(rl.rateLimitType)) resets in \(QuotaFormat.duration(remaining))")
            }
        }
        if rl.isUsingOverage == true { parts.append("Using overage") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Dashboard card

/// The home-dashboard form of the quota indicator: a card (matching the stat cards)
/// that breaks subscription usage into labeled progress bars for the 5-hour and weekly
/// windows, with reset countdowns. Falls back to the `rate_limit_event` status, then to
/// a "checking…" placeholder, so it always shows something next to the activity chart.
struct QuotaCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(.secondary)
                    Text("Usage").font(.headline)
                }
                content(now: context.date)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
            VStack(alignment: .leading, spacing: 14) {
                windowRow("5-hour limit", usage.fiveHour, now: now)
                windowRow("Weekly limit", usage.sevenDay, now: now)
                windowRow("Weekly · Opus", usage.sevenDayOpus, now: now)
                windowRow("Weekly · Sonnet", usage.sevenDaySonnet, now: now)
            }
        } else if let rl = store.latestRateLimit {
            HStack(spacing: 6) {
                Image(systemName: QuotaFormat.gauge(forStatus: rl.status))
                    .foregroundStyle(QuotaFormat.color(forStatus: rl.status, palette: palette))
                Text("Quota \(QuotaFormat.statusLabel(rl.status))")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        } else {
            Text("Checking subscription usage…")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    /// One window's bar; renders nothing for an absent window (e.g. no Opus sub-limit).
    @ViewBuilder
    private func windowRow(_ label: String, _ window: UsageWindow?, now: Date) -> some View {
        if let window {
            let color = QuotaFormat.color(forPercent: window.utilization, palette: palette)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label).font(.subheadline)
                    Spacer()
                    Text(QuotaFormat.percent(window.utilization))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(color)
                }
                bar(fraction: window.utilization / 100, color: color)
                if let caption = QuotaFormat.resetCaption(window, now: now) {
                    Text(caption).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func bar(fraction: Double, color: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule().fill(color)
                    .frame(width: max(3, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 6)
    }
}
