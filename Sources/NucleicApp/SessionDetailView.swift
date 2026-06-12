import SwiftUI
import NucleicCore

/// Transcript + approval bar + integrate/discard controls for the open session
/// (UX_MACOS "Session detail").
struct SessionDetailView: View {
    @Environment(AppStore.self) private var store
    @State private var integrating = false

    private var summary: SessionSummary? {
        store.summaries.first { $0.id == store.openSessionID }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
            if let approval = store.openApprovals.first {
                Divider()
                ApprovalBar(request: approval)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button { Task { await store.refreshOpenStatus() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Button { Task { await integrate(.squash) } } label: {
                    Label("Integrate", systemImage: "arrow.triangle.merge")
                }
                .disabled(integrating)
                Button(role: .destructive) { Task { await store.discardOpenSession() } } label: {
                    Label("Discard", systemImage: "trash")
                }
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary?.title ?? "Session").font(.headline)
                if let s = summary {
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
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: store.openTranscript.count) { _, _ in
                if let last = store.openTranscript.last {
                    withAnimation { proxy.scrollTo(last.seq, anchor: .bottom) }
                }
            }
        }
    }

    private func integrate(_ strategy: IntegrationStrategy) async {
        integrating = true
        defer { integrating = false }
        _ = await store.integrateOpenSession(strategy: strategy)
    }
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
