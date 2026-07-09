import SwiftUI
import NucleicCore
import NucleicProtocol

// MARK: - Context-window usage

/// Per-session context-window occupancy, derived from the latest turn's input tokens
/// against the model's window. Drives the document-icon metric in the composer pill.
struct ContextWindowUsage: Equatable {
    let usedTokens: Int
    let windowTokens: Int
    var utilization: Double {
        guard windowTokens > 0 else { return 0 }
        return min(100, Double(usedTokens) / Double(windowTokens) * 100)
    }
}

// MARK: - Shared formatting

/// Formatting + color helpers shared by the compact pill and the dashboard card, so
/// both read the same `AppStore` quota state identically.
private enum QuotaFormat {
    /// SF Symbols for each metric: a clock for the 5-hour window, a calendar for the
    /// weekly window, a document for the session context window.
    static let fiveHourIcon = "clock"
    static let weeklyIcon = "calendar"
    static let contextIcon = "doc.text"

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    /// "6d 23h" / "2h 14m" / "14m" — rolls every 24h into days (the weekly window can
    /// be hundreds of hours out), and drops the finest unit once days are shown since
    /// minutes are noise at that scale. Coarse anyway: the views refresh every 30s.
    static func duration(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "<1m"
    }

    static func resetCaption(_ window: UsageWindow, now: Date) -> String? {
        resetCaption(window.resetsAt, now: now)
    }

    static func resetCaption(_ resetsAt: Date?, now: Date) -> String? {
        guard let resetsAt else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return "resetting…" }
        return "resets in \(duration(remaining))"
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

    /// Bar/label tint for a dashboard usage card. Uses the softer, appearance-aware `usageBar`
    /// (lighter in dark, lower-contrast in light than the saturated accent) while a window sits
    /// in normal range, then escalates to the shared amber/red once it runs low / over so the
    /// warning still reads loudly. Shared by the Claude and Codex cards so they read identically.
    static func barColor(_ utilization: Double, palette: AppPalette) -> Color {
        switch utilization {
        case ..<75: return AppTheme.usageBar
        case ..<90: return palette.attention
        default: return palette.danger
        }
    }
}

// MARK: - Shared card pieces

/// The thin capacity meter under a usage window's label — one shape shared by every quota card.
private struct UsageBar: View {
    let fraction: Double
    let color: Color
    var body: some View {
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

/// One labeled window row — icon, name, percentage, meter, and an optional reset countdown.
/// Data-driven (plain values, not a provider-specific window type) so the Claude and Codex
/// cards render their windows through the exact same row.
private struct UsageWindowRow: View {
    let label: String
    let icon: String
    let utilization: Double
    let resetCaption: String?
    let palette: AppPalette

    var body: some View {
        let color = QuotaFormat.barColor(utilization, palette: palette)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption).foregroundStyle(.secondary)
                Text(label).font(.subheadline)
                Spacer()
                Text(QuotaFormat.percent(utilization))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(color)
            }
            UsageBar(fraction: utilization / 100, color: color)
            if let resetCaption {
                Text(resetCaption).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Compact pill

/// A compact, account-wide subscription-quota pill (used above the chat composer).
///
/// Shows, left to right: the session **context-window** usage (document icon), the
/// **5-hour** window (clock icon), and the **weekly** window (calendar icon) — each as a
/// `%` colored calm → amber → red. The account windows come from
/// `AppStore.subscriptionUsage` (real Pro/Max plan utilization via the OAuth usage
/// endpoint); when unavailable it falls back to the coarse `rate_limit_event` status,
/// and before any data arrives it shows a muted "Usage" placeholder so it's never blank.
struct QuotaIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette`: the palette environment is
    /// injected inside `RootView`'s body, which doesn't reliably reach every host.
    let palette: AppPalette
    /// Session context-window usage, when shown in a chat (nil elsewhere).
    var contextUsage: ContextWindowUsage? = nil
    /// When true, render every metric in `.secondary` (to sit quietly beside the chat
    /// composer's branch label) instead of the per-utilization calm/amber/red colors.
    var monochrome: Bool = false

    private struct Metric: Identifiable {
        let id: String
        let icon: String
        let text: String
        let color: Color
    }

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
        let metrics = metrics(now: now)
        if !metrics.isEmpty {
            HStack(spacing: 10) {
                ForEach(metrics) { metric in
                    Label(metric.text, systemImage: metric.icon)
                        .foregroundStyle(monochrome ? AnyShapeStyle(.secondary) : AnyShapeStyle(metric.color))
                }
            }
            .help(helpText(now: now))
        } else {
            Label("Usage", systemImage: "gauge.with.dots.needle.33percent")
                .foregroundStyle(.secondary)
                .help("Checking Claude subscription usage…")
        }
    }

    private func metrics(now: Date) -> [Metric] {
        var result: [Metric] = []
        if let ctx = contextUsage {
            result.append(Metric(
                id: "context", icon: QuotaFormat.contextIcon,
                text: QuotaFormat.percent(ctx.utilization),
                color: QuotaFormat.color(forPercent: ctx.utilization, palette: palette)))
        }
        if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
            if let f = usage.fiveHour {
                let util = f.utilization(at: now)
                result.append(Metric(
                    id: "fiveHour", icon: QuotaFormat.fiveHourIcon,
                    text: QuotaFormat.percent(util),
                    color: QuotaFormat.color(forPercent: util, palette: palette)))
            }
            if let w = usage.sevenDay {
                let util = w.utilization(at: now)
                result.append(Metric(
                    id: "weekly", icon: QuotaFormat.weeklyIcon,
                    text: QuotaFormat.percent(util),
                    color: QuotaFormat.color(forPercent: util, palette: palette)))
            }
        } else if let rl = store.latestRateLimit {
            result.append(Metric(
                id: "status", icon: QuotaFormat.gauge(forStatus: rl.status),
                text: QuotaFormat.statusLabel(rl.status),
                color: QuotaFormat.color(forStatus: rl.status, palette: palette)))
        }
        return result
    }

    private func helpText(now: Date) -> String {
        var lines: [String] = []
        if let ctx = contextUsage {
            lines.append("Context window: \(QuotaFormat.percent(ctx.utilization)) "
                + "(\(ctx.usedTokens.formatted()) / \(ctx.windowTokens.formatted()) tokens)")
        }
        if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
            lines.append("Claude subscription usage")
            func line(_ name: String, _ w: UsageWindow?) {
                guard let w else { return }
                var s = "  \(name): \(QuotaFormat.percent(w.utilization(at: now))) used"
                if let caption = QuotaFormat.resetCaption(w, now: now) { s += " · \(caption)" }
                lines.append(s)
            }
            line("5-hour", usage.fiveHour)
            line("Weekly", usage.sevenDay)
            line("Weekly · Opus", usage.sevenDayOpus)
            line("Weekly · Sonnet", usage.sevenDaySonnet)
        } else if let rl = store.latestRateLimit {
            var s = "Usage quota: \(QuotaFormat.statusLabel(rl.status))"
            if let resetsAt = rl.resetsAt {
                let remaining = resetsAt.timeIntervalSince(now)
                if remaining > 0 { s += " · resets in \(QuotaFormat.duration(remaining))" }
            }
            lines.append(s)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Dashboard card

/// The home-dashboard form of the quota indicator: a card (matching the stat cards)
/// with labeled progress bars for the 5-hour (clock) and weekly (calendar) windows and
/// reset countdowns. `matchHeight` lets the home view size it to the activity chart so
/// the two columns line up; it falls back to the `rate_limit_event` status, then a
/// "checking…" placeholder, so it always shows something next to the chart.
struct QuotaCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// When > 0, the card stretches to at least this height (set to the activity
    /// chart's measured height so the two columns are the same height).
    var matchHeight: CGFloat = 0
    /// The card's heading. Defaults to "Usage" for the home dashboard; the Settings ▸ Usage
    /// pane passes the provider name ("Claude") so it reads alongside the Codex card.
    var title: String = "Usage"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(.secondary)
                    Text(title).font(.headline)
                }
                content(now: context.date)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
            .frame(minHeight: matchHeight > 0 ? matchHeight : nil, alignment: .top)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
            VStack(alignment: .leading, spacing: 14) {
                windowRow("5-hour limit", icon: QuotaFormat.fiveHourIcon, usage.fiveHour, now: now)
                windowRow("Weekly limit", icon: QuotaFormat.weeklyIcon, usage.sevenDay, now: now)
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

    /// One window's row; renders nothing for an absent window.
    @ViewBuilder
    private func windowRow(_ label: String, icon: String, _ window: UsageWindow?, now: Date) -> some View {
        if let window {
            UsageWindowRow(
                label: label, icon: icon, utilization: window.utilization(at: now),
                resetCaption: QuotaFormat.resetCaption(window, now: now), palette: palette)
        }
    }
}

// MARK: - Codex usage card

/// The Codex (ChatGPT-subscription) counterpart to `QuotaCard`: the same card chrome and
/// labeled window bars, reading `AppStore.codexUsage` — the rolling limits the `codex`
/// app-server pushes during a turn (`account/rateLimits/updated`). Codex reports two windows
/// (`primary` ≈ 5-hour, `secondary` ≈ weekly); each renders through the shared `UsageWindowRow`
/// so it reads identically to the Claude card. Until a Codex turn has reported usage there's
/// nothing to poll, so it falls back to a dimmed placeholder with a "no data yet" note.
struct CodexUsageCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// When > 0, stretch to at least this height (set to the paired card's height so a row of
    /// cards lines up — mirrors `QuotaCard.matchHeight`).
    var matchHeight: CGFloat = 0
    var title: String = "Codex"

    var body: some View {
        // Re-evaluate every 30s so the "resets in" countdown stays current, matching `QuotaCard`.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(.secondary)
                    Text(title).font(.headline)
                }
                content(now: context.date)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
            .frame(minHeight: matchHeight > 0 ? matchHeight : nil, alignment: .top)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if let usage = store.codexUsage, usage.hasData {
            VStack(alignment: .leading, spacing: 14) {
                windowRow(usage.primary, fallbackLabel: "5-hour limit", icon: QuotaFormat.fiveHourIcon, now: now)
                windowRow(usage.secondary, fallbackLabel: "Weekly limit", icon: QuotaFormat.weeklyIcon, now: now)
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                placeholderRow("5-hour limit", icon: QuotaFormat.fiveHourIcon)
                placeholderRow("Weekly limit", icon: QuotaFormat.weeklyIcon)
            }
            .opacity(0.5)
            Text("Codex usage appears once a Codex chat reports it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// One live Codex window; renders nothing for an absent window. Labels itself from the
    /// window's reported length when codex sends one, else the positional fallback.
    @ViewBuilder
    private func windowRow(
        _ window: CodexUsageWindow?, fallbackLabel: String, icon: String, now: Date
    ) -> some View {
        if let window {
            UsageWindowRow(
                label: window.label ?? fallbackLabel, icon: icon,
                utilization: window.utilization(at: now),
                resetCaption: QuotaFormat.resetCaption(window.resetsAt, now: now), palette: palette)
        }
    }

    /// A dimmed, dataless mirror of `UsageWindowRow`: the label and an empty bar, with the
    /// percentage shown as "—" so the row's shape reads without implying a real value.
    private func placeholderRow(_ label: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption).foregroundStyle(.secondary)
                Text(label).font(.subheadline)
                Spacer()
                Text("—")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Capsule().fill(Color.secondary.opacity(0.18)).frame(height: 6)
        }
    }
}
