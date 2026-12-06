import SwiftUI
import HydrangeaProtocol

/// Chooses the navigation shell by width so one universal binary serves every idiom:
///   • **compact** (iPhone, a closed iPhone Duo, and iPad in Slide Over / narrow split) → the
///     five-tab `TabView` on the system tab bar.
///   • **regular** (iPad full-screen / Stage Manager, an open iPhone Duo) → the Mac's sidebar +
///     detail split.
///
/// Both render the SAME `RemoteStore` projection — the iPad is a third renderer of the one host
/// authority (UX_MACOS §8), not a fork. The store holds all real state, and every piece of
/// *navigation* state lives in the shared `NavigationModel` that both shells bind to, so a
/// size-class flip — resizing a Stage Manager window, or folding / unfolding an iPhone Duo, which
/// flips the width class on the SAME scene — only swaps chrome. The selected tab / sidebar row, the
/// pushed chat, the open composer and the sidebar visibility map from one shell to the other
/// (`NavigationModel.setShell`), and the open chat's transcript and subscription are never dropped
/// (`NavigationModel.sessionDidDisappear`).
///
/// The shell decision is debounced (~0.15 s): width-class readings can pass through transient
/// values mid-fold, and each swap remounts a whole shell, so a flicker must not reach it. The very
/// first reading applies immediately.
struct AdaptiveRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    @Environment(\.reservedLayout) private var layout
    /// The shell actually on screen; nil only until the first reading is taken.
    @State private var shell: ShellKind?
    @State private var pendingFlip: Task<Void, Never>?

    /// What the size class asks for right now.
    private var wanted: ShellKind { sizeClass == .regular ? .regular : .compact }

    var body: some View {
        let current = shell ?? wanted
        Group {
            switch current {
            case .regular: SplitRootView()
            case .compact: CompactRootView()
            }
        }
        .environment(\.shellKind, current)
        // Remote agent sign-in rides one root-level sheet so every entry point — Settings ▸
        // Agent Accounts and the in-chat auth-failure banner — presents the same flow.
        .sheet(isPresented: Binding(
            get: { store.agentLogin != .idle },
            set: { if !$0 { store.cancelAgentLogin() } })
        ) {
            AgentLoginSheet()
        }
        .onChange(of: wanted, initial: true) { _, new in settle(on: new) }
        .onChange(of: layout.size, initial: true) { _, size in nav.updateContainerSize(size) }
        // A notification / Live Activity tap routes to its session in whichever shell is up.
        // Consumed here (not by a tab) so it works the same wherever the user was, and still lands
        // when the request was posted before any view mounted (cold launch).
        .onChange(of: store.pendingRoute, initial: true) { _, route in
            guard let route else { return }
            store.pendingRoute = nil
            nav.open(session: route)
        }
        // A Live Activity tap with work running but nothing waiting: surface the sessions list.
        .onChange(of: store.pendingSessionsList, initial: true) { _, show in
            guard show else { return }
            store.pendingSessionsList = false
            nav.showSessionsList()
        }
    }

    /// Adopt `new` as the shell: immediately the first time, otherwise once the size class has held
    /// that value for the debounce window. The navigation state is re-expressed for the incoming
    /// shell and the shells swap in ONE transaction, so the new shell's first render is already right.
    private func settle(on new: ShellKind) {
        pendingFlip?.cancel()
        guard let shown = shell else {
            nav.setShell(new)
            shell = new
            return
        }
        guard new != shown else { return }
        pendingFlip = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                nav.setShell(new)
                shell = new
            }
            // The swap removes the view that presented any open sheet, but UIKit keeps that sheet on
            // screen — orphaned, phone-sized after an unfold, its owner gone. Take it down; a chat's
            // panel is model state (`NavigationModel.presentedPanels`), so the chat in the new shell
            // presents it again, as a sheet or beside the transcript.
            Self.dismissOrphanedModals()
        }
    }

    /// Dismisses whatever is presented over the app's windows, without animation.
    private static func dismissOrphanedModals() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.rootViewController?.presentedViewController?.dismiss(animated: false)
            }
        }
    }
}

// MARK: - Compact (iPhone / closed Duo / narrow multitasking)

/// The iPhone shell: a five-tab `TabView` on the SYSTEM tab bar — Home, Sessions, Projects, To-dos,
/// Settings — on every device. The system decides where the bar lives: along the bottom of an
/// ordinary iPhone, in the vertical side column of a closed iPhone Duo (it moves toolbars, tab bars
/// and navigation controls there by itself, clear of the camera), and it gives every page the right
/// safe area, so nothing here measures or reserves room for it.
///
/// **New chat is not in the tab bar.** The HIG keeps tab bars for navigation, not actions ("Use a tab
/// bar to support navigation, not to provide actions"), and puts a screen's essential creation action
/// — Mail's New Message — in a toolbar button at the top of the screen. So each page that starts a
/// chat (Home, Sessions, Projects, a project page) carries a "New Chat" toolbar item
/// (`NewChatToolbarItem`); the system lays it out beside Back and the title in every pose, vertical
/// on a closed Duo included. The composer it opens is hosted here, over the whole tab view, so it is
/// one view whichever tab asked for it.
///
/// The tab bar yields to a pushed chat's floating chat bar and to the composer while it is up
/// (`hidesTabBar`) — derived from the shared navigation stacks, so it goes the instant a push or a
/// back-swipe begins. Selection is the shared model's `section`, so a fold / unfold maps the tab to
/// the sidebar row and back.
///
/// A notification tap routes to the Sessions tab; `AdaptiveRootView` consumes `pendingRoute` and
/// `NavigationModel` pushes the chat.
struct CompactRootView: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel

    private var newChatBinding: Binding<Bool> {
        Binding(
            get: { nav.newChat != nil },
            set: { on in
                if on { if nav.newChat == nil { nav.newChat = NewChatRequest() } } else { nav.newChat = nil }
            })
    }

    private var newChatProject: WireProject? {
        guard let id = nav.newChat?.project else { return nil }
        return store.dashboard.projects.first { $0.id == id }
    }

    /// A chat fills the screen with its own bar, or the composer is up: no tab bar under either.
    private var hidesTabBar: Bool { nav.compactChatPresented || nav.newChat != nil }

    var body: some View {
        TabView(selection: $nav.section) {
            Tab("Home", systemImage: "house", value: AppSection.home) { page { HomeView() } }
            Tab("Sessions", systemImage: "square.stack.3d.up", value: AppSection.sessions) {
                page { SessionsView() }
            }
            .badge(store.needsYouCount)
            Tab("Projects", systemImage: "folder", value: AppSection.projects) { page { ProjectsView() } }
            Tab("To-dos", systemImage: "checklist", value: AppSection.todos) { page { TodosView() } }
            Tab("Settings", systemImage: "gearshape", value: AppSection.settings) { page { SettingsView() } }
        }
        .minimizesTabBarOnScroll()
        // The project-picker (or project-locked) composer, presented for any page's "New Chat". Its
        // open / closed state is the shared model's, so it survives a fold.
        .newChatAffordance(project: newChatProject, isPresented: newChatBinding)
    }

    /// One tab's page: tab bar visibility, and the error bubble resting above the tab bar (a tab's
    /// safe area already excludes the bar, wherever the system put it).
    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .hidesTabBar(hidesTabBar)
            .errorBubble()
    }
}

private extension View {
    /// Take the system tab bar away (animated by the system with the push / composer) or leave it to
    /// the system.
    func hidesTabBar(_ hidden: Bool) -> some View {
        toolbarVisibility(hidden ? .hidden : .automatic, for: .tabBar)
    }

    /// The tab bar recedes while a page scrolls down and returns on the way back up (iOS 26+).
    @ViewBuilder
    func minimizesTabBarOnScroll() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }
}

// MARK: - Regular (iPad sidebar + detail, open Duo)

/// The Mac's information architecture on iPad: a two-column `NavigationSplitView` whose leading
/// column carries the destinations + the project→session tree, and whose detail is the selected
/// session (or a destination view). Selection, the Sessions stack and the column visibility live in
/// the shared `NavigationModel` — the detail is keyed by session id so switching one session for
/// another fires `open`/`closeOpen` exactly as a push/pop would, and a flip from the compact shell
/// lands here on the SAME chat (the model's `sidebarSelection`), not on Home.
///
/// The sidebar is user-collapsible (the system's sidebar button), and a chat's side pane can ask
/// the model to collapse it (`NavigationModel.openSidePane`) so the arrangement is sidebar + chat
/// OR chat + pane, never three.
struct SplitRootView: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel

    /// The detail column's width, to tell a docked sidebar (the detail is narrower than the
    /// window) from an overlaid one (the detail spans the window — an open Duo in portrait).
    @State private var detailWidth: CGFloat = 0

    private var sidebarIsOverlay: Bool {
        detailWidth > 0 && nav.containerSize.width > 0
            && detailWidth > nav.containerSize.width - 200
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $nav.sidebarVisibility) {
            SplitSidebar(selection: $nav.sidebarSelection)
                .navigationSplitViewColumnWidth(
                    min: SidebarMetrics.minWidth, ideal: SidebarMetrics.idealWidth,
                    max: SidebarMetrics.maxWidth)
        } detail: {
            SplitDetail()
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: {
                    detailWidth = $0
                }
        }
        .navigationSplitViewStyle(.balanced)
        // A sidebar that overlays the detail (rather than docking beside it) should get out of the
        // way once a destination is picked — the system only does that for its own selection
        // handling, and here it stayed up over the page the user had just chosen.
        .onChange(of: nav.sidebarSelection) { _, _ in
            if sidebarIsOverlay, nav.sidebarVisibility != .detailOnly {
                nav.sidebarVisibility = .detailOnly
            }
        }
        .environment(\.sidebarIsOverlay, sidebarIsOverlay)
        .background { keyboardShortcuts }
        .errorBubble()
    }

    /// Hardware-keyboard shortcuts (Magic Keyboard on iPad), the remote's echo of the Mac's menu
    /// commands: ⌘N new chat, ⌘1–4 jump to a destination, ⌘R refresh. Carried by hidden buttons —
    /// SwiftUI still routes a shortcut to a zero-opacity button that's in the hierarchy.
    private var keyboardShortcuts: some View {
        Group {
            Button("New chat") { nav.beginNewChat() }
                .keyboardShortcut("n", modifiers: .command)
            Button("Home") { nav.section = .home }.keyboardShortcut("1", modifiers: .command)
            Button("Projects") { nav.section = .projects }.keyboardShortcut("2", modifiers: .command)
            Button("To-dos") { nav.section = .todos }.keyboardShortcut("3", modifiers: .command)
            Button("Settings") { nav.section = .settings }.keyboardShortcut("4", modifiers: .command)
            Button("Refresh") { store.refreshSessions() }.keyboardShortcut("r", modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

/// Whether the sidebar is overlaying the detail (an open Duo in portrait) rather than docked beside
/// it. Set by `SplitRootView`; the sidebar reads it so tapping the row that is ALREADY selected —
/// which changes no selection, so nothing else would react — still takes the overlay away.
private struct SidebarIsOverlayKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var sidebarIsOverlay: Bool {
        get { self[SidebarIsOverlayKey.self] }
        set { self[SidebarIsOverlayKey.self] = newValue }
    }
}

/// The leading column: global destinations, then the live sessions grouped under their projects
/// (attention-first within each group), mirroring the Mac sidebar tree. The persistent
/// connection status sits in the footer — one home for it, versus the phone's per-tab inset.
private struct SplitSidebar: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    @Binding var selection: SidebarItem?

    /// Live sessions grouped under their project (dashboard order), with anything whose project
    /// isn't in the dashboard collected into a trailing "Other" group. Attention-first sort.
    private var projectGroups: [(name: String, rows: [WireSessionSummary])] {
        let live = store.liveSessions.sorted(by: StatusStyle.attentionThenRecency)
        var groups: [(name: String, rows: [WireSessionSummary])] = []
        var placed = Set<SessionID>()
        for project in store.dashboard.projects {
            let rows = live.filter { $0.projectID == project.id.rawValue }
            guard !rows.isEmpty else { continue }
            groups.append((project.name, rows))
            rows.forEach { placed.insert($0.sessionID) }
        }
        let orphans = live.filter { !placed.contains($0.sessionID) }
        if !orphans.isEmpty { groups.append(("Other", orphans)) }
        return groups
    }

    /// The destinations, each with its symbol; selecting one fills the detail column.
    private let destinations: [(item: SidebarItem, title: String, symbol: String)] = [
        (.home, "Home", "house"),
        (.projects, "Projects", "folder"),
        (.todos, "To-dos", "checklist"),
        (.settings, "Settings", "gearshape"),
    ]

    var body: some View {
        List(selection: $selection) {
            // The four destinations are one compact row of tiles, not four list rows: they used to
            // take ~230 pt of a 669 pt-tall column before the first session.
            Section {
                SidebarDestinations(destinations: destinations, selection: $selection)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(
                        top: 2, leading: Surface.rowGutter, bottom: 4, trailing: Surface.rowGutter))
            }
            if projectGroups.isEmpty {
                Section {
                    Text(store.connectivity.isLive
                        ? "Start a session from Home or the Mac to see it here."
                        : "Waiting to connect to your mesh…")
                        .font(.callout).foregroundStyle(.secondary)
                        .listRowInsets(.plateRow)
                } header: {
                    SessionSectionHeader(title: "Sessions")
                }
            } else {
                ForEach(projectGroups, id: \.name) { group in
                    Section {
                        ForEach(group.rows, id: \.sessionID) { summary in
                            let item = SidebarItem.session(summary.sessionID)
                            SessionRow(summary: summary, showProjectName: false)
                                .tag(item)
                                .listRowBackground(SessionRowWash(summary: summary, selected: selection == item))
                                .listRowSeparator(.hidden)
                                .listRowInsets(.plateRow)
                                .sessionActions(summary)
                        }
                    } header: {
                        SessionSectionHeader(title: group.name, count: group.rows.count)
                            .padding(.leading, Surface.rowGutter + 2)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .listSectionSpacing(6)
        // Room under the last row so it clears the bottom edge / home indicator comfortably.
        .contentMargins(.bottom, 12, for: .scrollContent)
        // Refresh moved off the (cramped) header onto pull-to-refresh and ⌘R.
        .refreshable { store.refreshSessions() }
        // Every Mac's sessions are merged into this sidebar (mesh P3), so a single host name would
        // misrepresent it — title it for the app.
        .navigationTitle("Nucleic")
        // Leading-aligned in the bar row, not centred between the buttons.
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            // Every item is a Label with a title AND a symbol (text-only items never go vertical),
            // and the primary action is pinned so it is the last thing the overflow menu takes.
            // One action only: with the system's own sidebar toggle beside it, a second button made
            // the header ~60 % buttons at the narrow column widths.
            ToolbarItem(placement: .primaryPinned) {
                Button {
                    nav.beginNewChat()
                } label: {
                    Label("New Chat", systemImage: "square.and.pencil")
                }
                .help("New chat (⌘N)")
                .disabled(!store.canControl)
            }
            .primaryActionPriority()
        }
    }
}

/// The destinations (Home, Projects, To-dos, Settings) as a row of tiles at the top of the sidebar:
/// symbol over a short label, the selected one on the same neutral rounded plate as a selected
/// session with its symbol in the accent. Falls back to two columns at the largest text sizes.
private struct SidebarDestinations: View {
    let destinations: [(item: SidebarItem, title: String, symbol: String)]
    @Binding var selection: SidebarItem?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.sidebarIsOverlay) private var isOverlay
    @EnvironmentObject private var nav: NavigationModel

    var body: some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: 4), count: typeSize >= .xxLarge ? 2 : 4)
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(destinations, id: \.item) { destination in
                let selected = selection == destination.item
                Button {
                    let unchanged = selection == destination.item
                    selection = destination.item
                    // Picking the page that is already showing changes nothing for the split view
                    // to react to; take an overlaid sidebar away here.
                    if unchanged, isOverlay { nav.sidebarVisibility = .detailOnly }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: destination.symbol)
                            .font(.system(size: 19))
                            .frame(height: 24)
                            .foregroundStyle(selected ? Palette.accent : Color.secondary)
                        Text(destination.title)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(selected ? Surface.selectionFill : .clear, in: Surface.row)
                    .contentShape(Surface.row)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(destination.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
    }
}

/// The detail column. A selected session reuses the existing `SessionDetailView` unchanged
/// (it owns its own subscribe/unsubscribe on appear/disappear); it's keyed `.id(sessionID)` so
/// switching sessions remounts and drives that lifecycle. The destination views already embed
/// their own `NavigationStack`, so they're shown directly.
///
/// In landscape, with the sidebar showing, the detail's content is inset from the sidebar edge a
/// comfortable margin (`safeAreaPadding`, so backgrounds stay full-bleed and only content moves).
private struct SplitDetail: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel

    private var leadingGap: CGFloat {
        let landscape = nav.containerSize.width > nav.containerSize.height
        return landscape && nav.sidebarVisibility != .detailOnly ? SidebarMetrics.detailGap : 0
    }

    var body: some View {
        content
            .safeAreaPadding(.leading, leadingGap)
    }

    @ViewBuilder
    private var content: some View {
        switch nav.sidebarSelection {
        case .home:
            HomeView()
        case .projects:
            ProjectsView()
        case .todos:
            TodosView()
        case .settings:
            SettingsView()
        case .session(let id):
            NavigationStack {
                SessionDetailView(sessionID: id)
            }
            .id(id)
        case .none:
            // Sessions tab on compact, nothing picked yet: the list is in the sidebar.
            NavigationStack {
                ContentUnavailableView {
                    Label("Select a chat", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Pick a session from the sidebar, or start a new one.")
                } actions: {
                    if store.canControl {
                        Button { nav.beginNewChat() } label: {
                            Label("New chat", systemImage: "square.and.pencil")
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}
