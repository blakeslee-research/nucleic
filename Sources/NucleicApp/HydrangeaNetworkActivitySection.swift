import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaNode

/// Settings ▸ Hydrangea ▸ Diagnostics — the **Network activity** viewer: what this Mac is
/// exchanging with its peers, read three ways over the same `HydrangeaNetworkActivity` model —
/// a flow map (the mesh topology with live traffic on its links), a list of flows (one row per
/// peer/kind/direction), and a timeline of individual events plus the node's own log.
///
/// The section owns no data. `AppStore` collects the activity (`store.networkActivity`) and
/// exposes a poll round (`refreshNetworkActivityPolls`); the section runs that round every two
/// seconds while the pane is on screen (SwiftUI cancels the task when it goes away) and keeps
/// two pieces of derived state — `now` and the map's `edgeActivity` — in `@State`, recomputed
/// once per tick rather than per frame. Everything that decides what a row says or which rows
/// show lives in `HydrangeaNetworkActivityPresentation`, so it is testable without a window.
///
/// The map's packet animation is **off by default and not persisted**: `animating` is plain
/// `@State`, and is also cleared whenever the map stops being the thing on screen — switching to
/// Flows or Timeline, Reduce Motion turning on, the pane going away — so coming back to the map
/// never resumes it without a press.
struct HydrangeaNetworkActivitySection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(HydrangeaNetworkActivityPreferences.modeKey)
    private var modeRaw = HydrangeaNetworkActivityMode.map.rawValue
    @AppStorage(HydrangeaNetworkActivityPreferences.groupByPeerKey)
    private var groupByPeer = false

    /// Deliberately not persisted — see the type comment.
    @State private var animating = false
    @State private var now = Date()
    @State private var edgeActivity: [HydrangeaNetworkEdgeActivity] = []
    /// The kinds the Flows and Timeline lists are narrowed to; empty means every kind.
    @State private var kindFilter: Set<HydrangeaNetworkFlowKind> = []
    @State private var levelFilter = HydrangeaNetworkActivityLevelFilter.all
    @State private var nodeLogExpanded = false
    @State private var nodeLog: [HydrangeaDiagnosticsLogEntry] = []
    /// The in-flight "Clear node log", kept so leaving the pane can cancel it.
    @State private var clearNodeLogTask: Task<Void, Never>?

    private typealias Presentation = HydrangeaNetworkActivityPresentation

    private var activity: HydrangeaNetworkActivity { store.networkActivity }

    private var mode: HydrangeaNetworkActivityMode {
        HydrangeaNetworkActivityMode(rawValue: modeRaw) ?? .map
    }

    /// What the map is actually told: the button's state, unless Reduce Motion vetoes it.
    private var effectiveAnimating: Bool { animating && !reduceMotion }

    /// The one-line explanation shown in place of (or above) an empty view, if any.
    private var notice: String? {
        Presentation.emptyNotice(
            syncRunning: store.syncRunning,
            hasActivity: !activity.timeline.isEmpty || !activity.peerLinks.isEmpty)
    }

    var body: some View {
        Section {
            statusRow
            controlsRow
            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch mode {
            case .map: mapContent
            case .flows: flowsContent
            case .timeline: timelineContent
            }
        } header: {
            Text("Network activity")
        } footer: {
            Text("Lists what this Mac is exchanging with its peers: a map of the links, the "
                + "flows on them, and a timeline of events. The map's animation is off by default "
                + "— press Animate to start it; it stops when you leave this pane. Volumes are "
                + "shown only where they are known.")
        }
        // Animation never outlives the conditions that allowed it (see the type comment).
        .onChange(of: mode) {
            if !Presentation.animationAllowed(mode: mode, reduceMotion: reduceMotion) {
                animating = false
            }
        }
        .onChange(of: reduceMotion) {
            if !Presentation.animationAllowed(mode: mode, reduceMotion: reduceMotion) {
                animating = false
            }
        }
        .onDisappear {
            animating = false
            clearNodeLogTask?.cancel()
            clearNodeLogTask = nil
        }
    }

    // MARK: Status and controls

    private var statusRow: some View {
        let liveFlowCount = Presentation.liveFlowCount(
            Array(activity.flows.values), now: now, liveWindow: activity.liveWindow)
        let live = liveFlowCount > 0
        let text = Presentation.statusLine(
            peerCount: activity.peerLinks.values.filter(\.online).count,
            liveFlowCount: liveFlowCount,
            // `lastEventAt` outlives Clear and pruning; with nothing left to list, "none yet"
            // is the honest answer.
            lastActivity: activity.timeline.isEmpty ? nil : activity.lastEventAt,
            now: now)
        return HStack(spacing: 8) {
            Circle()
                .fill(live ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(text).font(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        // The poll lives on the one row that is always present, so it runs exactly as long as
        // the section is on screen.
        .task { await poll() }
        // A burst of events should show on the map within a tick, not wait for the next poll.
        .onChange(of: activity.lastEventAt) { refreshProjection() }
    }

    private var controlsRow: some View {
        HStack(spacing: 10) {
            Picker("View", selection: Binding(
                get: { mode }, set: { modeRaw = $0.rawValue })) {
                ForEach(HydrangeaNetworkActivityMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            if mode == .map { animateButton }
            Button {
                store.clearNetworkActivity()
                edgeActivity = []
                now = Date()
            } label: {
                Text("Clear")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Forget the flows and timeline shown here")
        }
    }

    /// Off → "Animate", on → "Pause". Only offered on the map (the one place anything animates),
    /// and turned off by Reduce Motion — which also forces the map's overlay off.
    private var animateButton: some View {
        Button {
            animating.toggle()
        } label: {
            Label(
                effectiveAnimating ? "Pause" : "Animate",
                systemImage: effectiveAnimating ? "pause.fill" : "play.fill")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(reduceMotion)
        .help(reduceMotion
            ? "Turned off by Reduce Motion"
            : (effectiveAnimating ? "Pause the flow animation" : "Animate the flows on the map"))
    }

    // MARK: Map

    private var mapContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HydrangeaFlowMapView(
                graph: store.meshGraph, activity: edgeActivity, animating: effectiveAnimating,
                height: 320)
            legend
        }
    }

    /// One chip per kind currently moving on the map, then what the link colors mean.
    private var legend: some View {
        let kinds = Presentation.legendKinds(activity: edgeActivity)
        return VStack(alignment: .leading, spacing: 6) {
            if kinds.isEmpty {
                Text("Nothing moving in the last \(Int(activity.liveWindow)) seconds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(kinds, id: \.self) { kind in
                        let tint = HydrangeaFlowStyle.color(for: kind)
                        Label(kind.label, systemImage: kind.systemImage)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(tint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(tint.opacity(0.12), in: Capsule())
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            let lines = Presentation.mapLineLegend(graph: store.meshGraph)
            FlowLayout(spacing: 12) {
                swatch("LAN / Direct", MeshGraphStyle.transportColor(.lan))
                swatch("Tailnet", MeshGraphStyle.transportColor(.tailnet))
                swatch("Relay", MeshGraphStyle.transportColor(.relay))
                swatch("Inbound", MeshGraphStyle.inbound)
                // The same two hearsay/down line styles the mesh viewer explains, drawn the way
                // the map draws them (dashed; the down one faint).
                if lines.reported {
                    swatch("Reported by a peer", .secondary, dashed: true, opacity: 0.85)
                }
                if lines.notConnected {
                    swatch("Not connected", .secondary, dashed: true, opacity: 0.35)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func swatch(
        _ title: String, _ color: Color, dashed: Bool = false, opacity: Double = 1
    ) -> some View {
        HStack(spacing: 4) {
            if dashed {
                HydrangeaLegendDash()
                    .stroke(
                        color.opacity(opacity),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 3]))
                    .frame(width: 14, height: 3)
            } else {
                Capsule().fill(color.opacity(opacity)).frame(width: 14, height: 3)
            }
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    // MARK: Flows

    private var flowsContent: some View {
        let sections = Presentation.flowSections(
            flows: Array(activity.flows.values), now: now, liveWindow: activity.liveWindow,
            kinds: kindFilter)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                kindMenu
                Toggle("Group by peer", isOn: $groupByPeer)
                    .toggleStyle(.checkbox)
                    .font(.callout)
                Spacer(minLength: 0)
            }
            if sections.live.isEmpty && sections.recent.isEmpty {
                if notice == nil {
                    Text(kindFilter.isEmpty ? "No flows to show." : "No flows match this filter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !sections.live.isEmpty {
                            listHeader("Live")
                            flowRows(sections.live, live: true)
                        }
                        if !sections.recent.isEmpty {
                            if !sections.live.isEmpty { Divider().padding(.vertical, 4) }
                            listHeader("Recent")
                            flowRows(sections.recent, live: false)
                        }
                    }
                    .padding(8)
                }
                .frame(height: 260)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    @ViewBuilder
    private func flowRows(_ flows: [HydrangeaNetworkFlow], live: Bool) -> some View {
        if groupByPeer {
            ForEach(Presentation.groupByPeer(flows)) { group in
                Text(group.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                ForEach(group.flows) { flow in
                    HydrangeaNetworkFlowRow(flow: flow, now: now, live: live, showsPeer: false)
                }
            }
        } else {
            ForEach(flows) { flow in
                HydrangeaNetworkFlowRow(flow: flow, now: now, live: live, showsPeer: true)
            }
        }
    }

    private func listHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.bottom, 2)
    }

    // MARK: Timeline

    private var timelineContent: some View {
        let events = Presentation.timelineRows(
            activity.timeline, kinds: kindFilter, level: levelFilter,
            limit: Presentation.timelineLimit)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                kindMenu
                Picker("Level", selection: $levelFilter) {
                    ForEach(HydrangeaNetworkActivityLevelFilter.allCases) { level in
                        Text(level.label).tag(level)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .help("Show only events at or above this level")
                Spacer(minLength: 0)
            }
            if events.isEmpty {
                if notice == nil {
                    Text("No events match these filters.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(events) { event in
                            HydrangeaNetworkEventRow(event: event)
                        }
                    }
                    .padding(8)
                }
                .frame(height: 260)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            nodeLogGroup
        }
    }

    /// The node's own log (server, client, durability, garbage collection) — fetched on the poll
    /// tick while the group is open, and once immediately when it opens.
    private var nodeLogGroup: some View {
        let rows = Presentation.nodeLogRows(nodeLog, limit: Presentation.nodeLogLimit)
        return DisclosureGroup(isExpanded: $nodeLogExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Last \(Presentation.nodeLogLimit) entries")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Clear node log") {
                        clearNodeLogTask?.cancel()
                        // Held in state and cancelled when the pane goes away, so it can't write
                        // `nodeLog` after the section is gone.
                        clearNodeLogTask = Task {
                            await store.clearHydrangeaDiagnosticsLog()
                            guard !Task.isCancelled else { return }
                            let fresh = await store.hydrangeaDiagnosticsLog()
                            guard !Task.isCancelled else { return }
                            nodeLog = fresh
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(rows.isEmpty)
                }
                if rows.isEmpty {
                    Text("The node log is empty.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, entry in
                                HydrangeaNodeLogRow(entry: entry)
                            }
                        }
                        .padding(8)
                    }
                    .frame(height: 160)
                    .background(
                        Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.top, 4)
        } label: {
            Text("Node log")
        }
        // Fetches once when the group opens; SwiftUI cancels it if the group closes or the pane
        // goes away first.
        .task(id: nodeLogExpanded) {
            guard nodeLogExpanded else { return }
            let fresh = await store.hydrangeaDiagnosticsLog()
            guard !Task.isCancelled else { return }
            nodeLog = fresh
        }
    }

    // MARK: Kind filter

    /// Multi-select over the kinds; shared by the Flows and Timeline lists.
    private var kindMenu: some View {
        let totals = activity.totalsByKind
        return Menu {
            Button("Show all kinds") { kindFilter = [] }
                .disabled(kindFilter.isEmpty)
            Divider()
            ForEach(HydrangeaNetworkFlowKind.allCases, id: \.self) { kind in
                Toggle(
                    Presentation.kindMenuTitle(kind, total: totals[kind] ?? 0),
                    isOn: kindBinding(kind))
            }
        } label: {
            Label(
                Presentation.kindFilterTitle(kindFilter),
                systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Narrow the list to some kinds of traffic")
    }

    private func kindBinding(_ kind: HydrangeaNetworkFlowKind) -> Binding<Bool> {
        Binding(
            get: { kindFilter.contains(kind) },
            set: { isOn in
                if isOn { kindFilter.insert(kind) } else { kindFilter.remove(kind) }
            })
    }

    // MARK: Polling

    /// One poll round every two seconds while the pane is on screen.
    private func poll() async {
        while !Task.isCancelled {
            await store.refreshNetworkActivityPolls()
            refreshProjection()
            if nodeLogExpanded && mode == .timeline {
                nodeLog = await store.hydrangeaDiagnosticsLog()
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Re-derive what depends on the clock: `now` (relative times, the live window) and the map's
    /// per-link activity. Once per tick — never per frame.
    private func refreshProjection() {
        let stamp = Date()
        now = stamp
        edgeActivity = store.networkActivity.edgeActivity(at: stamp)
    }
}

// MARK: - Rows

/// One flow: what it is (kind, peer, direction), over what (transport), how much (events,
/// bytes), what it last did, and when.
private struct HydrangeaNetworkFlowRow: View {
    let flow: HydrangeaNetworkFlow
    let now: Date
    let live: Bool
    /// Off under a peer header, which already names the peer.
    let showsPeer: Bool

    private typealias Presentation = HydrangeaNetworkActivityPresentation

    var body: some View {
        let key = flow.key
        let failed = flow.state == .failed
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: key.kind.systemImage)
                    .foregroundStyle(HydrangeaFlowStyle.color(for: key.kind))
                    .frame(width: 16)
                if showsPeer {
                    Text(Presentation.peerName(
                        peerID: key.peerID, label: flow.peerLabel, direction: key.direction))
                        .font(.callout)
                        .lineLimit(1)
                    Image(systemName: Presentation.directionGlyph(key.direction))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(key.kind.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(key.kind.label)
                        .font(.callout)
                        .lineLimit(1)
                    Image(systemName: Presentation.directionGlyph(key.direction))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(Presentation.relativeTime(since: flow.lastAt, now: now))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            HStack(spacing: 6) {
                if let transport = key.transport {
                    HydrangeaTransportChip(transport: transport)
                }
                Text(Presentation.flowVolume(eventCount: flow.eventCount, bytes: flow.bytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let marker = Presentation.stateMarker(flow.state) {
                    Text(marker)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(failed ? Color.orange : Color.secondary.opacity(0.7))
                }
                if let detail = flow.lastDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(failed ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, 22)
        }
        .padding(.vertical, 3)
        .opacity(live ? 1 : 0.6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Presentation.flowAccessibilityLabel(flow))
    }
}

/// One timeline event: `HH:mm:ss`, the kind, what happened, and who it was with.
private struct HydrangeaNetworkEventRow: View {
    let event: HydrangeaNetworkActivityEvent

    private typealias Presentation = HydrangeaNetworkActivityPresentation

    private var levelColor: Color {
        switch event.level {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }

    var body: some View {
        let key = event.key
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Presentation.clockTime(event.at))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            Image(systemName: key.kind.systemImage)
                .font(.caption)
                .foregroundStyle(HydrangeaFlowStyle.color(for: key.kind))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.summary)
                    .font(.caption)
                    .foregroundStyle(levelColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(Presentation.peerName(
                        peerID: key.peerID, label: event.peerLabel, direction: key.direction))
                    Image(systemName: Presentation.directionGlyph(key.direction))
                    if let volume = Presentation.eventVolume(items: event.items, bytes: event.bytes) {
                        Text("· \(volume)")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }
}

/// One line of the node's own log: time, which subsystem, what it said.
private struct HydrangeaNodeLogRow: View {
    let entry: HydrangeaDiagnosticsLogEntry

    private typealias Presentation = HydrangeaNetworkActivityPresentation

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Presentation.clockTime(entry.timestamp))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text(Presentation.subsystemLabel(entry.subsystem))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.12), in: Capsule())
                .fixedSize()
            Text(entry.message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
    }
}

/// The transport a flow rides, in the same color the map draws that link.
private struct HydrangeaTransportChip: View {
    let transport: SyncTransportHint

    var body: some View {
        let tint = MeshGraphStyle.transportColor(transport)
        Text(transport.label)
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

/// A horizontal dash for the legend's dashed swatches (the mesh viewer's own `Line` is private).
private struct HydrangeaLegendDash: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

// MARK: - Preferences and modes

/// `@AppStorage` keys for the viewer. The animation is intentionally absent: it is never
/// persisted, so a relaunch cannot start animating on its own.
enum HydrangeaNetworkActivityPreferences {
    static let modeKey = "nucleic.networkActivity.mode"
    static let groupByPeerKey = "nucleic.networkActivity.groupByPeer"
}

/// Which reading of the activity is showing.
enum HydrangeaNetworkActivityMode: String, CaseIterable, Identifiable {
    case map, flows, timeline

    var id: String { rawValue }

    var label: String {
        switch self {
        case .map: "Map"
        case .flows: "Flows"
        case .timeline: "Timeline"
        }
    }
}

/// The timeline's severity filter.
enum HydrangeaNetworkActivityLevelFilter: String, CaseIterable, Identifiable {
    case all, warnings, errors

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .warnings: "Warnings+"
        case .errors: "Errors"
        }
    }

    func includes(_ level: MeshDiagnosticsEvent.Level) -> Bool {
        switch self {
        case .all: true
        case .warnings: level != .info
        case .errors: level == .error
        }
    }
}

// MARK: - Presentation

/// Everything the viewer decides that isn't drawing: how a peer is named, what a status line
/// says, how old something is, which rows a filter keeps and in what order. Pure functions over
/// model values, so the section's rules are unit-testable without a window.
enum HydrangeaNetworkActivityPresentation {
    /// The newest this many timeline events are listed.
    static let timelineLimit = 200
    /// The newest this many node-log entries are listed.
    static let nodeLogLimit = 50
    /// How much of a peer's ID stands in for a label it doesn't have.
    static let idPrefixLength = 8

    // MARK: Naming

    /// What to call the other end of a flow: its label when it has one, else the start of its
    /// ID. A flow with no peer at all is this Mac's own doing — a broadcast when it goes out,
    /// this Mac's side of things when it comes in.
    static func peerName(
        peerID: String?, label: String?, direction: HydrangeaNetworkFlowDirection
    ) -> String {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        guard let peerID else { return direction == .outbound ? "Broadcast" : "This Mac" }
        return String(peerID.prefix(idPrefixLength))
    }

    /// SF Symbol for a direction, seen from this Mac.
    static func directionGlyph(_ direction: HydrangeaNetworkFlowDirection) -> String {
        switch direction {
        case .outbound: "arrow.up.right"
        case .inbound: "arrow.down.left"
        case .both: "arrow.left.arrow.right"
        }
    }

    /// The direction as a word, for VoiceOver.
    static func directionWord(_ direction: HydrangeaNetworkFlowDirection) -> String {
        switch direction {
        case .outbound: "outbound"
        case .inbound: "inbound"
        case .both: "both ways"
        }
    }

    /// "Cast outbound Studio, 12 events" — what a flow row reads as.
    static func flowAccessibilityLabel(_ flow: HydrangeaNetworkFlow) -> String {
        let key = flow.key
        let name = peerName(peerID: key.peerID, label: flow.peerLabel, direction: key.direction)
        let count = flow.eventCount
        return "\(key.kind.label) \(directionWord(key.direction)) \(name), "
            + "\(count) \(count == 1 ? "event" : "events")"
    }

    static func subsystemLabel(_ subsystem: HydrangeaDiagnosticsLogEntry.Subsystem) -> String {
        switch subsystem {
        case .server: "Server"
        case .client: "Client"
        case .durability: "Durability"
        case .garbageCollection: "Garbage collection"
        }
    }

    // MARK: Status

    /// "2 peers linked · 1 live flow · last activity 12s ago". `lastActivity` is nil when
    /// nothing has happened (or nothing is left to show).
    static func statusLine(
        peerCount: Int, liveFlowCount: Int, lastActivity: Date?, now: Date
    ) -> String {
        let peers = "\(peerCount) \(peerCount == 1 ? "peer" : "peers") linked"
        let flows = "\(liveFlowCount) live \(liveFlowCount == 1 ? "flow" : "flows")"
        let last = lastActivity.map { relativeTime(since: $0, now: now) } ?? "none yet"
        return "\(peers) · \(flows) · last activity \(last)"
    }

    /// How many flows count as live in the status line: inside the live window **and** still
    /// `.active`. A flow whose last event was a failure or a disconnect is recent, not live — the
    /// status dot must not glow green for a link that just went down.
    static func liveFlowCount(
        _ flows: [HydrangeaNetworkFlow], now: Date, liveWindow: TimeInterval
    ) -> Int {
        flows.filter { $0.state == .active && isLive($0, now: now, liveWindow: liveWindow) }.count
    }

    /// The word a flow row wears for a state that isn't plain activity; nil for `.active`.
    static func stateMarker(_ state: HydrangeaNetworkFlowState) -> String? {
        switch state {
        case .active: nil
        case .idle: "Idle"
        case .failed: "Failed"
        }
    }

    /// Whether the map's packet animation may run at all: only on the map, and never under
    /// Reduce Motion. The section clears `animating` whenever this turns false, so returning to
    /// the map starts still.
    static func animationAllowed(mode: HydrangeaNetworkActivityMode, reduceMotion: Bool) -> Bool {
        mode == .map && !reduceMotion
    }

    /// Which of the mesh viewer's two non-transport line styles this graph actually has, so the
    /// map legend explains the dashed lines it draws and only those.
    static func mapLineLegend(graph: MeshGraph) -> (reported: Bool, notConnected: Bool) {
        (graph.edges.contains { $0.kind == .reported && $0.online },
         graph.edges.contains { !$0.online })
    }

    /// The note that stands in for an empty viewer, or nil when there is something to show.
    static func emptyNotice(syncRunning: Bool, hasActivity: Bool) -> String? {
        if !syncRunning { return "Hydrangea networking is off, so there is nothing to show." }
        if !hasActivity {
            return "No network activity yet. Flows appear here as this Mac talks to its peers."
        }
        return nil
    }

    /// How long ago, in the coarsest unit that still says something: "just now" under five
    /// seconds (and for a clock that ran backwards), then seconds, minutes, hours.
    static func relativeTime(since date: Date, now: Date) -> String {
        // Clamped before converting: `Int(_:)` traps on NaN and on values out of its range,
        // and a date like `.distantPast` is a legitimate (if silly) input.
        let interval = now.timeIntervalSince(date)
        let seconds = interval.isNaN ? 0 : Int(max(-1, min(interval, 1e9)))
        switch seconds {
        case ..<5: return "just now"
        case ..<60: return "\(seconds)s ago"
        case ..<3600: return "\(seconds / 60)m ago"
        default: return "\(seconds / 3600)h ago"
        }
    }

    /// `HH:mm:ss` on a 24-hour clock, fixed rather than locale-shaped so a column of them lines up.
    static func clockTime(_ date: Date, in timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String {
            let value = value ?? 0
            return value < 10 ? "0\(value)" : "\(value)"
        }
        return "\(two(parts.hour)):\(two(parts.minute)):\(two(parts.second))"
    }

    // MARK: Volumes

    /// A byte count as the system formats file sizes ("2.5 MB"); zero is "0 bytes", not the
    /// formatter's "Zero KB", and a negative count (which shouldn't occur) reads as zero.
    static func byteString(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 bytes" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "×12" and, where the volume is known, "· 3.4 MB".
    static func flowVolume(eventCount: Int, bytes: Int64?) -> String {
        guard let bytes else { return "×\(eventCount)" }
        return "×\(eventCount) · \(byteString(bytes))"
    }

    /// What an event moved, when it moved more than one thing or a known volume: "3 items ·
    /// 1.2 KB". Nil for the plain single-item, unmeasured event.
    static func eventVolume(items: Int, bytes: Int64?) -> String? {
        var parts: [String] = []
        if items > 1 { parts.append("\(items) items") }
        if let bytes { parts.append(byteString(bytes)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Flows

    /// Whether a flow had traffic inside the live window — the model's own rule.
    static func isLive(_ flow: HydrangeaNetworkFlow, now: Date, liveWindow: TimeInterval) -> Bool {
        now.timeIntervalSince(flow.lastAt) < liveWindow
    }

    /// Newest first, then by kind, peer, direction, and transport: the model's order for
    /// `liveFlows`/`recentFlows`, reproduced here because `recentFlows` prunes the observable
    /// model and so must not be called while a view body is being evaluated.
    static func ordered(_ flows: [HydrangeaNetworkFlow]) -> [HydrangeaNetworkFlow] {
        flows.sorted { lhs, rhs in
            if lhs.lastAt != rhs.lastAt { return lhs.lastAt > rhs.lastAt }
            if lhs.key.kind != rhs.key.kind { return lhs.key.kind < rhs.key.kind }
            if lhs.key.peerID != rhs.key.peerID {
                return (lhs.key.peerID ?? "") < (rhs.key.peerID ?? "")
            }
            if lhs.key.direction != rhs.key.direction {
                return lhs.key.direction.rawValue < rhs.key.direction.rawValue
            }
            return (lhs.key.transport?.rawValue ?? "") < (rhs.key.transport?.rawValue ?? "")
        }
    }

    /// The flows a kind filter keeps. An empty filter keeps everything.
    static func filterFlows(
        _ flows: [HydrangeaNetworkFlow], kinds: Set<HydrangeaNetworkFlowKind>
    ) -> [HydrangeaNetworkFlow] {
        kinds.isEmpty ? flows : flows.filter { kinds.contains($0.key.kind) }
    }

    /// The flow list's two sections: what is live, then everything else that is still remembered.
    struct FlowSections: Equatable {
        var live: [HydrangeaNetworkFlow]
        var recent: [HydrangeaNetworkFlow]
    }

    static func flowSections(
        flows: [HydrangeaNetworkFlow], now: Date, liveWindow: TimeInterval,
        kinds: Set<HydrangeaNetworkFlowKind>
    ) -> FlowSections {
        let kept = filterFlows(ordered(flows), kinds: kinds)
        return FlowSections(
            live: kept.filter { isLive($0, now: now, liveWindow: liveWindow) },
            recent: kept.filter { !isLive($0, now: now, liveWindow: liveWindow) })
    }

    /// One peer's flows under a header.
    struct PeerGroup: Identifiable, Equatable {
        let id: String
        let title: String
        let flows: [HydrangeaNetworkFlow]
    }

    /// Flows gathered under their peer, in the order the peers first appear in `flows` (so a
    /// newest-first input gives the most recently active peer first) and each peer's flows in
    /// their input order. Flows with no peer form their own groups — "Broadcast" for what this
    /// Mac sends to everyone, "This Mac" for the rest — rather than being lumped in with a peer.
    static func groupByPeer(_ flows: [HydrangeaNetworkFlow]) -> [PeerGroup] {
        var order: [String] = []
        var members: [String: [HydrangeaNetworkFlow]] = [:]
        for flow in flows {
            let id = groupID(for: flow.key)
            if members[id] == nil { order.append(id) }
            members[id, default: []].append(flow)
        }
        return order.map { id in
            let group = members[id] ?? []
            let first = group[0].key
            // The newest flow that carries a label names the peer; the labels can differ across
            // a peer's flows (a rename mid-session), and the freshest wins.
            let label = group.lazy.compactMap(\.peerLabel).first
            return PeerGroup(
                id: id,
                title: peerName(peerID: first.peerID, label: label, direction: first.direction),
                flows: group)
        }
    }

    private static func groupID(for key: HydrangeaNetworkFlowKey) -> String {
        if let peerID = key.peerID { return "peer:\(peerID)" }
        return key.direction == .outbound ? "broadcast" : "local"
    }

    // MARK: Timeline

    /// The events a kind filter and a level filter keep, newest first, at most `limit` of them.
    /// `timeline` is oldest first; the limit applies after filtering, so narrowing to a rare
    /// kind still reaches back past a wall of unrelated events.
    static func timelineRows(
        _ timeline: [HydrangeaNetworkActivityEvent], kinds: Set<HydrangeaNetworkFlowKind>,
        level: HydrangeaNetworkActivityLevelFilter, limit: Int
    ) -> [HydrangeaNetworkActivityEvent] {
        let kept = timeline.filter {
            (kinds.isEmpty || kinds.contains($0.key.kind)) && level.includes($0.level)
        }
        return Array(kept.suffix(max(0, limit)).reversed())
    }

    /// The node log's last `limit` entries, newest first (the log itself is oldest first).
    static func nodeLogRows(
        _ entries: [HydrangeaDiagnosticsLogEntry], limit: Int
    ) -> [HydrangeaDiagnosticsLogEntry] {
        Array(entries.suffix(max(0, limit)).reversed())
    }

    // MARK: Kind filter and legend

    /// The filter menu's button: "All kinds", the kind's name for one, "3 kinds" for several.
    static func kindFilterTitle(_ kinds: Set<HydrangeaNetworkFlowKind>) -> String {
        switch kinds.count {
        case 0: "All kinds"
        case 1: kinds.first?.label ?? "All kinds"
        default: "\(kinds.count) kinds"
        }
    }

    /// One menu entry: the kind, with how many events it has had when it has had any.
    static func kindMenuTitle(_ kind: HydrangeaNetworkFlowKind, total: Int) -> String {
        total > 0 ? "\(kind.label) (\(total))" : kind.label
    }

    /// The kinds the map's legend explains: each kind dominant on some link that is moving,
    /// once, in the kinds' own order — so the legend doesn't reshuffle from tick to tick.
    static func legendKinds(
        activity: [HydrangeaNetworkEdgeActivity]
    ) -> [HydrangeaNetworkFlowKind] {
        Set(activity.filter { $0.intensity > 0 }.map(\.dominantKind)).sorted()
    }
}
