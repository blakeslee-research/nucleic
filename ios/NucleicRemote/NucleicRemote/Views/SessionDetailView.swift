import SwiftUI
import NucleicProtocol

/// One session: a segmented Transcript/Diff read view over a status-driven action area
/// (UX_IOS §4). Subscribes on appear, unsubscribes on disappear.
struct SessionDetailView: View {
    @EnvironmentObject var store: RemoteStore
    let sessionID: SessionID
    @State private var tab = 0
    @State private var draft = ""
    @State private var showRename = false
    @State private var renameDraft = ""
    @State private var showIntegrate = false

    private var summary: WireSessionSummary? {
        store.sessions.first { $0.sessionID == sessionID }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Transcript").tag(0)
                Text("Diff").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, 8)

            Divider()

            if tab == 0 {
                TranscriptList(events: store.openEvents)
            } else {
                DiffSummaryView(diffStat: summary?.diffStat)
            }

            actionArea
        }
        .navigationTitle(summary?.title ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let summary, store.canControl {
                ToolbarItem(placement: .topBarTrailing) { sessionMenu(summary) }
            }
        }
        .alert("Rename chat", isPresented: $showRename) {
            TextField("Title", text: $renameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { store.renameSession(sessionID, to: renameDraft) }
        }
        .confirmationDialog("Integrate this branch", isPresented: $showIntegrate, titleVisibility: .visible) {
            Button("Merge") { store.integrate(sessionID, .merge) }
            Button("Squash & merge") { store.integrate(sessionID, .squash) }
            Button("Rebase") { store.integrate(sessionID, .rebase) }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear { store.open(sessionID) }
        .onDisappear { store.closeOpen() }
    }

    @ViewBuilder
    private func sessionMenu(_ summary: WireSessionSummary) -> some View {
        Menu {
            Button { renameDraft = summary.title; showRename = true } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button { store.setFavorite(sessionID, !summary.favorite) } label: {
                Label(summary.favorite ? "Unfavorite" : "Favorite",
                      systemImage: summary.favorite ? "star.slash" : "star")
            }
            if summary.status == .running {
                Button { store.interrupt(sessionID) } label: { Label("Interrupt", systemImage: "stop.circle") }
            }
            Section {
                Button { showIntegrate = true } label: { Label("Integrate…", systemImage: "arrow.triangle.merge") }
                Button { store.setArchived(sessionID, !summary.archived) } label: {
                    Label(summary.archived ? "Unarchive" : "Archive",
                          systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox")
                }
            }
            Button(role: .destructive) { store.deleteSession(sessionID) } label: {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var actionArea: some View {
        Divider()
        if let approval = store.openApprovals.first {
            ApprovalCardView(approval: approval)
                .padding()
        } else if let status = summary?.status {
            let running = status == .running
            let canCompose = running || status == .awaitingInput || status.isTerminal
            VStack(spacing: 8) {
                // A follow-up submitted mid-turn, held by the host to send when the current
                // turn finishes.
                if let queued = summary?.queuedMessage, !queued.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "clock").foregroundStyle(.secondary)
                        Text(queued).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if running {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Agent is working…").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if canCompose {
                    HStack(spacing: 8) {
                        TextField(running ? "Queue a follow-up…" : "Send a follow-up…",
                                  text: $draft, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...4)
                        Button {
                            store.sendInput(draft, to: sessionID)
                            draft = ""
                        } label: {
                            Image(systemName: running ? "clock.arrow.circlepath" : "arrow.up.circle.fill")
                                .font(.title2)
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || !store.connectivity.isLive)
                    }
                }
            }
            .padding()
        }
    }
}

struct TranscriptList: View {
    let events: [AgentEvent]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(events, id: \.seq) { event in
                        TranscriptRow(event: event).id(event.seq)
                    }
                }
                .padding()
            }
            .onChange(of: events.count) {
                if let last = events.last { withAnimation { proxy.scrollTo(last.seq, anchor: .bottom) } }
            }
        }
    }
}

struct DiffSummaryView: View {
    let diffStat: DiffStat?

    var body: some View {
        VStack(spacing: 12) {
            if let diff = diffStat, diff.filesChanged > 0 {
                Label("\(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") changed", systemImage: "doc.text")
                    .font(.headline)
                HStack(spacing: 16) {
                    Text("+\(diff.added)").foregroundStyle(.green)
                    Text("−\(diff.removed)").foregroundStyle(.red)
                }
                .font(.title3.monospacedDigit())
                Text("Open the Mac for the full patch.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No changes yet", systemImage: "doc")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
