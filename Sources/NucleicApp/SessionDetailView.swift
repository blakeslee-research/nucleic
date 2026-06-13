import SwiftUI
import AppKit
import NucleicCore

/// Transcript + approval bar + integrate/discard controls for the open session
/// (UX_MACOS "Session detail").
struct SessionDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @State private var integrating = false
    @State private var draft = ""
    @State private var renaming = false
    @State private var renameDraft = ""
    @State private var summaryExpanded = false

    /// Width reserved for the send button, so the bottom controls row can be
    /// inset to line up with the text field's trailing edge.
    private let sendButtonWidth: CGFloat = 24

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
    private func choiceLabel(_ display: String, isSelected: Bool, isDefault: Bool) -> some View {
        if isSelected {
            Label(display, systemImage: "checkmark")
        } else if isDefault {
            Label("\(display)  (default)", systemImage: "house")
        } else {
            Text(display)
        }
    }

    private var modelMenu: some View {
        Menu {
            ForEach(ModelCatalog.models, id: \.self) { sku in
                Button { Task { await store.setOpenSessionModel(sku) } } label: {
                    choiceLabel(ModelCatalog.displayName(sku),
                                isSelected: sku == effectiveModel, isDefault: sku == defaultModel)
                }
            }
        } label: {
            Text("Model: \(ModelCatalog.displayName(effectiveModel))")
        }
        .menuStyle(.button)
        .fixedSize()
        .help("Model for the next turn")
    }

    private var effortMenu: some View {
        Menu {
            ForEach(ModelCatalog.efforts, id: \.self) { level in
                Button { Task { await store.setOpenSessionEffort(level) } } label: {
                    choiceLabel(level, isSelected: level == effectiveEffort, isDefault: level == defaultEffort)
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
                .foregroundStyle(on ? palette.accent : Color.secondary)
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
                        Circle().fill(palette.status(s.status, disposition: s.lastTurnDisposition))
                            .frame(width: 7, height: 7)
                        Text(s.status.label(disposition: s.lastTurnDisposition))
                            .font(.caption).foregroundStyle(.secondary)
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

    private func summaryCardView() -> some View {
        ConversationSummaryCard(
            text: store.openSummary,
            summarizing: store.summarizing,
            completed: store.openSession?.lastTurnDisposition == .completed,
            isExpanded: $summaryExpanded,
            onRefresh: { store.regenerateOpenSummary() })
    }

    /// The live, coalesced transcript: streaming deltas merged into single rows so
    /// thoughts, tool calls, and assistant text show as they're produced.
    private var displayItems: [TranscriptItem] { TranscriptProjection.items(store.openTranscript) }

    /// True once the agent's first turn has completed. The summary card stays hidden
    /// until then — before the first response there's nothing to summarize (and the
    /// summary itself is only generated on turn completion).
    private var hasResponse: Bool {
        store.openTranscript.contains { event in
            switch event.kind {
            case .turnCompleted, .runFinished: return true
            default: return false
            }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    // An invisible twin of the floating summary card: it occupies the
                    // card's exact height at the top so the first message is pushed
                    // down below the (pinned, right-aligned) visible card rather than
                    // being covered by it. Same binding ⇒ identical height.
                    if hasResponse {
                        summaryCardView()
                            .hidden()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    ForEach(displayItems) { item in
                        TranscriptRow(item: item).id(item.id)
                    }
                    if isBusy {
                        WorkingIndicator(text: progressText).id(Self.workingID)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
            .onChange(of: store.openTranscript.count) { _, _ in scrollToEnd(proxy) }
            .onChange(of: isBusy) { _, busy in if busy { scrollToEnd(proxy) } }
        }
        // The visible summary floats in the top-right corner over the transcript;
        // the hidden twin above reserves the space it needs.
        .overlay(alignment: .topTrailing) {
            if hasResponse {
                summaryCardView()
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
            }
        }
    }

    private static let workingID = "nucleic.working-indicator"

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        withAnimation {
            if isBusy {
                proxy.scrollTo(Self.workingID, anchor: .bottom)
            } else if let last = displayItems.last {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    /// A live, human label for what the agent is doing right now, derived from the
    /// most recent transcript event.
    private var progressText: String {
        for event in store.openTranscript.reversed() {
            switch event.kind {
            case .toolCallStarted(let call), .toolCallCompleted(let call):
                return "Running \(call.name)…"
            case .thinking:
                return "Thinking…"
            case .assistantText(let chunk) where chunk.isPartial:
                return "Writing…"
            case .userText:
                return "Working…"
            default:
                continue
            }
        }
        return "Working…"
    }

    private var isBusy: Bool {
        guard let status = session?.status else { return false }
        return status == .running || status == .awaitingApproval || status == .provisioning
    }

    /// Read-only branch/worktree label, pinned to the upper-right of the composer —
    /// mirroring where the project/git controls sit on the home chat bar.
    private var branchLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
            Text(session?.branch ?? "—")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .help(session?.worktreePath.map { "Worktree: \($0)" } ?? "Branch for this chat")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                branchLabel
                Spacer()
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message the agent…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .padding(8)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                    .onSubmit(send)
                    .disabled(session?.status.isTerminal ?? true)
                Button(action: send) {
                    Image(systemName: "paperplane.fill").font(.title2)
                }
                .buttonStyle(.plain)
                .frame(width: sendButtonWidth)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
            }
            HStack(spacing: 8) {
                autoToggle
                Spacer()
                modelMenu
                effortMenu
            }
            .font(.callout)
            .padding(.trailing, sendButtonWidth + 8)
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

/// A live "the agent is working" row shown at the foot of the transcript while a
/// turn is in flight, so a sent message visibly has somewhere to land.
struct WorkingIndicator: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .transition(.opacity)
    }
}

struct ApprovalBar: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    let request: ApprovalRequest

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill").foregroundStyle(palette.attention).font(.title2)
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
        .background(palette.attention.opacity(0.08))
    }

    private func respond(_ decision: Decision) {
        let id = request.id
        Task { await store.respondToOpenApproval(id, decision) }
    }
}
