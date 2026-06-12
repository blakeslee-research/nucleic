import SwiftUI
import AppKit
import NucleicCore

/// Transcript + approval bar + integrate/discard controls for the open session
/// (UX_MACOS "Session detail").
struct SessionDetailView: View {
    @Environment(AppStore.self) private var store
    @State private var integrating = false
    @State private var draft = ""
    @State private var renaming = false
    @State private var renameDraft = ""
    @State private var summaryExpanded = false
    @State private var summaryHeight: CGFloat = 0

    private var session: Session? { store.openSession }

    // Effective concrete values (never shows "Default"): the session's override, or
    // the app default. Selecting a value sets a concrete override.
    private var effectiveModel: String { session?.model ?? store.defaultModel ?? ModelCatalog.fallbackModel }
    private var effectiveEffort: String { session?.effort ?? store.defaultEffort ?? ModelCatalog.fallbackEffort }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
            if let approval = store.openApprovals.first {
                Divider()
                ApprovalBar(request: approval)
            }
            Divider()
            composer
        }
        .onChange(of: session?.status) { _, newStatus in
            if newStatus == .awaitingInput { withAnimation { summaryExpanded = true } }
        }
        .onChange(of: store.openSessionID) { _, _ in summaryExpanded = false }
        .toolbar {
            ToolbarItemGroup {
                if isBusy {
                    Button { Task { await store.interruptOpenSession() } } label: {
                        Label("Stop", systemImage: "stop.circle")
                    }
                    .help("Interrupt the running turn")
                }
                Button { Task { await store.refreshOpenStatus() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Menu {
                    Section("Merge into \(targetBranch)") {
                        Button("Squash & merge") { Task { await integrate(.squash) } }
                        Button("Merge commit") { Task { await integrate(.merge) } }
                        Button("Rebase & fast-forward") { Task { await integrate(.rebase) } }
                    }
                    Section {
                        Button("Open in Terminal", systemImage: "terminal") { openInTerminal() }
                        Button("Reveal in Finder", systemImage: "folder") { revealInFinder() }
                    }
                    Section {
                        Button("Copy Branch Name", systemImage: "arrow.triangle.branch") {
                            copyToClipboard(session?.branch)
                        }
                        Button("Copy Worktree Path", systemImage: "doc.on.doc") {
                            copyToClipboard(session?.worktreePath)
                        }
                    }
                } label: {
                    Label("Git", systemImage: "arrow.triangle.branch")
                }
                .labelStyle(.titleAndIcon)
                .disabled(integrating)
                .help("Merge, or open this chat's worktree for any git command")
                Button { Task { await exportSession() } } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export the full chat (with backend/debug info) to a file")
                Button(role: .destructive) { Task { await store.discardOpenSession() } } label: {
                    Label("Discard", systemImage: "trash")
                }
            }
        }
        .alert("Rename chat", isPresented: $renaming) {
            TextField("Name", text: $renameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { Task { await store.renameOpenSession(to: renameDraft) } }
        }
    }

    private var defaultModel: String { store.defaultModel ?? ModelCatalog.fallbackModel }
    private var defaultEffort: String { store.defaultEffort ?? ModelCatalog.fallbackEffort }

    /// Menu item: checkmark on the selected value, a "house" on the app default.
    @ViewBuilder
    private func choiceLabel(_ value: String, selected: String, isDefault: Bool) -> some View {
        if value == selected {
            Label(value, systemImage: "checkmark")
        } else if isDefault {
            Label("\(value)  (default)", systemImage: "house")
        } else {
            Text(value)
        }
    }

    private var modelMenu: some View {
        Menu {
            ForEach(ModelCatalog.models, id: \.self) { sku in
                Button { Task { await store.setOpenSessionModel(sku) } } label: {
                    choiceLabel(sku, selected: effectiveModel, isDefault: sku == defaultModel)
                }
            }
        } label: {
            Text("Model: \(effectiveModel)")
        }
        .menuStyle(.button)
        .fixedSize()
        .help("Model for the next turn")
    }

    private var effortMenu: some View {
        Menu {
            ForEach(ModelCatalog.efforts, id: \.self) { level in
                Button { Task { await store.setOpenSessionEffort(level) } } label: {
                    choiceLabel(level, selected: effectiveEffort, isDefault: level == defaultEffort)
                }
            }
        } label: {
            Text("Effort: \(effectiveEffort)")
        }
        .menuStyle(.button)
        .fixedSize()
        .help("Reasoning effort for the next turn")
    }

    private var autoToggle: some View {
        let on = session?.auto ?? false
        return Button {
            Task { await store.setOpenSessionAuto(!on) }
        } label: {
            Label("Auto", systemImage: on ? "bolt.fill" : "bolt.slash")
                .foregroundStyle(on ? Color.orange : Color.secondary)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .help(on
            ? "Auto-approve mode on: Claude auto-approves safe actions; destructive ones still ask."
            : "Manual approvals: every gated tool asks first.")
    }

    private var targetBranch: String {
        guard let projectID = session?.projectID, let project = store.project(projectID) else { return "main" }
        return project.defaultBranch.value
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session?.title ?? "Session").font(.headline)
                if let s = session {
                    HStack(spacing: 6) {
                        Circle().fill(s.status.color).frame(width: 7, height: 7)
                        Text(s.status.label).font(.caption).foregroundStyle(.secondary)
                        if let diff = s.diffStat, diff.filesChanged > 0 {
                            Text("· \(diff.filesChanged) files +\(diff.added) −\(diff.removed)")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
            Button {
                renameDraft = session?.title ?? ""
                renaming = true
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.plain).help("Rename chat")
        }
        .padding(12)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(store.openTranscript, id: \.seq) { event in
                        TranscriptRow(event: event).id(event.seq)
                    }
                }
                .padding(12)
                // Reserve room so the first message clears the floating summary card
                // instead of being covered by it.
                .padding(.top, summaryHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: store.openTranscript.count) { _, _ in
                if let last = store.openTranscript.last {
                    withAnimation { proxy.scrollTo(last.seq, anchor: .bottom) }
                }
            }
        }
        // The summary floats in the top-right corner (no full-width band beside it);
        // its height feeds back as transcript top padding so nothing overlaps.
        .overlay(alignment: .topTrailing) {
            ConversationSummaryCard(
                text: store.openSummary,
                summarizing: store.summarizing,
                isExpanded: $summaryExpanded,
                onRefresh: { store.regenerateOpenSummary() })
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: SummaryHeightKey.self, value: geo.size.height)
                })
        }
        .onPreferenceChange(SummaryHeightKey.self) { summaryHeight = $0 }
    }

    private var isBusy: Bool {
        guard let status = session?.status else { return false }
        return status == .running || status == .awaitingApproval || status == .provisioning
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                modelMenu
                effortMenu
                autoToggle
                Spacer()
            }
            .font(.callout)
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message the agent…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .padding(8)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                    .onSubmit(send)
                    .disabled(session?.status.isTerminal ?? true)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
            }
        }
        .padding(10)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isBusy else { return }
        draft = ""
        Task { await store.sendToOpenSession(text) }
    }

    private func integrate(_ strategy: IntegrationStrategy) async {
        integrating = true
        defer { integrating = false }
        _ = await store.integrateOpenSession(strategy: strategy)
    }

    private func openInTerminal() {
        guard let path = session?.worktreePath else { return }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: path)], withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration())
    }

    private func revealInFinder() {
        guard let path = session?.worktreePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func copyToClipboard(_ string: String?) {
        guard let string, !string.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func exportSession() async {
        guard let export = await store.exportOpenSession() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = export.filename
        panel.canCreateDirectories = true
        panel.title = "Export Chat"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try export.contents.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            store.lastError = "Export failed: \(error)"
        }
    }
}

/// Reports the floating summary card's height up to the transcript so it can pad
/// its content down by exactly that much.
private struct SummaryHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ApprovalBar: View {
    @Environment(AppStore.self) private var store
    let request: ApprovalRequest

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill").foregroundStyle(.orange).font(.title2)
            VStack(alignment: .leading, spacing: 1) {
                Text(request.title).font(.subheadline).bold()
                Text("\(request.toolName) · \(request.risk.rawValue)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Deny") { respond(.deny(reason: "Denied from Nucleic")) }
            Button("Allow Always") { respond(.allowAlways(.toolName)) }
            Button("Allow") { respond(.allow()) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(.orange.opacity(0.08))
    }

    private func respond(_ decision: Decision) {
        let id = request.id
        Task { await store.respondToOpenApproval(id, decision) }
    }
}
