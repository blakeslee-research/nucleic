import SwiftUI
import NucleicCore

/// Sidebar (projects → sessions) + detail, the macOS information architecture
/// from UX_MACOS.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var showingNewSession = false
    @State private var showingAddProject = false

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            List(selection: $store.openSessionID) {
                if store.projects.isEmpty {
                    Text("No projects yet").foregroundStyle(.secondary)
                }
                ForEach(store.projects) { project in
                    Section(project.name) {
                        let sessions = store.summaries(for: project.id)
                        if sessions.isEmpty {
                            Text("No sessions").font(.caption).foregroundStyle(.tertiary)
                        }
                        ForEach(sessions) { summary in
                            SessionRow(summary: summary).tag(Optional(summary.id))
                        }
                    }
                }
            }
            .navigationTitle("Nucleic")
            .frame(minWidth: 240)
            .toolbar {
                ToolbarItem {
                    Button { showingAddProject = true } label: {
                        Label("Add Project", systemImage: "folder.badge.plus")
                    }
                }
                ToolbarItem {
                    Button { showingNewSession = true } label: {
                        Label("New Session", systemImage: "plus")
                    }
                    .disabled(store.projects.isEmpty)
                }
            }
        } detail: {
            if store.openSessionID != nil {
                SessionDetailView()
            } else {
                ContentUnavailableView(
                    "No session selected", systemImage: "sparkles",
                    description: Text("Create a session to run an agent in an isolated worktree."))
            }
        }
        .sheet(isPresented: $showingNewSession) { NewSessionSheet() }
        .sheet(isPresented: $showingAddProject) { AddProjectSheet() }
        .overlay(alignment: .bottom) {
            if let error = store.lastError {
                Text(error)
                    .font(.caption).padding(8)
                    .background(.red.opacity(0.85), in: .rect(cornerRadius: 8))
                    .foregroundStyle(.white).padding()
            }
        }
    }
}

struct SessionRow: View {
    let summary: SessionSummary

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(summary.status.color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(summary.title).lineLimit(1)
                Text(summary.status.label).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if summary.pendingApprovalCount > 0 {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
            }
            if let diff = summary.diffStat, diff.filesChanged > 0 {
                Text("+\(diff.added) −\(diff.removed)")
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

extension SessionStatus {
    var label: String {
        switch self {
        case .idle: "Idle"
        case .provisioning: "Provisioning"
        case .running: "Running"
        case .awaitingApproval: "Awaiting approval"
        case .awaitingInput: "Awaiting input"
        case .finished: "Finished"
        case .interrupted: "Interrupted"
        case .error: "Error"
        }
    }

    var color: Color {
        switch self {
        case .idle, .provisioning: .gray
        case .running: .blue
        case .awaitingApproval, .awaitingInput: .orange
        case .finished: .green
        case .interrupted: .yellow
        case .error: .red
        }
    }
}
