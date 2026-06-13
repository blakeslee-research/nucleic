import SwiftUI
import NucleicProtocol

/// Attention-first home (UX_IOS §3): NEEDS YOU pinned at top, then RUNNING, then DONE, with a
/// persistent connection chip. Tapping a row pushes detail.
struct SessionsView: View {
    @EnvironmentObject var store: RemoteStore

    private var grouped: [(title: String, rows: [WireSessionSummary])] {
        let sorted = store.sessions.sorted {
            let a = StatusStyle.sortRank($0.status), b = StatusStyle.sortRank($1.status)
            return a == b ? $0.updatedAt > $1.updatedAt : a < b
        }
        let needs = sorted.filter { $0.status == .awaitingApproval || $0.status == .awaitingInput }
        let running = sorted.filter { $0.status == .running || $0.status == .provisioning || $0.status == .idle }
        let done = sorted.filter { $0.status.isTerminal }
        return [
            ("Needs you", needs), ("Running", running), ("Done", done),
        ].filter { !$0.rows.isEmpty }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.sessions.isEmpty {
                    ContentUnavailableView(
                        "No sessions", systemImage: "square.stack.3d.up",
                        description: Text(store.connectivity.isLive
                            ? "Start a session on your Mac to see it here."
                            : "Waiting to connect to \(store.hostName)…"))
                } else {
                    List {
                        ForEach(grouped, id: \.title) { group in
                            Section(group.title.uppercased()) {
                                ForEach(group.rows, id: \.sessionID) { summary in
                                    NavigationLink {
                                        SessionDetailView(sessionID: summary.sessionID)
                                    } label: {
                                        SessionRow(summary: summary)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { store.refreshSessions() }
                }
            }
            .navigationTitle("Sessions")
            .safeAreaInset(edge: .bottom) {
                ConnectionChip().padding(.bottom, 8)
            }
        }
    }
}

struct SessionRow: View {
    let summary: WireSessionSummary

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: StatusStyle.symbol(summary.status))
                .foregroundStyle(StatusStyle.color(summary.status))
                .font(.title3)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title).font(.body.weight(.medium)).lineLimit(1)
                Text(summary.projectName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let diff = summary.diffStat, diff.filesChanged > 0 {
                Text("+\(diff.added)/−\(diff.removed)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
