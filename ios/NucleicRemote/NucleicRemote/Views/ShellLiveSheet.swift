import SwiftUI
import NucleicLiveViews
import HydrangeaProtocol

/// The chat's hydrashell rows, live from its Mac — the phone's copy of the Mac's Hydrashell
/// Viewer panel (docs/REMOTE_LIVE_VIEWS.md §10). Newest first; tapping a row shows its output,
/// fetching the part past the inline head on demand.
///
/// The view is open only while the sheet is up *and* the app is active: backgrounding cancels
/// the task, which closes it, and coming back reopens with the resume point.
struct ShellLiveSheet: View {
    let sessionID: SessionID
    @State private var model: ShellLiveModel
    @State private var filter: Filter = .all
    @State private var expanded: Set<UInt64> = []
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    init(sessionID: SessionID, opener: @escaping LiveViewOpener) {
        self.sessionID = sessionID
        _model = State(initialValue: ShellLiveModel(sessionID: sessionID, opener: opener))
    }

    /// The filter menu's groups, matching the Mac panel's.
    enum Filter: String, CaseIterable, Identifiable {
        case all, dataFlow, shell, problems
        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: "All"
            case .dataFlow: "Data flow"
            case .shell: "Shell activity"
            case .problems: "Problems"
            }
        }

        func admits(_ kind: String) -> Bool {
            switch self {
            case .all: true
            case .dataFlow: ["exec", "pipe", "redirect", "cmdsub"].contains(kind)
            case .shell: ["cd", "export"].contains(kind)
            case .problems: ["fallback", "dropped", "policy"].contains(kind)
            }
        }
    }

    private var rows: [ShellViewRow] {
        model.timeline.visibleRows.reversed().filter { filter.admits($0.kind) }
    }

    var body: some View {
        NavigationStack {
            List {
                if model.status != .live {
                    Section { banner }
                }
                if model.timeline.skipped > 0 {
                    Section {
                        Label(
                            "\(model.timeline.skipped) rows skipped while streaming",
                            systemImage: "forward")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(rows) { row in
                        ShellRowView(
                            row: row, timeline: model.timeline,
                            expanded: expanded.contains(row.seq),
                            loading: model.loading.contains(row.seq))
                            .contentShape(Rectangle())
                            .onTapGesture { toggle(row) }
                    }
                } footer: {
                    if model.timeline.total > 0 {
                        Text("\(model.timeline.total) events this session")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if rows.isEmpty, model.status == .live {
                    ContentUnavailableView(
                        "No shell activity", systemImage: "terminal",
                        description: Text("Commands the agent runs appear here as they happen."))
                }
            }
            .navigationTitle("Shell")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Show", selection: $filter) {
                            ForEach(Filter.allCases) { Text($0.label).tag($0) }
                        }
                        Divider()
                        Button("Clear", systemImage: "trash") {
                            model.clear()
                            expanded = []
                        }
                    } label: {
                        Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .primaryPinned) { PanelDoneButton() }
                    .primaryActionPriority()
            }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await model.run()
        }
    }

    @ViewBuilder
    private var banner: some View {
        switch model.status {
        case .live:
            EmptyView()
        case .connecting:
            Label("Connecting to the Mac…", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption).foregroundStyle(.secondary)
        case .reconnecting:
            Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption).foregroundStyle(.secondary)
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(Palette.attention)
        }
    }

    private func toggle(_ row: ShellViewRow) {
        if expanded.remove(row.seq) == nil {
            expanded.insert(row.seq)
            model.loadPayload(of: row.seq)
        }
    }
}

/// One row: what ran, where, how it ended; expanded, the output it produced.
private struct ShellRowView: View {
    let row: ShellViewRow
    let timeline: ShellViewTimeline
    let expanded: Bool
    let loading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .frame(width: 18)
                Text(row.summary)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(expanded ? nil : 2)
                Spacer(minLength: 0)
                if row.isRunning {
                    ProgressView().controlSize(.mini)
                } else if case .command(_, _, let exitCode, _, _) = row.details, exitCode != 0 {
                    Text("\(exitCode)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Palette.danger)
                }
            }
            HStack(spacing: 6) {
                if let environment = timeline.environment(of: row) {
                    Text(environment.label)
                }
                if let detail = row.detail, !detail.isEmpty {
                    Text(detail).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(Date(timeIntervalSince1970: Double(row.atMs) / 1000), style: .time)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.leading, 26)
            if expanded { output }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var output: some View {
        if let preview = row.previewHead, !preview.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ScrollView(.horizontal) {
                    Text(preview)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if loading {
                    ProgressView().controlSize(.small)
                } else if row.previewMore || row.truncated {
                    Text(row.bytes.map { "Output truncated · \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)) total" } ?? "Output truncated")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .padding(.leading, 26)
        } else if loading {
            ProgressView().controlSize(.small).padding(.leading, 26)
        }
    }

    private var symbol: String {
        switch row.kind {
        case "exec": "chevron.right"
        case "cd": "folder"
        case "export": "character.textbox"
        case "redirect": "arrow.right.doc.on.clipboard"
        case "cmdsub": "curlybraces"
        case "pipe": "arrow.triangle.branch"
        case "fallback": "questionmark.diamond"
        case "dropped": "exclamationmark.triangle"
        case "policy": "hand.raised"
        default: "circle"
        }
    }

    private var tint: Color {
        switch row.kind {
        case "fallback", "dropped": Palette.attention
        case "policy": Palette.danger
        default: Palette.accent
        }
    }
}
