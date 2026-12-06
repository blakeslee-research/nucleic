import SwiftUI
import HydrangeaProtocol

// MARK: - Shared navigation state
//
// The app has two navigation shells (see `AdaptiveRootView`): a tab shell for compact width and a
// sidebar + detail split for regular width. Folding or unfolding an iPhone Duo flips the width
// class on the SAME scene, which swaps one shell for the other — two separate view trees. So that
// nothing the user was doing is lost, every piece of navigation state lives HERE, in one observable
// model both shells bind to, and the open chat's subscription lifecycle is independent of which
// shell hosts it (see `sessionDidDisappear`).
//
// What maps to what when the shell flips (`setShell`):
//
//   compact (tabs)                              regular (sidebar + detail)
//   ─────────────────────────────────────────   ─────────────────────────────────────────────
//   Home / Projects / Settings tab              sidebar Home / Projects / Settings
//   Sessions tab, chat pushed on top      ⇄     sidebar session selected, chat in the detail
//   Sessions tab, list only                ⇄    "Select a chat" detail, sessions in the sidebar
//   chat pushed from Home or Projects      →    that chat selected in the sidebar (and back as a
//                                                push on the Sessions tab: Back → the list)
//   shared "+" composer open               ⇄    the same composer, on Home (or the project page)
//   (no To-dos tab)                        ←    sidebar To-dos → Home tab
//
// The chat's own @State (scroll position, keyboard focus, half-typed approval answers, sheets)
// lives in the chat view, which is remounted by the flip; the chat's DATA — transcript, wire
// subscription, composer draft — survives because `closeOpen` is deferred and cancelled by the
// remount, and drafts are persisted by the store.

/// Which shell is hosting the app right now. Published down the environment by
/// `AdaptiveRootView` as `\.shellKind`.
enum ShellKind: Equatable {
    /// The tab shell — an iPhone, a closed iPhone Duo, an iPad in Slide Over.
    case compact
    /// The sidebar + detail split — an iPad, an open iPhone Duo.
    case regular
}

private struct ShellKindKey: EnvironmentKey {
    static let defaultValue = ShellKind.compact
}

extension EnvironmentValues {
    var shellKind: ShellKind {
        get { self[ShellKindKey.self] }
        set { self[ShellKindKey.self] = newValue }
    }
}

/// A top-level destination. The compact shell shows `home`, `sessions`, `projects`, `settings` as
/// tabs; the regular shell shows `home`, `projects`, `todos`, `settings` in the sidebar and the
/// sessions as sidebar rows (`sessions` = "a chat is selected" there).
enum AppSection: Hashable {
    case home, sessions, projects, todos, settings
}

/// What the regular shell's sidebar can select.
enum SidebarItem: Hashable {
    case home
    case projects
    case todos
    case settings
    case session(SessionID)
}

/// A push on the Projects stack.
enum ProjectsRoute: Hashable {
    case project(ProjectID)
    case session(SessionID)
}

/// An open new-chat composer: `project == nil` is the project-picker composer (Home / the shared
/// "+"), otherwise the composer is locked to that project (a project page's "+").
struct NewChatRequest: Hashable {
    var project: ProjectID?
}

@MainActor
final class NavigationModel: ObservableObject {
    /// The one instance, shared with the app's `@StateObject` (like `RemoteStore.shared`).
    static let shared = NavigationModel()

    // MARK: Destination state (both shells bind to these)

    /// The selected top-level destination (the selected tab / sidebar row).
    @Published var section: AppSection
    /// Chats pushed on the Home tab's stack (compact only — see `setShell`).
    @Published var homePath: [SessionID] = []
    /// Chats pushed on the Sessions tab's stack. In the regular shell the LAST element is the chat
    /// shown in the detail column (the sidebar selection).
    @Published var sessionsPath: [SessionID] = []
    /// Pushes on the Projects stack (project pages, and chats opened from them in compact).
    @Published var projectsPath: [ProjectsRoute] = []
    /// The open new-chat composer, if any. Hoisted so it survives a shell flip.
    @Published var newChat: NewChatRequest?

    // MARK: Regular-shell chrome

    /// The split view's column visibility — user-collapsible, and remembered across flips.
    @Published var sidebarVisibility: NavigationSplitViewVisibility = .all {
        didSet { sidebarVisibilityChanged(from: oldValue) }
    }

    // MARK: Environment facts

    /// The shell currently hosting the app (set by `setShell`).
    @Published private(set) var shell: ShellKind = .compact
    /// The window's size in whole points, debounced (set by `AdaptiveRootView`).
    @Published private(set) var containerSize: CGSize = .zero
    /// Insets the compact shell's floating bar occupies, for floating UI outside the shell (the
    /// error bubble) to stay clear of. Zero in the regular shell and while the bar is hidden.
    @Published var chromeInsets = EdgeInsets()

    // MARK: Side pane (chat + pane, never three panes)

    /// Whether the chat screen has a side pane open next to the chat.
    @Published private(set) var sidePaneOpen = false
    /// Becomes true when the user reveals the sidebar while a side pane is open: that would make
    /// three panes, so the chat screen should close its pane (then call `closeSidePane()`).
    @Published private(set) var sidePaneShouldClose = false
    private var visibilityBeforeSidePane: NavigationSplitViewVisibility?
    private var applyingSidebarChange = false

    // MARK: Chat lifecycle

    /// How long a chat view's teardown waits before it really closes the session. A remount of the
    /// same chat (the shell flip) cancels it, so the transcript and subscription are never dropped
    /// and re-fetched; a genuine Back closes it a moment later, invisibly.
    static let releaseGrace: Duration = .milliseconds(600)
    /// The longer grace used right after a shell flip: the incoming shell may take a while to mount
    /// the chat again (a loaded device, a debug build, the fold animation), and releasing the
    /// session in that gap wiped the transcript and the open panel. A remount cancels it at once, so
    /// this only ever delays a release that really is a leave — one that happens to follow a flip.
    static let flipReleaseGrace: Duration = .seconds(20)
    private static let flipWindow: TimeInterval = 3
    private var lastShellFlip = Date.distantPast
    private var pendingReleases: [SessionID: Task<Void, Never>] = [:]
    /// How many views for each session are mounted right now. A flip can mount the new chat view
    /// before OR after the old one goes away; counting makes the release depend on "none left", not
    /// on the order SwiftUI happens to run the two `onAppear` / `onDisappear` callbacks in.
    private var mountedChats: [SessionID: Set<Int>] = [:]

    // MARK: Init

    init() {
        let env = ProcessInfo.processInfo.environment
        // Offline UI previews: NUCLEIC_TAB picks the tab, NUCLEIC_DEMO_SESSION opens a chat on the
        // Sessions tab (same variables as before the shared model existed).
        switch Int(env["NUCLEIC_TAB"] ?? "") ?? 0 {
        case 1: section = .sessions
        case 2: section = .projects
        case 3: section = .settings
        case 4: section = .todos  // regular shell only (the compact shell has no To-dos tab)
        default: section = .home
        }
        if let raw = env["NUCLEIC_DEMO_SESSION"], !raw.isEmpty {
            section = .sessions
            sessionsPath = [SessionID(rawValue: raw)]
        }
        // NUCLEIC_SIDEBAR=hidden starts the split with its sidebar collapsed (UI previews).
        if env["NUCLEIC_SIDEBAR"] == "hidden" { sidebarVisibility = .detailOnly }
    }

    // MARK: Compact (tab) view of the state

    /// The compact tab index (Home 0, Sessions 1, Projects 2, Settings 3).
    var tabIndex: Int {
        get {
            switch section {
            case .home, .todos: 0
            case .sessions: 1
            case .projects: 2
            case .settings: 3
            }
        }
        set {
            switch newValue {
            case 1: section = .sessions
            case 2: section = .projects
            case 3: section = .settings
            default: section = .home
            }
        }
    }

    /// The chat the user is looking at in whichever shell, or nil: the top of the current
    /// destination's stack.
    var focusedSession: SessionID? {
        switch section {
        case .home: homePath.last
        case .sessions: sessionsPath.last
        case .projects:
            if case .session(let id)? = projectsPath.last { id } else { nil }
        case .todos, .settings: nil
        }
    }

    /// Whether a chat fills the compact shell right now (the floating tab bar yields to the chat's
    /// own bar). Derived from the stacks, so it flips the instant a back-swipe begins.
    var compactChatPresented: Bool { focusedSession != nil }

    // MARK: Regular (sidebar) view of the state

    /// The sidebar selection, derived from `section` + the Sessions stack. Setting it selects a
    /// destination, or opens a chat in the detail column.
    var sidebarSelection: SidebarItem? {
        get {
            switch section {
            case .home: .home
            case .projects: .projects
            case .todos: .todos
            case .settings: .settings
            case .sessions: sessionsPath.last.map(SidebarItem.session)
            }
        }
        set {
            guard let newValue else { return }
            switch newValue {
            case .home: section = .home
            case .projects: section = .projects
            case .todos: section = .todos
            case .settings: section = .settings
            case .session(let id):
                section = .sessions
                if sessionsPath != [id] { sessionsPath = [id] }
            }
        }
    }

    // MARK: Actions

    /// Open a chat from outside the lists (a notification / Live Activity tap, a deep link).
    /// Compact: jump to the Sessions tab and push it (unless it is already on top). Regular:
    /// select it in the sidebar so it fills the detail column.
    func open(session id: SessionID) {
        section = .sessions
        switch shell {
        case .compact:
            if sessionsPath.last != id { sessionsPath.append(id) }
        case .regular:
            if sessionsPath != [id] { sessionsPath = [id] }
        }
    }

    /// Surface the sessions list with no chat (the Live Activity's "work running" tap): the
    /// Sessions tab on compact, the revealed sidebar on regular.
    func showSessionsList() {
        switch shell {
        case .compact: section = .sessions
        case .regular: sidebarVisibility = .all
        }
    }

    /// Open the new-chat composer, locked to `project` or with the project picker. In the regular
    /// shell this also selects the destination that hosts it (Home, or Projects) — ⌘N, the
    /// sidebar's compose button.
    func beginNewChat(project: ProjectID? = nil) {
        if shell == .regular, project == nil { section = .home }
        newChat = NewChatRequest(project: project)
    }

    /// Dismiss the composer.
    func endNewChat() { newChat = nil }

    // MARK: Shell flips

    /// Called by `AdaptiveRootView` (debounced) just BEFORE it swaps shells, in the same
    /// transaction. Re-expresses the navigation state for the incoming shell (table above), so the
    /// new shell's first render already shows the right thing and nothing mounts twice.
    func setShell(_ kind: ShellKind) {
        guard kind != shell else { return }
        lastShellFlip = Date()
        switch kind {
        case .regular:
            // The chat on screen becomes the sidebar selection. Chats pushed on the Home / Projects
            // stacks are not a thing in the split (rows there select into the sidebar), so those
            // stacks drop their chat pushes — a stale push would otherwise reappear inside the
            // Home or Projects page.
            if let focused = focusedSession, section != .sessions { sessionsPath = [focused] ; section = .sessions }
            homePath = []
            projectsPath.removeAll { if case .session = $0 { true } else { false } }
            // An open composer must land where the split hosts it.
            if let request = newChat {
                if let project = request.project {
                    section = .projects
                    if projectsPath.last != .project(project) { projectsPath = [.project(project)] }
                } else if section != .home {
                    section = .home
                }
            }
        case .compact:
            // There is no To-dos tab; its closest home is Home. Everything else maps one to one:
            // a selected session is the Sessions tab with that chat pushed.
            if section == .todos { section = .home }
            chromeInsets = EdgeInsets()
        }
        // A side pane belongs to the split; leaving it hands the sidebar back.
        if kind == .compact, sidePaneOpen { closeSidePane() }
        shell = kind
    }

    /// The window's size changed (debounced, whole points).
    func updateContainerSize(_ size: CGSize) {
        guard size != containerSize else { return }
        containerSize = size
        // A window too narrow for chat + pane: the pane can no longer stay beside the chat.
        if sidePaneOpen, !hasRoomForSidePane { sidePaneShouldClose = true }
    }

    // MARK: Side pane API (for the chat screen)

    /// Whether the current window has room for a chat AND a side pane next to each other (with the
    /// sidebar collapsed): the regular shell, wide enough per `PaneBudget`. When false, present the
    /// pane as a sheet instead. Measured from the window, never from a device size.
    var hasRoomForSidePane: Bool {
        shell == .regular && PaneBudget.fitsSidePane(containerWidth: containerSize.width)
    }

    /// Call when a side pane is about to open next to the chat. Collapses the sidebar (remembering
    /// how it was) so the layout is chat + pane, never three panes. Returns false — doing
    /// nothing — when there is no room (`hasRoomForSidePane`); present a sheet then.
    @discardableResult
    func openSidePane() -> Bool {
        guard hasRoomForSidePane else { return false }
        guard !sidePaneOpen else { return true }
        visibilityBeforeSidePane = sidebarVisibility
        sidePaneOpen = true
        sidePaneShouldClose = false
        setSidebarVisibility(.detailOnly)
        return true
    }

    /// Call when the side pane closes (or `sidePaneShouldClose` turned true). Restores the sidebar
    /// to how it was before the pane opened, unless the user has since changed it themselves.
    func closeSidePane() {
        guard sidePaneOpen else { return }
        sidePaneOpen = false
        sidePaneShouldClose = false
        if let restore = visibilityBeforeSidePane, sidebarVisibility == .detailOnly {
            setSidebarVisibility(restore)
        }
        visibilityBeforeSidePane = nil
    }

    private func setSidebarVisibility(_ visibility: NavigationSplitViewVisibility) {
        applyingSidebarChange = true
        sidebarVisibility = visibility
        applyingSidebarChange = false
    }

    private func sidebarVisibilityChanged(from old: NavigationSplitViewVisibility) {
        guard !applyingSidebarChange, sidePaneOpen, sidebarVisibility != .detailOnly else { return }
        // The user revealed the sidebar next to an open pane: three panes. Ask the pane to go.
        sidePaneShouldClose = true
    }

    // MARK: Chat lifecycle (called by SessionDetailView)

    /// A chat view appeared. Cancels a pending release of the same session — the new mount is the
    /// old one's replacement (shell flip), so its subscription must stay.
    func sessionDidAppear(_ id: SessionID, token: Int) {
        mountedChats[id, default: []].insert(token)
        pendingReleases.removeValue(forKey: id)?.cancel()
    }

    /// A chat view disappeared. Closes the session after `releaseGrace` unless a view for the same
    /// session appears first (or one already has — a flip may mount the new view before the old one
    /// goes). `token` is the view's claim from `RemoteStore.open`, so a stale teardown still can't
    /// wipe a newer owner's state.
    func sessionDidDisappear(_ id: SessionID, token: Int, store: RemoteStore) {
        mountedChats[id]?.remove(token)
        if mountedChats[id]?.isEmpty == true { mountedChats[id] = nil }
        // Another mount of the same chat is already up (the replacement arrived first).
        guard mountedChats[id] == nil else { return }
        pendingReleases[id]?.cancel()
        // Right after a shell flip the replacement view can be slow to mount; wait much longer.
        let grace = Date().timeIntervalSince(lastShellFlip) < Self.flipWindow
            ? Self.flipReleaseGrace : Self.releaseGrace
        pendingReleases[id] = Task { [weak self, weak store] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.pendingReleases[id] = nil
            // A genuine leave (no remount took over): the chat's presented panels, pane state and
            // hoisted view state go with it, so re-entering the chat later starts clean.
            self?.releaseChatState(id)
            store?.closeOpen(id, token: token)
        }
    }

    // MARK: Chat presentations (sheets, side pane, covers)

    /// Panels a chat presents. Their visibility lives here, not in the chat view's @State, so a
    /// panel that is up when the shell flips is still up afterwards — and so ONE value decides
    /// whether it shows as a sheet (narrow windows) or beside the chat (wide windows): a panel
    /// opened on a closed Duo moves beside the chat on unfold, and back to a sheet on fold, with
    /// nothing re-opened.
    enum ChatPanel: Hashable {
        case diff, shell, screen, files, terminal, workers, plan, pullRequest, rename
        case integrate, discard

        /// Whether this panel can open in the side pane (next to the transcript) on a window with
        /// room. The interactive tools (Shell, Terminal, VM screen), prompts and dialogs stay
        /// sheets / a cover.
        var isPaneEligible: Bool {
            switch self {
            case .diff, .files, .plan, .workers, .pullRequest: true
            case .shell, .screen, .terminal, .rename, .integrate, .discard: false
            }
        }
    }
    @Published private var presentedPanels: Set<PanelKey> = []
    /// Sessions whose side pane is shown full width (the chat is hidden behind it).
    @Published private var expandedPanes: Set<SessionID> = []

    private struct PanelKey: Hashable {
        let session: SessionID
        let panel: ChatPanel
    }

    /// A binding to "is `panel` presented for `session`" — a drop-in for the chat's
    /// `@State private var showDiff` flags. Opening a pane-eligible panel closes the other
    /// pane-eligible one (there is one pane, never two).
    func panel(_ panel: ChatPanel, for session: SessionID) -> Binding<Bool> {
        let key = PanelKey(session: session, panel: panel)
        return Binding(
            get: { [weak self] in self?.presentedPanels.contains(key) ?? false },
            set: { [weak self] on in
                guard let self else { return }
                if on {
                    if panel.isPaneEligible {
                        presentedPanels = presentedPanels.filter {
                            $0.session != session || !$0.panel.isPaneEligible
                        }
                    }
                    presentedPanels.insert(key)
                } else {
                    presentedPanels.remove(key)
                }
            })
    }

    /// The pane-eligible panel currently presented for `session` (shown beside the chat or as a
    /// sheet, depending on `hasRoomForSidePane`), if any.
    func activePanePanel(for session: SessionID) -> ChatPanel? {
        presentedPanels.first { $0.session == session && $0.panel.isPaneEligible }?.panel
    }

    /// "The side pane is full width" for `session` — the single side-by-side ⇄ full-screen toggle.
    func paneExpanded(for session: SessionID) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.expandedPanes.contains(session) ?? false },
            set: { [weak self] on in
                if on { self?.expandedPanes.insert(session) } else { self?.expandedPanes.remove(session) }
            })
    }

    /// Drop everything a chat held while it was on screen.
    private func releaseChatState(_ id: SessionID) {
        presentedPanels = presentedPanels.filter { $0.session != id }
        expandedPanes.remove(id)
        ChatViewStateStore.shared.discard(id)
        // A side pane belongs to a chat; with no pane panel left anywhere, hand the sidebar back.
        if sidePaneOpen, !presentedPanels.contains(where: { $0.panel.isPaneEligible }) {
            closeSidePane()
        }
    }
}

// MARK: - Session links

/// A row that opens a chat, in whichever shell is up. Compact: a value `NavigationLink` pushing
/// `compactValue` on the surrounding stack (whose path the shared model owns). Regular: a button
/// that selects the chat in the sidebar so it fills the detail column — chats never push inside
/// Home / Projects there.
struct SessionLink<Value: Hashable, Label: View>: View {
    @EnvironmentObject private var nav: NavigationModel
    @Environment(\.shellKind) private var shell
    let sessionID: SessionID
    let compactValue: Value
    @ViewBuilder let label: () -> Label

    var body: some View {
        if shell == .regular {
            Button { nav.open(session: sessionID) } label: { label() }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
        } else {
            NavigationLink(value: compactValue) { label() }
        }
    }
}
