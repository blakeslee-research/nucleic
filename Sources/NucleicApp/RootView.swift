import SwiftUI
import NucleicCore

/// Sidebar (projects → sessions) + detail, the macOS information architecture
/// from UX_MACOS.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var showingAddProject = false
    @State private var showingLockQueue = false
    @State private var showingAFMQueue = false
    /// Polls the on-device Apple Foundation Model queue so the toolbar can show, at a
    /// glance, whether the model is busy and how much soft-AI work is waiting behind it.
    @State private var afmActivity = AFMActivityMonitor()
    @State private var renamingProject: Project?
    @State private var renameProjectDraft = ""
    @State private var deletingProject: Project?
    /// Global panel-layout state (left/right/bottom panels around the chat), shared
    /// by every open chat. Created here so it outlives navigation between sessions.
    @State private var panels = PanelLayoutStore()
    /// Shared "open file" selection, written by Files panels and read by Editor
    /// panels so clicking a file opens it in the editor.
    @State private var fileSelection = FileSelectionStore()
    /// Shared editing buffer for the Editor pane, so its header controls and body
    /// drive the same state.
    @State private var editor = EditorModel()
    /// Current sidebar width, used to drop the second trailing swipe action (Delete)
    /// when the column is too narrow to fit both buttons without clipping.
    @State private var sidebarWidth: CGFloat = 0
    /// Owns the AppKit sidebar item so the column opens/closes only on our toggle,
    /// never on its own when the window resizes (see `SidebarColumnController`).
    @State private var sidebarColumn = SidebarColumnController()
    /// Projects whose "Archived" group is expanded. Tracked here (rather than a
    /// `DisclosureGroup`) so the chevron aligns with the session rows' leading edge.
    @State private var expandedArchive: Set<Project.ID> = []
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue

    private var textSize: AppTextSize { AppTextSize(rawValue: textSizeRaw) ?? .medium }
    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .dark }
    private var palette: AppPalette {
        AppPalette.make(ColorVisionMode(rawValue: colorVisionRaw) ?? .standard)
    }

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            // We drive selection manually (tap sets `openSessionID`) and draw our own
            // gray highlight via `.listRowBackground` below, rather than binding
            // `List(selection:)`. On macOS the built-in sidebar selection paints a
            // capsule in the *system* accent color (a saturated blue), which `.tint`
            // cannot override and which drowns out each row's status dot and icons.
            List {
                if store.projects.isEmpty {
                    Text("Add a project to begin").foregroundStyle(.secondary)
                }
                // "Recents" pins the most-recently-active chats across every project at
                // the top, each tagged with its project name (see `recentsRow`), so the
                // user lands back on what they were doing without hunting per-project.
                let recents = store.recentSummaries()
                if !recents.isEmpty {
                    sidebarSectionHeader("Recents")
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    ForEach(recents) { summary in
                        recentsRow(summary)
                    }
                }
                // Flat rows rather than `Section { } header: { }`: the macOS `.sidebar`
                // list style indents everything nested inside a Section (to reserve room
                // for a section collapse triangle), which pushes session titles right
                // until they clip. Rendering the header as a top-level row and the
                // sessions as its siblings keeps them flush to the column edge.
                ForEach(store.projects) { project in
                    // While the project's repo is relocating, lock the whole block: its
                    // sessions gray out and stop responding to taps/swipes.
                    let isMoving = store.moveProgress(of: project.id) != nil
                    projectHeader(project)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    let sessions = store.summaries(for: project.id)
                    if sessions.isEmpty {
                        Text("No chats yet").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(sessions) { summary in
                        sessionRow(summary)
                            .opacity(isMoving ? 0.45 : 1)
                            .disabled(isMoving)
                    }
                    let archived = store.archivedSummaries(for: project.id)
                    if !archived.isEmpty {
                        archivedHeader(for: project, count: archived.count)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        if expandedArchive.contains(project.id) {
                            ForEach(archived) { summary in
                                sessionRow(summary).opacity(isMoving ? 0.45 : 0.7)
                                    .disabled(isMoving)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                }
            }
            // Inset the row content from the column edges so text/icons aren't flush
            // against the sides. Applied before `.background` so the sidebar fill stays
            // full-bleed — only the scrollable content is padded.
            .safeAreaPadding(.horizontal, 5)
            .scrollContentBackground(.hidden)
            .background(AppTheme.sidebar)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { sidebarWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, new in sidebarWidth = new }
                }
            }
            .background { SidebarColumnConfigurator(controller: sidebarColumn) }
            .navigationTitle("Nucleic")
            .frame(minWidth: 320)
            // Replace NavigationSplitView's built-in toggle with our own as the first
            // leading item, so the sidebar button sits immediately right of the traffic
            // lights. We toggle the AppKit split-view item directly (see
            // `SidebarColumnController`) rather than a `columnVisibility` binding on
            // purpose: a SwiftUI visibility binding makes these leading toolbar items
            // reflow (the cluster reorders) when the column collapses, whereas driving
            // the item leaves the toolbar untouched — the button stays pinned beside the
            // traffic lights through open / close / resize. Owning the item also lets us
            // pin the column open against AppKit's automatic collapse-on-resize.
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                ToolbarItem {
                    Button(action: toggleSidebar) {
                        Label("Toggle Sidebar", systemImage: "sidebar.leading")
                            // Color the symbol explicitly: the split view's `.tint`
                            // doesn't reliably reach items hoisted into the window
                            // toolbar, so in light mode these rendered as a near-
                            // invisible white. `.primary` adapts to the standard
                            // label color — black in light mode, white in dark.
                            .foregroundStyle(.primary)
                    }
                    .help("Show or hide the sidebar")
                }
                ToolbarItem {
                    Button { store.goHome() } label: {
                        Label("Home", systemImage: "house")
                            .foregroundStyle(.primary)
                    }
                    .help("Back to the dashboard")
                    // Intentionally always enabled. A conditional `.disabled` here makes
                    // the icon flicker — a disabled toolbar item cross-fades between its
                    // dimmed and active appearance every time the toolbar re-renders
                    // (which is often, as the sidebar tracks live session state). On the
                    // dashboard goHome() is a harmless no-op, so there's nothing to guard.
                }
                ToolbarItem {
                    Button { showingAddProject = true } label: {
                        Label("Add Project", systemImage: "folder.badge.plus")
                            .foregroundStyle(.primary)
                    }
                    .help("Add a project")
                }
                ToolbarItem {
                    Button { showingLockQueue = true } label: {
                        // Orange only on a genuine deadlock — a wait-for cycle the queue
                        // can't clear itself, worth surfacing at a glance. Ordinary queuing
                        // resolves on its own, so it stays the neutral accent.
                        let deadlocked = !store.deadlockedSessions.isEmpty
                        Label("File Locks", systemImage: deadlocked ? "lock.doc.fill" : "lock.doc")
                            .foregroundStyle(deadlocked ? palette.attention : Color.primary)
                    }
                    .help(store.deadlockedSessions.isEmpty
                        ? "See which sessions hold file locks and which are waiting for one"
                        : "Deadlock detected: sessions are waiting on each other's locks — open to release one")
                }
                ToolbarItem {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showingAFMQueue.toggle() }
                    } label: {
                        // The on-device model is a single shared resource; this is the
                        // glanceable "is it busy" light. The symbol stays the default
                        // label color — tinting it strobed teal↔white as the queue drained
                        // and refilled on every poll. Activity instead reads as a soft
                        // light-colored glow that fades in while work is running or queued,
                        // plus a gentle pulse; a waiting count rides alongside when soft-AI
                        // work is backed up behind the running generation.
                        HStack(spacing: 3) {
                            Label("Apple Intelligence", systemImage: "sparkles")
                                .foregroundStyle(.primary)
                                .shadow(color: afmActivity.hasActivity ? glowColor.opacity(0.9) : .clear,
                                        radius: 5)
                                .shadow(color: afmActivity.hasActivity ? glowColor.opacity(0.7) : .clear,
                                        radius: 2)
                                .symbolEffect(.pulse, isActive: afmActivity.hasActivity)
                                .animation(.easeInOut(duration: 0.35), value: afmActivity.hasActivity)
                            if afmActivity.waiting > 0 {
                                Text("\(afmActivity.waiting)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .help(afmQueueHelp)
                }
            }
        } detail: {
            VStack(spacing: 0) {
                // Pre-prod warning header (red dev / blue beta / gold rc). Scoped to the
                // detail pane so the area above the sidebar keeps the plain window chrome;
                // renders nothing on a shipping release.
                BuildBanner()
                Group {
                    if store.openSessionID != nil {
                        PaneledChatView()
                    } else if let projectID = store.openProjectID, let project = store.project(projectID) {
                        ProjectView(project: project)
                    } else {
                        HomeView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AppTheme.background)
            // Transient error bubble (e.g. "Autoship failed: …"). Scoped to the detail
            // pane so it centers over the chat interface, not the full window width.
            .overlay(alignment: .bottom) {
                if let error = store.lastError {
                    let target = store.lastErrorSessionID
                    Text(error)
                        .font(.caption).padding(8)
                        .background(.red.opacity(0.85), in: .rect(cornerRadius: 8))
                        .foregroundStyle(.white).padding()
                        // Click the bubble to dismiss; if it names a responsible chat
                        // (e.g. an autoship failure), jump to that chat on the way out.
                        .onTapGesture {
                            if let target { store.openSessionID = target }
                            store.lastError = nil
                        }
                        .help(target == nil ? "Click to dismiss" : "Click to open the responsible chat")
                        // …and auto-dismiss after a few seconds so it never sticks. The
                        // task is keyed on the message so a new error restarts the timer.
                        .task(id: error) {
                            try? await Task.sleep(for: .seconds(6))
                            if store.lastError == error { store.lastError = nil }
                        }
                        .transition(.opacity)
                }
            }
            .animation(.default, value: store.lastError)
            .navigationTitle(windowTitle)
            // Attach content sheets to the detail pane, not the split-view root. A sheet
            // hosted at the root scopes its presentation scrim to the whole window —
            // including the sidebar's title-bar region — which paints an odd overlay over
            // the traffic lights. Hosting from the detail pane confines it there.
            .sheet(isPresented: $showingAddProject) { AddProjectSheet() }
            .sheet(isPresented: $showingLockQueue) { LockQueueView() }
            .sheet(isPresented: $store.quickTodoPresented) { QuickTodoSheet() }
            .sheet(item: $store.editingTodoID) { EditTodoSheet(todoID: $0) }
        }
        // Pin the unified toolbar's glass so it always renders its material. Left to the
        // automatic scroll-edge behavior it intermittently dropped to a flat, unblurred
        // fill (showing the BuildBanner color flat beneath it) until a resize or sidebar
        // toggle forced it to re-materialize; pinning `.visible` keeps the glass on.
        // Keep the on-device-model activity light live the whole time the window is up,
        // so the toolbar reflects soft-AI work running in any session, not just the open one.
        .task { await afmActivity.run() }
        .toolbarBackground(.visible, for: .windowToolbar)
        // …and re-render the glass when it goes dormant on occlusion / app idle, which
        // pinning the background alone doesn't prevent (see `ToolbarGlassKeeper`).
        .background { ToolbarGlassKeeper() }
        .preferredColorScheme(appearance.colorScheme)
        .dynamicTypeSize(textSize.dynamicTypeSize)
        .tint(palette.accent)
        .environment(panels)
        .environment(fileSelection)
        .environment(editor)
        .environment(\.appPalette, palette)
        // The Apple Intelligence queue inspector floats as an always-on-top overlay over
        // the sidebar rather than a modal sheet, so the rest of the app stays live and
        // interactive while it's open. Anchored top-leading (over the sidebar) with a
        // small inset to clear the toolbar; the panel itself is draggable from there.
        .overlay(alignment: .topLeading) {
            if showingAFMQueue {
                // The window content runs under the unified toolbar glass, so offset the
                // panel down by the top safe-area inset (the toolbar height) to sit just
                // below the chrome rather than behind it.
                GeometryReader { geo in
                    AFMQueuePanel(isPresented: $showingAFMQueue, palette: palette)
                        .padding(.top, geo.safeAreaInsets.top + 8)
                        .padding(.leading, 8)
                }
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        // App-level: the conflicting agent may not be the foreground session, so the
        // prompt isn't scoped to the open chat. `pendingConflict` is private(set), hence
        // a read-only isPresented binding; the content reads the live head of the queue.
        .sheet(isPresented: .init(
            get: { store.pendingConflict != nil }, set: { _ in })
        ) {
            if let prompt = store.pendingConflict { ConflictSheet(prompt: prompt) }
        }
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
    }

    /// Toggle the sidebar through the AppKit split-view item we own (see
    /// `SidebarColumnController`) rather than a SwiftUI `columnVisibility` binding —
    /// see the toolbar comment for why (keeps the leading toolbar buttons from
    /// reflowing when the column collapses). Falls back to the system action until
    /// the configurator has located the split view.
    private func toggleSidebar() {
        if sidebarColumn.hasItem {
            sidebarColumn.toggle()
        } else {
            NSApp.keyWindow?.firstResponder?.tryToPerform(
                #selector(NSSplitViewController.toggleSidebar(_:)), with: nil)
        }
    }

    /// A pale, luminous glow for the active Apple Intelligence indicator — light enough
    /// to read as a soft bloom around the default-colored symbol rather than recoloring
    /// it. White blooms cleanly around the white symbol in the app's default dark
    /// appearance; the pulse carries the signal in light mode where a light glow is faint.
    private var glowColor: Color { .white }

    /// Tooltip for the Apple Intelligence toolbar button: a one-line read of the queue's
    /// live state (idle, running, and/or how much soft-AI work is waiting).
    private var afmQueueHelp: String {
        let running = afmActivity.running, waiting = afmActivity.waiting
        guard running > 0 || waiting > 0 else {
            return "Apple Intelligence model is idle — open to see queued on-device work"
        }
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        return "Apple Intelligence queue: " + parts.joined(separator: " · ")
    }

    /// Window title: the app name on the dashboard, the project name once a chat is
    /// open within a project.
    private var windowTitle: String {
        guard let sessionID = store.openSessionID else {
            if let projectID = store.openProjectID, let project = store.project(projectID) {
                return project.name
            }
            return "Nucleic"
        }
        let projectID = store.openSession?.projectID
            ?? store.summaries.first(where: { $0.id == sessionID })?.projectID
        if let projectID, let project = store.project(projectID) { return project.name }
        return "Nucleic"
    }

    /// Below this sidebar width, the trailing swipe shows Archive only (no Delete),
    /// so neither button clips. Above the 320 `minWidth` to leave a comfortable margin.
    private let narrowSidebarThreshold: CGFloat = 360

    @ViewBuilder
    private func projectHeader(_ project: Project) -> some View {
        // While a project's repo is relocating it's locked: its open/new-chat buttons are
        // disabled and the name dims, with a progress bar + "Moving…" indicator below.
        let move = store.moveProgress(of: project.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    store.openProject(project.id)
                } label: {
                    HStack(spacing: 4) {
                        Text(project.name)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(move == nil ? .primary : .secondary)
                            .textCase(nil)
                        if project.sandbox?.enabled == true {
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .help("\(project.name) runs sessions in a sandbox container")
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(move != nil)
                .help(move == nil ? "Open \(project.name)'s overview" : "\(project.name) is moving…")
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
                Button {
                    Task { await store.newSession(in: project) }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.title2)
                        .foregroundStyle(.primary.opacity(0.85))
                }
                .buttonStyle(.plain)
                .disabled(move != nil)
                .padding(.trailing, 6)
                .help("New chat in \(project.name)")
            }
            if let move {
                VStack(alignment: .leading, spacing: 2) {
                    ProgressView(value: move.fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                    HStack(spacing: 4) {
                        Text("Moving…")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(move.phase)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.trailing, 6)
                .transition(.opacity)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.25), value: move)
    }

    @ViewBuilder
    private func archivedHeader(for project: Project, count: Int) -> some View {
        let isExpanded = expandedArchive.contains(project.id)
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                if isExpanded { expandedArchive.remove(project.id) }
                else { expandedArchive.insert(project.id) }
            }
        } label: {
            // Chevron sized to sit at the same leading gutter as the session rows'
            // status dot, so the archived group lines up with everything above it.
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 8, alignment: .leading)
                Text("Archived (\(count))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func sidebarSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .foregroundStyle(.primary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
            .padding(.bottom, 6)
    }

    /// A Recents-section row: the same `SessionRow` used per-project, but tagged with
    /// its project name as subtext and carrying its own tap/context/swipe handlers.
    @ViewBuilder
    private func recentsRow(_ summary: SessionSummary) -> some View {
        sessionRow(summary, projectName: store.project(summary.projectID)?.name)
    }

    @ViewBuilder
    private func sessionRow(_ summary: SessionSummary, projectName: String? = nil) -> some View {
        // The selection background lives inside SessionRow (not in
        // `.listRowBackground`) so it travels with the content when swiped —
        // a `.listRowBackground` is anchored to the cell and would stay fixed
        // while `.swipeActions` slides only the row content.
        SessionRow(summary: summary, isSelected: store.openSessionID == summary.id,
                   isWaitingForLock: store.sessionsWaitingForAccess.contains(summary.id),
                   projectName: projectName)
            .contentShape(Rectangle())
            .onTapGesture { store.openSessionID = summary.id }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .contextMenu {
                Button(summary.favorite ? "Unfavorite" : "Favorite",
                       systemImage: summary.favorite ? "star.slash" : "star") {
                    Task { await store.setSessionFavorite(summary.id, !summary.favorite) }
                }
                Button(summary.archived ? "Unarchive" : "Archive",
                       systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox") {
                    Task { await store.setSessionArchived(summary.id, !summary.archived) }
                }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) {
                    Task { await store.deleteSession(summary.id) }
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button {
                    Task { await store.setSessionFavorite(summary.id, !summary.favorite) }
                } label: {
                    Label(summary.favorite ? "Unfavorite" : "Favorite",
                          systemImage: summary.favorite ? "star.slash" : "star")
                }
                .tint(.yellow)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // In a narrow sidebar both buttons can't fit, so the second one
                // (Delete) clips off-screen. Keep only Archive there; Delete is
                // still reachable from the context menu.
                if sidebarWidth >= narrowSidebarThreshold {
                    Button(role: .destructive) {
                        Task { await store.deleteSession(summary.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                Button {
                    Task { await store.setSessionArchived(summary.id, !summary.archived) }
                } label: {
                    Label(summary.archived ? "Unarchive" : "Archive",
                          systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox")
                }
                .tint(.gray)
            }
    }
}

struct SessionRow: View {
    @Environment(\.appPalette) private var palette
    let summary: SessionSummary
    var isSelected: Bool = false
    /// Blocked in the `LockManager` queue — the status dot becomes an hourglass so the
    /// sidebar reads "waiting" at a glance, matching the open session's "Waiting for
    /// access" label.
    var isWaitingForLock: Bool = false
    /// When set (e.g. in the cross-project "Recents" section), the project name is
    /// shown as subtext below the title so a session reads in context away from its
    /// project header.
    var projectName: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if isWaitingForLock {
                Image(systemName: "hourglass")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.attention)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("Waiting for file access")
            } else {
                Circle().fill(palette.status(summary.status, disposition: summary.disposition))
                    .frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if summary.favorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                    Text(summary.title).lineLimit(1)
                        // A completed chat the user hasn't opened reads as "unread" —
                        // emphasize its title alongside the trailing dot below.
                        .fontWeight(summary.unseenCompletion ? .semibold : .regular)
                }
                HStack(spacing: 4) {
                    if let projectName {
                        Text(projectName)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        Text("·").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Text(summary.status.label(disposition: summary.disposition))
                        .font(.caption2).foregroundStyle(.secondary)
                    if summary.auto {
                        // Against the mid-gray selection highlight the saturated teal
                        // accent nearly disappears; switch to high-contrast white when
                        // the row is selected so the bolt stays legible.
                        Image(systemName: "bolt.fill").font(.system(size: 8))
                            .foregroundStyle(isSelected ? Color.white : palette.accent)
                    }
                    if !summary.autoShipFailed && summary.lastEventWasAutoship {
                        // The most recent autoship here *succeeded* (the branch shipped)
                        // and nothing's happened since — a glanceable marker, sat directly
                        // beside the Auto bolt. Cleared once a new turn lands, or by a
                        // later failed/conflict autoship (which never lights this). White
                        // on the selection highlight so it stays legible. Suppressed when
                        // autoship failed (the warning below takes precedence).
                        Image(systemName: "shippingbox.fill").font(.system(size: 8))
                            .foregroundStyle(isSelected ? Color.white : palette.accent)
                            .accessibilityLabel("Autoship ran")
                    }
                }
            }
            Spacer()
            if summary.autoShipFailed {
                // Autoship aborted on a conflict/error and turned itself off — a sticky
                // "needs attention" marker that persists until the user re-enables
                // autoship. Takes precedence over the shipped marker (shown beside the
                // Auto bolt above), which is suppressed while this warning is up.
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2)
                    .foregroundStyle(palette.attention)
                    .accessibilityLabel("Autoship failed — turned off")
            }
            if summary.pendingApprovalCount > 0 {
                Image(systemName: "pause.circle.fill").foregroundStyle(palette.attention)
            }
            if let diff = summary.diffStat, diff.filesChanged > 0 {
                Text("+\(diff.added) −\(diff.removed)")
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            if summary.unseenCompletion {
                // Unread dot: the chat finished its work and the user hasn't opened it
                // yet. Cleared the moment they do. White on the selection highlight so
                // it stays legible (the row can't be both selected and unread for long,
                // but selection can land before the open-driven clear).
                Circle().fill(isSelected ? Color.white : palette.accent)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("Unread — completed")
            }
        }
        .padding(.vertical, 5)
        // A small leading inset keeps the status dot off the selection highlight's
        // left edge; the trailing inset keeps the diff stats off the right edge.
        // The selection highlight below spans the full width.
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.selection)
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
    }
}

extension SessionStatus {
    var label: String { displayName }

    /// Sidebar label, refined by the last turn's disposition: an idle session whose
    /// agent finished the work reads as "Done" rather than "Awaiting input".
    func label(disposition: TurnDisposition?) -> String {
        if self == .awaitingInput, disposition == .completed { return "Done" }
        return displayName
    }
}
