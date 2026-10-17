import HydrangeaProtocol
import NucleicCore
import SwiftUI

/// Which half of the Hydrashell Viewer is showing. `events` is the viewer as it always was;
/// `trace` is the step-grouped timeline of the same session (docs: HYDRANGEA_TRACE_C3_PLAN.md §4.2).
/// Not persisted: the panel kind (`nashViewer`) and every saved layout are unchanged, and the viewer
/// opens on `events`.
enum ShellViewerMode: String, CaseIterable, Identifiable {
    case events = "Events"
    case trace = "Trace"
    var id: String { rawValue }
}

/// The two-way switch above the viewer's controls.
struct ShellViewerModePicker: View {
    @Binding var mode: ShellViewerMode

    var body: some View {
        HStack {
            Picker("View", selection: $mode) {
                ForEach(ShellViewerMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}

/// A session's trace as a timeline: turns, each a spine of steps with the events charged to it,
/// the bands between them, gaps drawn as gaps, and coverage and completeness at the top.
///
/// Everything it draws comes from ``TraceTimeline`` (NucleicCore); the controller loads it and
/// merges the live tail with the history by cursor. The trace is off unless the
/// `hydrangeaTraceEnabled` default is set, and the view says so rather than showing an empty list.
struct TraceTimelineView: View {
    let session: Session?
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    @State private var controller = TraceTimelineController()
    @State private var follow = true
    /// Step id → expanded, for the steps the user toggled; the rest use ``TraceTimelineView/defaultExpanded``.
    @State private var stepOverrides: [String: Bool] = [:]

    var body: some View {
        content
            .task(id: session?.id) {
                stepOverrides.removeAll()
                controller.legacyRows = { [store, sessionID = session?.id] in
                    guard let sessionID else { return [] }
                    return TraceLegacyRow.rows(
                        from: store.hydrashellFeed(for: sessionID).events(for: sessionID))
                }
                await controller.run(sessionID: session?.id, source: store.traceViewerSource)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.state.availability {
        case .noSession:
            TraceEmptyState(
                symbol: "list.bullet.indent", title: "No chat open",
                message: "Open a chat to see what it did, step by step.")
        case .loading:
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading the trace…").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .traceDisabled:
            disabledState
        case .nodeUnavailable:
            TraceEmptyState(
                symbol: "bolt.slash", title: "The node is not running",
                message: "The trace is read from the Hydrangea node, which has not started on this Mac.")
        case .keyMissing:
            TraceEmptyState(
                symbol: "key.slash", title: "This Mac cannot read the trace",
                message: """
                    This Mac holds the session's trace but not the project key that decrypts it. \
                    Pair with a Mac that has the key, or open the project there.
                    """)
        case .failed(let message):
            TraceEmptyState(
                symbol: "exclamationmark.triangle", title: "The trace could not be read",
                message: message)
        case .ready:
            ready
        }
    }

    // MARK: - Off

    private var disabledState: some View {
        let command = TraceViewerText.enableInstructions(bundleIdentifier: Bundle.main.bundleIdentifier)
        return VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg").font(.largeTitle).foregroundStyle(.tertiary)
            Text("The session trace is off").font(.callout).foregroundStyle(.secondary)
            Text("""
                It records what each step of a chat did — commands, file writes, network connects, \
                credential reads — and is off by default while it is in development. To turn it on \
                for this build, set the \(TraceViewerText.enableDefaultKey) default and relaunch:
                """)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300)
            HStack(spacing: 6) {
                Text(command)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                Button { Clipboard.copy(command) } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 10))
                }
                .buttonStyle(.borderless)
                .help("Copy the command")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(AppTheme.surface, in: .rect(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.hairline, lineWidth: 1))
            Text("Developer builds only. The Events view keeps working either way.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Ready

    private var ready: some View {
        let timeline = controller.timeline
        return VStack(spacing: 0) {
            TraceHeaderView(header: timeline.header)
            controls(timeline)
            Divider()
            if timeline.isEmpty {
                emptyTimeline(timeline)
            } else {
                list(timeline)
            }
        }
    }

    private func emptyTimeline(_ timeline: TraceTimeline) -> some View {
        Group {
            if controller.state.filter.isActive && timeline.hiddenByFilter > 0 {
                VStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.largeTitle).foregroundStyle(.tertiary)
                    Text("Nothing matches this filter").font(.callout).foregroundStyle(.secondary)
                    Text("\(timeline.hiddenByFilter) row\(timeline.hiddenByFilter == 1 ? "" : "s") hidden")
                        .font(.caption).foregroundStyle(.tertiary)
                    Button("Clear Filters") { controller.filter = TraceViewerFilter() }
                        .buttonStyle(.link).font(.caption)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TraceEmptyState(
                    symbol: "list.bullet.indent", title: "Nothing recorded for this chat yet",
                    message: """
                        The trace is on. Steps, commands, writes and connects appear here as the \
                        agent works.
                        """)
            }
        }
    }

    // MARK: - Controls

    private func controls(_ timeline: TraceTimeline) -> some View {
        HStack(spacing: 6) {
            kindMenu
            environmentMenu(timeline.header)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").font(.system(size: 9)).foregroundStyle(.tertiary)
                TextField("Search", text: filterBinding(\.text))
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !controller.state.filter.text.isEmpty {
                    Button { controller.filter.text = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 9))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(AppTheme.surface, in: .rect(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.hairline, lineWidth: 1))
            Toggle(isOn: filterBinding(\.refusalsOnly)) {
                Image(systemName: "hand.raised").font(.system(size: 10))
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .foregroundStyle(
                controller.state.filter.refusalsOnly
                    ? AnyShapeStyle(palette.accent) : AnyShapeStyle(.secondary))
            .help("Only refusals: events the gate denied or would have denied")
            Button { follow.toggle() } label: {
                Image(systemName: follow ? "pause.circle" : "play.circle").font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(follow ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.accent))
            .help(follow ? "Pause auto-scroll" : "Follow new events")
            Button { Task { await controller.reload() } } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 10))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Reload the trace")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private func filterBinding<Value>(
        _ keyPath: WritableKeyPath<TraceViewerFilter, Value>
    ) -> Binding<Value> {
        Binding(
            get: { controller.state.filter[keyPath: keyPath] },
            set: { controller.filter[keyPath: keyPath] = $0 })
    }

    private var kindMenu: some View {
        let hidden = controller.state.filter.hiddenKinds
        let shown = TraceEventKind.allCases.filter { !hidden.contains($0) }.count
        return Menu {
            Button("All kinds") { controller.filter.hiddenKinds = [] }
            Divider()
            ForEach(TraceEventKind.allCases, id: \.self) { kind in
                Toggle(kind.label, isOn: Binding(
                    get: { !controller.state.filter.hiddenKinds.contains(kind) },
                    set: { visible in
                        if visible {
                            controller.filter.hiddenKinds.remove(kind)
                        } else {
                            controller.filter.hiddenKinds.insert(kind)
                        }
                    }))
            }
        } label: {
            menuLabel(
                shown == TraceEventKind.allCases.count ? "All kinds" : "\(shown) kinds",
                systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose which kinds of event to show")
    }

    @ViewBuilder
    private func environmentMenu(_ header: TraceHeader) -> some View {
        if header.coverage.count > 1 {
            let selected = controller.state.filter.environmentID
            Menu {
                Button("All environments") { controller.filter.environmentID = nil }
                Divider()
                ForEach(header.coverage) { row in
                    Button(row.environment) { controller.filter.environmentID = row.environmentID }
                }
            } label: {
                menuLabel(selected ?? "All", systemImage: "square.stack.3d.up")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Only events one environment observed")
        }
    }

    private func menuLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage).font(.system(size: 9))
            Text(title).font(.caption).lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    // MARK: - List

    private static let endID = "trace-end"

    private func list(_ timeline: TraceTimeline) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if timeline.olderNotLoaded { olderButton }
                    if !timeline.header.legacyImportComplete { legacyBanner }
                    if !timeline.legacyRows.isEmpty { legacySection(timeline.legacyRows) }
                    if let imported = timeline.imported { bandView(imported) }
                    ForEach(timeline.turns) { turn in
                        Text(turn.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                            .padding(.horizontal, 4)
                        if turn.items.isEmpty {
                            // A turn whose only records are the agent's own markers: it has started,
                            // nothing has run in it yet.
                            Text("No steps recorded yet")
                                .font(.caption2).foregroundStyle(.tertiary)
                                .padding(.horizontal, 4)
                        }
                        ForEach(turn.items) { item in
                            switch item {
                            case .band(let band): bandView(band)
                            case .step(let step): stepView(step)
                            }
                        }
                    }
                    if let outside = timeline.outside { bandView(outside) }
                    Color.clear.frame(height: 1).id(Self.endID)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: timeline.rowCount) {
                guard follow else { return }
                proxy.scrollTo(Self.endID, anchor: .bottom)
            }
        }
    }

    private var olderButton: some View {
        HStack {
            Spacer()
            Button {
                Task { await controller.loadOlder() }
            } label: {
                if controller.state.isLoadingOlder {
                    ProgressView().controlSize(.mini)
                } else {
                    Label("Load older events", systemImage: "arrow.up.to.line")
                }
            }
            .buttonStyle(.link)
            .font(.caption)
            .disabled(controller.state.isLoadingOlder)
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var legacyBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 10))
            Text("""
                Earlier shell history is still being imported into the trace. Until it is, those rows \
                come from the Shell Viewer's own log, without step or coverage information.
                """)
                .font(.caption2)
        }
        .foregroundStyle(.secondary)
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: .rect(cornerRadius: 5))
    }

    private func legacySection(_ rows: [TraceLegacyRow]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("From the shell log (not yet in the trace)")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 6).padding(.horizontal, 4)
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TraceTimeText(atMs: row.atMs)
                    TraceKindTag(text: row.badge)
                    Text(row.text)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
            }
        }
    }

    private func bandView(_ band: TraceBand) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(band.title)
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.top, 4).padding(.horizontal, 4)
            ForEach(band.rows) { TraceEventRowView(row: $0) }
        }
    }

    private func stepView(_ step: TraceStepRow) -> some View {
        let expanded = stepOverrides[step.id] ?? Self.defaultExpanded(step)
        return VStack(alignment: .leading, spacing: 1) {
            TraceStepHeader(step: step, expanded: expanded) {
                stepOverrides[step.id] = !expanded
            }
            if expanded {
                ForEach(step.rows) { TraceEventRowView(row: $0).padding(.leading, 14) }
                if step.unloadedEvents > 0 {
                    Text("\(step.unloadedEvents) more in older history")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .padding(.leading, 18).padding(.vertical, 2)
                }
                if step.hiddenByFilter > 0 {
                    Text("\(step.hiddenByFilter) hidden by the filter")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .padding(.leading, 18).padding(.vertical, 2)
                }
            }
        }
    }

    /// Open steps and steps with something worth reading start expanded; the rest stay one line.
    static func defaultExpanded(_ step: TraceStepRow) -> Bool {
        step.isOpen || step.flags.refusal || step.flags.gap || step.flags.outsideWorktreeWrite
            || step.flags.credentialRead || step.toolFailed
    }
}
