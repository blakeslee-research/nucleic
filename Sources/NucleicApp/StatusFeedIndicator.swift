import SwiftUI
import NucleicCore

/// A compact, account-wide service-status pill: one glyph summarizing the health of the
/// watched provider components (Claude Code / Claude API and Codex / OpenAI APIs), plus a
/// count when something's wrong. Calm and quiet (a check, in `success` or muted) while
/// everything is operational; it escalates to an amber warning with the active-incident
/// count the moment a watched component has an unresolved incident. Hovering reveals a
/// per-component breakdown plus a few recent resolved incidents for context.
///
/// Reads `AppStore.statusFeeds` (refreshed by `startStatusPolling()`); before the first
/// fetch it shows a muted "Status" placeholder so it's never blank. Mirrors how
/// `QuotaIndicator` sits beside the composer.
struct StatusFeedIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette` for the same reason `QuotaIndicator`
    /// takes it: the palette environment isn't reliably injected at every host.
    let palette: AppPalette
    /// When true, render the calm/operational state in `.secondary` to sit quietly beside
    /// the composer's branch label. Active incidents always render in their warning color so
    /// a problem still reads loudly.
    var monochrome: Bool = false

    /// How many recent resolved incidents the hover tooltip lists for context.
    private let recentLimit = 5

    var body: some View {
        content
            .font(.caption)
            .help(helpText(feeds: store.statusFeeds))
    }

    @ViewBuilder
    private var content: some View {
        let feeds = store.statusFeeds
        let activeCount = feeds.flatMap(\.activeIncidents).count
        if feeds.isEmpty {
            Label("Status", systemImage: "dot.radiowaves.up.forward")
                .foregroundStyle(.secondary)
        } else if activeCount == 0 {
            Label("Operational", systemImage: "checkmark.circle.fill")
                .foregroundStyle(monochrome ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.success))
        } else {
            Label("\(activeCount) incident\(activeCount == 1 ? "" : "s")",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.attention)
        }
    }

    /// A plain-text breakdown for the hover tooltip: each provider's watched components with
    /// their live state, then a short "Recent" list of resolved incidents.
    private func helpText(feeds: [StatusFeed]) -> String {
        guard !feeds.isEmpty else { return "Checking service status…" }
        let now = Date()
        var lines: [String] = []

        for feed in feeds {
            lines.append(feed.provider.displayName)
            for component in feed.provider.watched {
                let active = feed.incidents.first {
                    !$0.isResolved && $0.components.contains(component.name)
                }
                if let incident = active {
                    lines.append("  ⚠ \(component.name) — \(incident.state ?? "active") · \(incident.title)")
                } else {
                    lines.append("  • \(component.name) — operational")
                }
            }
        }

        let recent = feeds.flatMap(\.incidents)
            .filter(\.isResolved)
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            .prefix(recentLimit)
        if !recent.isEmpty {
            lines.append("")
            lines.append("Recent")
            for incident in recent {
                let components = incident.components.joined(separator: ", ")
                let when = incident.updatedAt
                    .map { " · " + Self.relative.localizedString(for: $0, relativeTo: now) } ?? ""
                lines.append("  • \(components) · \(incident.title)\(when)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}
