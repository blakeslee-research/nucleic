import SwiftUI
import NucleicCore

/// Everything the nash agent shell emitted for the open chat, live (docs/NASH.md §5).
///
/// nash is the agent's own shell, so its gates see every command it runs *and* the data crossing
/// every redirect, pipe, and `$(…)`. Only the exec events survive into the Control panel's command
/// feed; the rest are reduced to a log line. This panel is the unreduced view — one row per
/// emission, filterable by emitting environment and kind, with the (already in-guest-redacted)
/// payload preview expandable inline. Reads straight off `AppStore.nashEvents`, so it fills in as
/// the agent, its VMs, host commands, and managed containers work.
struct NashViewerPanel: View {
    let session: Session?
    @Environment(AppStore.self) private var store

    @State private var kindFilter: NashEvent.Kind?
    @State private var environmentFilter: NashEnvironment?
    @State private var query = ""
    /// Auto-scroll to the newest row. Pausing lets you read while the agent keeps working.
    @State private var follow = true
    @State private var expanded: Set<UInt64> = []

    private var allEvents: [NashEvent] {
        guard let session else { return [] }
        return store.nashEvents.events(for: session.id)
    }

    private var environments: [NashEnvironment] {
        guard let session else { return [] }
        var available = Set(store.nashEvents.environments(for: session.id))
        // Keep the session's primary environment available before its first emission and after a
        // clear. Also retain the current choice if clearing removed its last retained event.
        available.insert(.agent)
        if let environmentFilter { available.insert(environmentFilter) }
        return available.sorted { $0.sortKey < $1.sortKey }
    }

    /// Newest first — the log reads top-down, so the emission you just triggered is where your eyes
    /// already are.
    private var events: [NashEvent] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        return allEvents.filter { event in
            guard environmentFilter == nil || event.environment == environmentFilter else {
                return false
            }
            guard kindFilter == nil || event.kind == kindFilter else { return false }
            guard !needle.isEmpty else { return true }
            return event.summary.lowercased().contains(needle)
                || event.detail?.lowercased().contains(needle) == true
                || event.preview?.lowercased().contains(needle) == true
        }
        .reversed()
    }

    var body: some View {
        Group {
            if session == nil {
                placeholder("No chat open")
            } else {
                VStack(spacing: 0) {
                    controls
                    Divider()
                    list
                }
            }
        }
        .onChange(of: session?.id) {
            environmentFilter = nil
            expanded.removeAll()
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("Environment", selection: $environmentFilter) {
                Text("All environments").tag(NashEnvironment?.none)
                ForEach(environments, id: \.self) { environment in
                    Label(environment.label, systemImage: environment.systemImage)
                        .tag(Optional(environment))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 140)
            .help("Filter by the environment that emitted the event")

            Picker("Kind", selection: $kindFilter) {
                Text("All kinds").tag(NashEvent.Kind?.none)
                ForEach(NashEvent.Kind.allCases, id: \.self) { kind in
                    Text(kind.label).tag(Optional(kind))
                }
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()

            TextField("Filter", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .frame(minWidth: 80)

            Text("\(events.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help("\(events.count) shown · \(session.map { store.nashEvents.total(for: $0.id) } ?? 0) since launch")

            Button { follow.toggle() } label: {
                Image(systemName: follow ? "pause.circle" : "play.circle")
            }
            .buttonStyle(.borderless)
            .help(follow ? "Pause auto-scroll" : "Follow new emissions")

            Button {
                if let id = session?.id { store.nashEvents.clear(sessionID: id) }
                expanded.removeAll()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Clear the retained rows")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if events.isEmpty {
                        Text(allEvents.isEmpty ? "No nash emissions yet." : "Nothing matches this filter.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                    ForEach(events) { event in
                        NashEventRow(
                            event: event,
                            isExpanded: expanded.contains(event.id),
                            toggle: { toggle(event) })
                        .id(event.id)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: events.first?.id) {
                guard follow, let newest = events.first?.id else { return }
                proxy.scrollTo(newest, anchor: .top)
            }
        }
    }

    private func toggle(_ event: NashEvent) {
        if expanded.contains(event.id) { expanded.remove(event.id) } else { expanded.insert(event.id) }
    }

    private func placeholder(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One emission: timestamp, kind badge, summary over an optional structural detail line, and —
/// for the data-flow kinds — a disclosure that reveals the captured payload preview.
private struct NashEventRow: View {
    let event: NashEvent
    let isExpanded: Bool
    let toggle: () -> Void

    private var kindColor: Color {
        switch event.kind {
        case .exec: .blue
        case .cd: .teal
        case .export: .purple
        case .redirect: .green
        case .cmdsub: .mint
        case .pipe: .indigo
        case .fallback: .orange
        case .dropped: .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(event.at, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                Text(event.kind.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(kindColor)
                    .frame(width: 58, alignment: .leading)
                Label(event.environment.label, systemImage: event.environment.systemImage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 92, alignment: .leading)
                    .help("Emitted by \(event.environment.label)")
                VStack(alignment: .leading, spacing: 0) {
                    Text(event.summary)
                        .font(.caption.monospaced())
                        .foregroundStyle(event.kind == .dropped ? Color.red : .primary)
                    if let detail = event.detail {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if event.preview != nil {
                    Button(action: toggle) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
            if isExpanded, let preview = event.preview {
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if event.truncated {
                        Text("… truncated (nash caps previews)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.sidebar, in: RoundedRectangle(cornerRadius: 4))
                .padding(.leading, 66)
            }
        }
        .textSelection(.enabled)
    }
}

private extension NashEnvironment {
    var systemImage: String {
        switch kind {
        case .agent: "sparkles"
        case .host: "desktopcomputer"
        case .macVM: "macwindow"
        case .linuxVM: "display"
        case .container: "shippingbox"
        case .app: "hammer"
        }
    }
}
