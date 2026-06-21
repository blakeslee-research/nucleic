import SwiftUI
import NucleicCore

/// A compact, account-wide service-status pill with a rich popover. Calm and quiet (a check,
/// in `success` or muted) while every watched provider component is operational; when any has
/// an unresolved incident it turns amber and names the affected providers (e.g. "Claude,
/// OpenAI"). Clicking — or hovering briefly — opens an elegant panel listing the **current**
/// incidents (active only), grouped by provider, each linking to its status page.
///
/// Reads `AppStore.statusFeeds` (refreshed by `startStatusPolling()`); before the first fetch
/// it shows a muted "Status" placeholder so it's never blank. Mirrors how `QuotaIndicator`
/// sits beside the composer.
struct StatusFeedIndicator: View {
    @Environment(AppStore.self) private var store
    /// Passed in rather than read from `\.appPalette` for the same reason `QuotaIndicator`
    /// takes it: the palette environment isn't reliably injected at every host.
    let palette: AppPalette
    /// When true, render the calm/operational state in `.secondary` to sit quietly beside the
    /// composer's branch label. Active incidents always render amber so a problem reads loudly.
    var monochrome: Bool = false

    @State private var showingPopover = false
    @State private var hovering = false

    var body: some View {
        Button { showingPopover.toggle() } label: { pill }
            .buttonStyle(.plain)
            .font(.caption)
            .onHover { hovering = $0 }
            // Debounce hover-to-open so brushing past the pill doesn't pop the panel; the
            // task auto-cancels when `hovering` flips back, so leaving early won't open it.
            .task(id: hovering) {
                guard hovering else { return }
                try? await Task.sleep(for: .milliseconds(450))
                if hovering { showingPopover = true }
            }
            .popover(isPresented: $showingPopover, arrowEdge: .top) { popover }
    }

    // MARK: - Pill

    @ViewBuilder
    private var pill: some View {
        let feeds = store.statusFeeds
        let active = feeds.flatMap(\.activeIncidents)
        let providers = feeds.filter(\.hasActiveIncident).map(\.provider.displayName)
        if feeds.isEmpty {
            Label("Status", systemImage: "dot.radiowaves.up.forward")
                .foregroundStyle(.secondary)
        } else if active.isEmpty {
            Label("Operational", systemImage: "checkmark.circle.fill")
                .foregroundStyle(monochrome ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.success))
        } else {
            // Incident count, then which providers are affected, e.g. "2 incidents (Claude, OpenAI)".
            Label("\(active.count) incident\(active.count == 1 ? "" : "s") (\(providers.joined(separator: ", ")))",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.attention)
        }
    }

    // MARK: - Popover (current events only)

    @ViewBuilder
    private var popover: some View {
        let feeds = store.statusFeeds
        let active = feeds.filter(\.hasActiveIncident)
        VStack(alignment: .leading, spacing: 14) {
            header(active: active, hasData: !feeds.isEmpty)
            if feeds.isEmpty {
                Text("Checking service status…")
                    .font(.callout).foregroundStyle(.secondary)
            } else if active.isEmpty {
                Text(StatusProvider.allCases.map(\.displayName).joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(active, id: \.provider) { incidentGroup($0) }
                }
            }
        }
        .padding(18)
        .frame(width: 340, alignment: .leading)
    }

    private func header(active: [StatusFeed], hasData: Bool) -> some View {
        let ok = active.isEmpty
        let icon = !hasData ? "dot.radiowaves.up.forward" : (ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        let tint: AnyShapeStyle = !hasData
            ? AnyShapeStyle(.secondary)
            : (ok ? AnyShapeStyle(palette.success) : AnyShapeStyle(palette.attention))
        let title = !hasData ? "Service status" : (ok ? "All systems operational" : "Active incidents")
        return HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).font(.title3)
            Text(title).font(.headline)
        }
    }

    private func incidentGroup(_ feed: StatusFeed) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(feed.provider.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(feed.activeIncidents) { incident in
                HStack(alignment: .top, spacing: 9) {
                    Circle().fill(palette.attention).frame(width: 7, height: 7).padding(.top, 5)
                    VStack(alignment: .leading, spacing: 3) {
                        incidentTitle(incident)
                        Text(metaLine(incident))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// The incident title, linking to its status-page entry when the feed provides one.
    @ViewBuilder
    private func incidentTitle(_ incident: StatusIncident) -> some View {
        if let url = incident.url {
            Link(incident.title, destination: url)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(incident.title)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "Claude API · Investigating · 12m ago" — affected component(s), live state, and how
    /// long since the last update.
    private func metaLine(_ incident: StatusIncident) -> String {
        var parts = [incident.components.joined(separator: ", ")]
        if let state = incident.state { parts.append(state) }
        if let updatedAt = incident.updatedAt {
            parts.append(Self.relative.localizedString(for: updatedAt, relativeTo: Date()))
        }
        return parts.joined(separator: " · ")
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}
