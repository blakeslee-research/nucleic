import SwiftUI
import NucleicCore
import HydrangeaProtocol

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
    /// Grok bills a credit allowance rather than a time window, so its rows read as credits.
    static let creditsIcon = "creditcard"
    static let onDemandIcon = "plus.forwardslash.minus"

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    /// "6d 23h" / "2h 14m" / "14m". Shared with the Intelligence routing notes, which have to
    /// say when a quota-blocked lane frees up in the same words these cards do.
    static func duration(_ interval: TimeInterval) -> String { QuotaDuration.short(interval) }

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
/// Shows, left to right: the session **context-window** usage (document icon) and then the
/// account windows of **the provider this chat actually runs on** — each as a `%` colored
/// calm → amber → red. A Claude chat shows the 5-hour (clock) and weekly (calendar) windows
/// plus Fable's separate weekly cap when present, from `AppStore.subscriptionUsage`
/// (real Pro/Max utilization via the OAuth usage endpoint),
/// falling back to the coarse `rate_limit_event` status; a Codex chat shows the ChatGPT weekly
/// window from `AppStore.codexUsage` instead, so the pill never reports Claude's quota next to
/// a GPT model; a Grok chat shows the billing period's credit allowance from
/// `AppStore.grokUsage`. Providers that report no quota at all (the ACP wrappers) show only the
/// context window. Before a provider's data arrives it shows a muted "Usage" placeholder so
/// it's never blank.
struct QuotaIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette`: the palette environment is
    /// injected inside `RootView`'s body, which doesn't reliably reach every host.
    let palette: AppPalette
    /// Session context-window usage, when shown in a chat (nil elsewhere).
    var contextUsage: ContextWindowUsage? = nil
    /// The backend this chat runs on, which selects whose subscription quota is reported.
    /// `nil` (no chat in context) reads as Claude, the app's default provider.
    var backend: BackendID? = nil
    /// When true, render every metric in `.secondary` (to sit quietly beside the chat
    /// composer's branch label) instead of the per-utilization calm/amber/red colors.
    var monochrome: Bool = false
    /// Compacts the chat's context. Nil (no chat, or one another device owns) hides the button.
    /// Offered beside the context metric once that passes ``compactThreshold`` percent.
    var onCompact: (() -> Void)? = nil
    /// A compaction is in flight: the button shows a spinner and ignores clicks.
    var isCompacting: Bool = false
    /// The agent is mid-turn, so the context can't be swapped out from under it.
    var compactDisabled: Bool = false
    /// Why the last compaction attempt did nothing, surfaced on the button's tooltip.
    var compactIssue: String? = nil

    /// Context-window utilization (percent) above which Compact is offered.
    static let compactThreshold = 50.0

    private struct Metric: Identifiable {
        let id: String
        let icon: String
        let text: String
        let color: Color
    }

    /// Which subscription the account windows come from, resolved from `backend`: Claude's
    /// polled OAuth windows, Codex's pushed weekly window, Grok's polled credit allowance, or
    /// none for the providers that report no quota (the ACP wrapper agents) — there only the
    /// context window shows.
    private enum QuotaSource { case claude, codex, grok, none }

    private var source: QuotaSource {
        guard let backend else { return .claude }
        if backend.isCodexFamily { return .codex }
        if backend == .grok { return .grok }
        return backend == .claudeCode ? .claude : .none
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
                    if metric.id == "context", showsCompact { compactButton }
                }
            }
            .help(helpText(now: now))
        } else if let placeholderHelp {
            Label("Usage", systemImage: "gauge.with.dots.needle.33percent")
                .foregroundStyle(.secondary)
                .help(placeholderHelp)
        }
    }

    private var showsCompact: Bool {
        guard onCompact != nil, let ctx = contextUsage else { return false }
        return ctx.utilization > Self.compactThreshold
    }

    /// Summarizes the conversation and restarts the agent's context with the summary. The model is
    /// the Settings choice (`ConversationCompactionModel`), named in the tooltip.
    private var compactButton: some View {
        Button {
            onCompact?()
        } label: {
            HStack(spacing: 4) {
                if isCompacting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: compactIssue == nil ? "arrow.down.right.and.arrow.up.left" : "exclamationmark.triangle")
                }
                Text(isCompacting ? "Compacting…" : "Compact")
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(compactIssue == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.attention))
        .disabled(isCompacting || compactDisabled)
        .help(compactHelp)
    }

    private var compactHelp: String {
        if let compactIssue { return compactIssue }
        if compactDisabled { return "Compact is available once the agent finishes its turn." }
        let model = ConversationCompactionModel.current.label
        return "Summarize this conversation with \(model) and restart the agent's context "
            + "with that summary. The transcript here stays as it is."
    }

    /// The tooltip for the dataless "Usage" placeholder, phrased for the provider in play.
    /// `nil` for providers that publish no quota at all — there the pill hides rather than
    /// promising a number that will never arrive.
    private var placeholderHelp: String? {
        switch source {
        case .claude: return "Checking Claude subscription usage…"
        case .codex: return "Codex usage appears once a Codex chat reports it."
        case .grok: return "Checking Grok credit usage…"
        case .none: return nil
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
        func append(_ id: String, _ icon: String, _ utilization: Double) {
            result.append(Metric(
                id: id, icon: icon, text: QuotaFormat.percent(utilization),
                color: QuotaFormat.color(forPercent: utilization, palette: palette)))
        }
        switch source {
        case .claude:
            if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
                if let f = usage.fiveHour {
                    append("fiveHour", QuotaFormat.fiveHourIcon, f.utilization(at: now))
                }
                if let w = usage.sevenDay {
                    append("weekly", QuotaFormat.weeklyIcon, w.utilization(at: now))
                }
                if let fable = usage.sevenDayFable {
                    append("fableWeekly", "sparkles", fable.utilization(at: now))
                }
            } else if let rl = store.latestRateLimit {
                // The coarse `rate_limit_event` fallback is Claude stream telemetry, so it only
                // stands in for Claude's windows.
                result.append(Metric(
                    id: "status", icon: QuotaFormat.gauge(forStatus: rl.status),
                    text: QuotaFormat.statusLabel(rl.status),
                    color: QuotaFormat.color(forStatus: rl.status, palette: palette)))
            }
        case .codex:
            // Codex enforces only the weekly window, and pushes it during a turn.
            if let weekly = store.codexUsage?.weekly {
                append("codexWeekly", QuotaFormat.weeklyIcon, weekly.utilization(at: now))
            }
        case .grok:
            // Grok bills one credit pool per period, plus an optional on-demand overage bucket
            // most accounts never enable — that second metric shows only when it's in play.
            if let usage = store.grokUsage {
                append("grokCredits", QuotaFormat.creditsIcon, usage.utilization(at: now))
                if let onDemand = usage.onDemandUtilization(at: now) {
                    append("grokOnDemand", QuotaFormat.onDemandIcon, onDemand)
                }
            }
        case .none:
            break
        }
        return result
    }

    private func helpText(now: Date) -> String {
        var lines: [String] = []
        if let ctx = contextUsage {
            lines.append("Context window: \(QuotaFormat.percent(ctx.utilization)) "
                + "(\(ctx.usedTokens.formatted()) / \(ctx.windowTokens.formatted()) tokens)")
        }
        /// One "  Name: 42% used · resets in 2h" line, shared by both providers' windows.
        func line(_ name: String, _ utilization: Double, _ resetsAt: Date?) {
            var s = "  \(name): \(QuotaFormat.percent(utilization)) used"
            if let caption = QuotaFormat.resetCaption(resetsAt, now: now) { s += " · \(caption)" }
            lines.append(s)
        }
        switch source {
        case .claude:
            if let usage = store.subscriptionUsage, usage.peakUtilization != nil {
                lines.append("Claude subscription usage")
                func claudeLine(_ name: String, _ w: UsageWindow?) {
                    guard let w else { return }
                    line(name, w.utilization(at: now), w.resetsAt)
                }
                claudeLine("5-hour", usage.fiveHour)
                claudeLine("Weekly", usage.sevenDay)
                claudeLine("Weekly · Fable", usage.sevenDayFable)
                claudeLine("Weekly · Opus", usage.sevenDayOpus)
                claudeLine("Weekly · Sonnet", usage.sevenDaySonnet)
            } else if let rl = store.latestRateLimit {
                var s = "Usage quota: \(QuotaFormat.statusLabel(rl.status))"
                if let resetsAt = rl.resetsAt {
                    let remaining = resetsAt.timeIntervalSince(now)
                    if remaining > 0 { s += " · resets in \(QuotaFormat.duration(remaining))" }
                }
                lines.append(s)
            }
        case .codex:
            if let weekly = store.codexUsage?.weekly {
                lines.append("Codex subscription usage")
                line(weekly.label ?? "Weekly", weekly.utilization(at: now), weekly.resetsAt)
            }
        case .grok:
            if let usage = store.grokUsage {
                lines.append("Grok subscription usage")
                line(usage.cycleLabel, usage.utilization(at: now), usage.resetsAt)
                if let onDemand = usage.onDemandUtilization(at: now) {
                    line("On-demand", onDemand, usage.resetsAt)
                }
            }
        case .none:
            break
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Dashboard card

/// The home-dashboard form of the quota indicator: a card (matching the stat cards)
/// with labeled progress bars and reset countdowns for the 5-hour (clock), weekly (calendar),
/// and optional Fable-weekly windows. `matchHeight` lets the home view size it to the neighboring stats grid so
/// the two columns line up; it falls back to the `rate_limit_event` status, then a
/// "checking…" placeholder, so it always shows something in the dashboard.
struct QuotaCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// When > 0, the card stretches to at least this height (set to the stats grid's
    /// measured height so the two columns are the same height).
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
                windowRow("Weekly · Fable", icon: "sparkles", usage.sevenDayFable, now: now)
            }
        } else if let failure = store.lastUsageFetchError {
            // The precise windows are missing *because the fetch is failing* — say so. This is
            // the case that used to render as a bare "Quota OK": true as far as the coarse
            // per-turn telemetry goes, but read as "we have your quota" when in fact Intelligence
            // routing is flying blind on the Claude lane. The coarse status still shows, demoted
            // to a caption, since it's the only real signal left.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(palette.logAttention)
                    Text("Subscription usage unavailable")
                }
                .font(.callout)
                Text(failure).font(.caption).foregroundStyle(.secondary)
                if let rl = store.latestRateLimit {
                    Text("Last reported: quota \(QuotaFormat.statusLabel(rl.status))")
                        .font(.caption).foregroundStyle(.tertiary)
                }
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
/// labeled window bar, reading `AppStore.codexUsage` — the rolling weekly limit the `codex`
/// app-server pushes during a turn (`account/rateLimits/updated`). Codex retired its short
/// (~5-hour) window, so only the weekly one renders now, through the shared `UsageWindowRow`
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
                windowRow(usage.weekly, fallbackLabel: "Weekly limit", icon: QuotaFormat.weeklyIcon, now: now)
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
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
        QuotaPlaceholderRow(label: label, icon: icon)
    }
}

/// A dimmed, dataless mirror of `UsageWindowRow`: the label and an empty bar, with the
/// percentage shown as "—" so the row's shape reads without implying a real value. Shared by
/// the provider cards that can sit on the dashboard before their first reading lands.
private struct QuotaPlaceholderRow: View {
    let label: String
    let icon: String

    var body: some View {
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

// MARK: - Grok usage card

/// The Grok (xAI-subscription) counterpart to `QuotaCard`: the same card chrome and labeled
/// bars, reading `AppStore.grokUsage` — the billing period's included credit allowance that
/// `GrokUsageFetcher` polls from grok's chat proxy, the same numbers `grok`'s own `/usage`
/// screen shows. Grok bills credits rather than time windows, so the primary row is the
/// period's allowance ("Weekly credits" / "Monthly credits"); the on-demand overage row joins
/// it only for accounts that have on-demand billing enabled with a cap. Until the first poll
/// finds a `grok login` there's nothing to show, so it falls back to a dimmed placeholder.
struct GrokUsageCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// When > 0, stretch to at least this height (mirrors `QuotaCard.matchHeight`).
    var matchHeight: CGFloat = 0
    var title: String = "Grok"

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
        if let usage = store.grokUsage {
            VStack(alignment: .leading, spacing: 14) {
                UsageWindowRow(
                    label: usage.cycleLabel, icon: QuotaFormat.creditsIcon,
                    utilization: usage.utilization(at: now),
                    resetCaption: QuotaFormat.resetCaption(usage.resetsAt, now: now),
                    palette: palette)
                if let onDemand = usage.onDemandUtilization(at: now) {
                    UsageWindowRow(
                        label: "On-demand", icon: QuotaFormat.onDemandIcon,
                        utilization: onDemand,
                        resetCaption: QuotaFormat.resetCaption(usage.resetsAt, now: now),
                        palette: palette)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                QuotaPlaceholderRow(label: "Credits", icon: QuotaFormat.creditsIcon)
            }
            .opacity(0.5)
            Text("Grok usage appears once you've run `grok login`.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
