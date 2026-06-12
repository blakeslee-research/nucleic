import SwiftUI
import NucleicCore

/// Sidebar (projects → sessions) + detail, the macOS information architecture
/// from UX_MACOS.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var showingAddProject = false
    @State private var renamingProject: Project?
    @State private var renameProjectDraft = ""
    @State private var deletingProject: Project?

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            List(selection: $store.openSessionID) {
                if store.projects.isEmpty {
                    Text("Add a project to begin").foregroundStyle(.secondary)
                }
                ForEach(store.projects) { project in
                    Section {
                        let sessions = store.summaries(for: project.id)
                        if sessions.isEmpty {
                            Text("No chats yet").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(sessions) { summary in
                            SessionRow(summary: summary).tag(Optional(summary.id))
                        }
                    } header: {
                        HStack {
                            Text(project.name)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.primary)
                                .textCase(nil)
                                .contextMenu {
                                    Button("Rename…") {
                                        renameProjectDraft = project.name
                                        renamingProject = project
                                    }
                                    Divider()
                                    Button("Delete Project…", role: .destructive) {
                                        deletingProject = project
                                    }
                                }
                            Spacer()
                            Button {
                                Task { await store.newSession(in: project) }
                            } label: {
                                Image(systemName: "plus.circle")
                            }
                            .buttonStyle(.plain)
                            .help("New chat in \(project.name)")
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
            }
        } detail: {
            if store.openSessionID != nil {
                SessionDetailView()
            } else {
                ContentUnavailableView(
                    "No chat selected", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Pick a project in the sidebar and press + to start a chat."))
            }
        }
        .sheet(isPresented: $showingAddProject) { AddProjectSheet() }
        .alert("Rename project", isPresented: .init(
            get: { renamingProject != nil },
            set: { if !$0 { renamingProject = nil } })
        ) {
            TextField("Name", text: $renameProjectDraft)
            Button("Cancel", role: .cancel) { renamingProject = nil }
            Button("Rename") {
                if let project = renamingProject {
                    Task { await store.renameProject(project.id, to: renameProjectDraft) }
                }
                renamingProject = nil
            }
        }
        .confirmationDialog(
            "Delete “\(deletingProject?.name ?? "")”?",
            isPresented: .init(get: { deletingProject != nil }, set: { if !$0 { deletingProject = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Project", role: .destructive) {
                if let project = deletingProject {
                    Task { await store.deleteProject(project.id) }
                }
                deletingProject = nil
            }
            Button("Cancel", role: .cancel) { deletingProject = nil }
        } message: {
            Text("Removes the project and all its chats, worktrees, and branches. Your repository itself is not affected.")
        }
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
