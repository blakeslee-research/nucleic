import SwiftUI
import HydrangeaProtocol

/// Projects overview (mirrors the Mac's per-project pages): each project with its session
/// counts; tap through to that project's sessions + a scoped composer.
struct ProjectsView: View {
    @EnvironmentObject var store: RemoteStore
    // The push path (project pages, and — on compact — chats opened from them) lives in the shared
    // navigation model, so it survives a fold / unfold.
    @EnvironmentObject var nav: NavigationModel
    @State private var showAddProject = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalBarEdge) private var verticalBarEdge

    /// A closed Duo: the compact shell's own tab bar is centred in the side column the system
    /// reserves, which is also where the system draws this page's toolbar items — the page's
    /// "+" came out half hidden behind the bar. There the action moves into the list instead.
    private var barColumnIsTaken: Bool { sizeClass != .regular && verticalBarEdge != nil }

    var body: some View {
        NavigationStack(path: $nav.projectsPath) {
            Group {
                if store.dashboard.projects.isEmpty {
                    ContentUnavailableView {
                        Label("No projects", systemImage: "folder")
                    } description: {
                        Text(store.canCreateProject
                            ? "Add a project here, or on the Mac."
                            : "Add a project on the Mac to see it here.")
                    } actions: {
                        if store.canCreateProject {
                            Button("Add Project") { showAddProject = true }
                        }
                    }
                } else if sizeClass == .regular {
                    // The open display: project cards in two even columns, not a phone list
                    // stretched across 650 pt with every count ~600 pt from its name.
                    ScrollView {
                        ColumnFlow {
                            ForEach(store.dashboard.projects) { project in
                                NavigationLink(value: ProjectsRoute.project(project.id)) {
                                    ProjectCard(project: project)
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                        .padding(.horizontal, PageLayout.margin)
                        .padding(.vertical, PageLayout.gap)
                        .readableColumn(PageLayout.maxWidth)
                    }
                    .compactTabBarInset()
                } else {
                    List {
                        ForEach(store.dashboard.projects) { project in
                            NavigationLink(value: ProjectsRoute.project(project.id)) {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill").foregroundStyle(Palette.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.name).font(.body.weight(.medium))
                                        Text(project.defaultBranch).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if project.activeCount > 0 {
                                        ActiveChip(count: project.activeCount)
                                    }
                                    Text("\(project.sessionCount)").foregroundStyle(.secondary)
                                }
                            }
                        }
                        if barColumnIsTaken, store.canCreateProject {
                            Section {
                                Button { showAddProject = true } label: {
                                    Label("Add Project", systemImage: "plus")
                                }
                            }
                        }
                    }
                    .compactTabBarInset()
                }
            }
            .navigationTitle("Projects")
            .refreshable { store.refreshSessions() }
            .navigationDestination(for: ProjectsRoute.self) { route in
                switch route {
                case .project(let id):
                    if let project = store.dashboard.projects.first(where: { $0.id == id }) {
                        ProjectDetailView(project: project)
                    } else {
                        // The project went away (removed on the Mac) while its page was pushed.
                        ContentUnavailableView("Project unavailable", systemImage: "folder.badge.questionmark")
                    }
                case .session(let id):
                    SessionDetailView(sessionID: id)
                }
            }
            .toolbar {
                // "Add a project" (CLOUD_RUNTIME §4.3): clone a git URL on a connected host —
                // how a fresh Hydrangea runner gets its first project. Hidden when no live
                // host advertises `canCreateProjects` (an older Mac would reject the verb).
                // A Label (title + symbol, so it can go vertical), pinned as the page's primary action.
                if store.canCreateProject, !barColumnIsTaken {
                    ToolbarItem(placement: .primaryPinned) {
                        Button { showAddProject = true } label: {
                            Label("Add Project", systemImage: "plus")
                        }
                    }
                    .primaryActionPriority()
                }
            }
            .sheet(isPresented: $showAddProject) {
                AddProjectSheet()
            }
        }
    }
}

/// "3 active" — the one place state is allowed to speak on a project: a small tinted capsule.
private struct ActiveChip: View {
    let count: Int

    var body: some View {
        Text("\(count) active")
            .font(.caption2.bold())
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Palette.active.opacity(0.18), in: Capsule())
            .foregroundStyle(Palette.active)
    }
}

/// A project on the open display: a rounded card with a round accent glyph, the name over its
/// branch, and the counts quietly on the trailing side — name first, metadata second, so a long
/// project name is never squeezed by its own numbers.
private struct ProjectCard: View {
    let project: WireProject

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "folder.fill")
                .font(.body)
                .foregroundStyle(Palette.accent)
                .frame(width: 40, height: 40)
                .background(Palette.accent.opacity(0.14), in: .circle)
            // The name gets the whole middle of the card (in a two-column grid a long project name
            // was cut to "blakeslee-r…" by the counts beside it); everything else is one quiet
            // line beneath it.
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.headline).lineLimit(1)
                HStack(spacing: 8) {
                    Label(project.defaultBranch, systemImage: "arrow.triangle.branch")
                        .lineLimit(1)
                    Text(project.sessionCount == 1 ? "1 chat" : "\(project.sessionCount) chats")
                        .lineLimit(1).fixedSize()
                    if project.activeCount > 0 { ActiveChip(count: project.activeCount).fixedSize() }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard(padding: 14)
        .contentShape(.rect(cornerRadius: PageLayout.cardRadius, style: .continuous))
    }
}

/// Clone-and-register a project on a connected host: git URL (+ optional name/branch) and,
/// with more than one capable host, a destination picker. The request settles asynchronously
/// (`RemoteStore.addProject`); the sheet shows progress, the failure message, or dismisses on
/// success — the new project row arrives via the dashboard push.
private struct AddProjectSheet: View {
    @EnvironmentObject var store: RemoteStore
    @Environment(\.dismiss) private var dismiss
    @State private var gitURL = ""
    @State private var name = ""
    @State private var branch = ""
    @State private var hostID: String?

    private var hosts: [(hostID: String, name: String)] { store.projectCreationHosts }
    private var creating: Bool { store.addProject == .creating }
    private var canSubmit: Bool {
        !gitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !creating
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Git URL", text: $gitURL, prompt: Text("https://github.com/you/repo"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("The host clones this repository and manages the checkout itself.")
                }
                Section("Options") {
                    TextField("Name (optional)", text: $name)
                    TextField("Branch (optional)", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if hosts.count > 1 {
                    Section("Create on") {
                        Picker("Host", selection: $hostID) {
                            ForEach(hosts, id: \.hostID) { host in
                                Text(host.name).tag(Optional(host.hostID))
                            }
                        }
                    }
                }
                if case .failed(let message) = store.addProject {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Add Project")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(creating)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(creating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView()
                    } else {
                        Button("Create") {
                            store.createProject(
                                gitURL: gitURL.trimmingCharacters(in: .whitespacesAndNewlines),
                                name: name, branch: branch, onHost: hostID)
                        }
                        .disabled(!canSubmit)
                    }
                }
            }
            .onAppear { if hostID == nil { hostID = hosts.first?.hostID } }
            .onChange(of: store.addProject) { _, state in
                if case .created = state { dismiss() }
            }
            .onDisappear { store.resetAddProject() }
        }
        .presentationDetents([.medium])
    }
}

/// The top of a project page on the open display: who this project is, in one card.
private struct ProjectHeader: View {
    let project: WireProject
    let chatCount: Int

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "folder.fill")
                .font(.title3)
                .foregroundStyle(Palette.accent)
                .frame(width: 48, height: 48)
                .background(Palette.accent.opacity(0.14), in: .circle)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name).font(.title3.weight(.semibold)).lineLimit(1)
                Label(project.defaultBranch, systemImage: "arrow.triangle.branch")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                if project.activeCount > 0 { ActiveChip(count: project.activeCount) }
                Text(chatCount == 1 ? "1 chat" : "\(chatCount) chats")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }
}

struct ProjectDetailView: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    @Environment(\.showsPageNewChatButton) private var showsPageNewChat
    @Environment(\.horizontalSizeClass) private var sizeClass
    let project: WireProject

    /// Whether this project's locked composer is open — the shared model's state, so it survives a
    /// fold / unfold (the compact shell re-hosts the same composer).
    private var showNewChat: Binding<Bool> {
        Binding(
            get: { nav.newChat?.project == project.id },
            set: { on in
                if on { nav.beginNewChat(project: project.id) }
                else if nav.newChat?.project == project.id { nav.endNewChat() }
            })
    }

    private var sessions: [WireSessionSummary] {
        store.liveSessions
            .filter { $0.projectID == project.id.rawValue }
            .sorted(by: StatusStyle.attentionThenRecency)
    }

    @ViewBuilder
    private var content: some View {
        if sizeClass == .regular {
            // The open display: a header card for the project and ONE card holding its chats in
            // full width (so a chat title is never squeezed), in a column that grows with the
            // window, instead of a grouped phone list.
            ScrollView {
                VStack(alignment: .leading, spacing: PageLayout.gap) {
                    ProjectHeader(project: project, chatCount: sessions.count)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Chats").font(.headline)
                            Spacer()
                            Text("\(sessions.count)").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 8)
                        if sessions.isEmpty {
                            Text("No chats yet. Start one with the + button.")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        }
                        ForEach(Array(sessions.enumerated()), id: \.element.sessionID) { index, summary in
                            if index > 0 { Divider() }
                            SessionLink(sessionID: summary.sessionID,
                                        compactValue: ProjectsRoute.session(summary.sessionID)) {
                                SessionRow(summary: summary, showProjectName: false)
                                    .padding(.vertical, 4)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pageCard()
                }
                .padding(.horizontal, PageLayout.margin)
                .padding(.vertical, PageLayout.gap)
                .readableColumn(ReadableWidth.dashboard)
            }
        } else {
            List {
                Section("Sessions") {
                    if sessions.isEmpty {
                        Text("No sessions yet.").foregroundStyle(.secondary)
                    }
                    ForEach(sessions, id: \.sessionID) { summary in
                        SessionLink(sessionID: summary.sessionID,
                                    compactValue: ProjectsRoute.session(summary.sessionID)) {
                            SessionRow(summary: summary, showProjectName: false)
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        content
            .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .compactTabBarInset()
        // A floating "+" scoped to this project — the glass composer opens pre-locked to it. Only
        // where pages carry their own "+" (the split); on compact the shared tab-bar "+" (project
        // picker) covers new chats. The modifier is applied in every shell — only `enabled`
        // changes — so a fold / unfold never swaps this page's identity.
        .newChatAffordance(project: project, isPresented: showNewChat, enabled: showsPageNewChat)
    }
}
