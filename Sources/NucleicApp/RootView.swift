import SwiftUI
import AppKit
import Combine
import NucleicCore
import NucleicProjection
import HydrangeaContinuity

/// Sidebar (projects → sessions) + detail, the macOS information architecture
/// from UX_MACOS.
struct RootView: View {
    @Environment(AppStore.self) private var store
    /// Suppresses the sidebar tab crossfade when the user has asked the system for less motion.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingAddProject = false
    /// Whether the open chat's VM is up, derived by `applyAutoVMMonitor`. Cached so docked-monitor
    /// triggers can re-decide immediately instead of waiting for the next registry event.
    @State private var openSessionHasVM = false
    /// The last VM-registry snapshot seen from `AppStore.macVMChanges()` (or the backstop poll).
    /// Cached so the non-registry triggers — chat switches, settings flips, a PiP fan pick — can
    /// re-derive the monitor state immediately without an actor round-trip; the stream itself only
    /// fires on real VM transitions. Not read by `body`.
    @State private var lastKnownRunningVMs: [MacVMEntry] = []
    /// The session whose running guest is assigned to the featured (top) PiP window. This is intentionally
    /// independent of openSession: it remains cached while its owner is selected (and the PiP is
    /// hidden), then appears immediately when the user switches to another session.
    @State private var pictureInPictureVMSession: Session?
    /// The ordered background sessions with running guests (featured first) that the PiP stack fans out
    /// to on hover. Resolved from `AppStore.pictureInPictureVMSessionIDs` each derivation pass and cached
    /// so the event-driven `syncPictureInPictureMonitor` calls can reuse it without re-resolving.
    @State private var pictureInPictureVMCandidates: [Session] = []
    /// The sidebar omnisearch text. When non-empty it filters, in place, whatever the selected
    /// sidebar tab shows — the Sessions tab's recents/project rows (plus a "To-dos" results
    /// group), or the Control tab's VMs, containers, locks, and activity. Empty = no filtering.
    @State private var searchText = ""
    @State private var renamingProject: Project?
    @State private var renameProjectDraft = ""
    @State private var deletingProject: Project?
    /// The sidebar session row whose "Rename" alert is open (nil = none), plus its draft text.
    @State private var renamingSession: SessionSummary?
    /// The project whose "Convert to Nucleic Control…" sheet is open (nil = none).
    @State private var convertingProject: Project?
    /// Global panel-layout state (left/right/bottom panels around the chat), shared
    /// by every open chat. Owned one level up, by the scene, because the window's own
    /// minimum width depends on which side columns are docked (see `PanelWidthPolicy`)
    /// and `.frame(minWidth:)` has to be applied outside this view to reach the window.
    @Environment(PanelLayoutStore.self) private var panels
    /// Shared "open file" selection, written by Files panels and read by Editor
    /// panels so clicking a file opens it in the editor.
    @State private var fileSelection = FileSelectionStore()
    /// Channel for programmatically typing a one-shot command into the open chat's terminal.
    /// Claude authentication now uses the native credential broker instead.
    @State private var terminalCommands = TerminalCommandBus()
    /// Shared editing buffer for the Editor pane, so its header controls and body
    /// drive the same state.
    @State private var editor = EditorModel()
    /// Owns the AppKit sidebar item so the column opens/closes only on our toggle,
    /// never on its own when the window resizes (see `SidebarColumnController`).
    @State private var sidebarColumn = SidebarColumnController()
    /// Projects whose "Archived" group is expanded. Tracked here (rather than a
    /// `DisclosureGroup`) so the chevron aligns with the session rows' leading edge.
    @State private var expandedArchive: Set<Project.ID> = []
    /// Whether the cross-project Recent pseudo-project is expanded in the Sessions tab.
    @State private var recentsExpanded = true
    /// Whether the "Archived Projects" group at the bottom of the sidebar is expanded.
    @State private var archivedProjectsExpanded = false
    /// Projects collapsed down to their top `collapsedSessionLimit` chats (favorites +
    /// most-recent). A "Show N more" footer toggles membership; absent ⇒ all chats shown.
    @State private var collapsedProjects: Set<Project.ID> = []
    /// Advances the collapsed-project Done grace checks even when no session event happens at the
    /// expiry boundary. Minute precision matches the deliberately approximate 30-minute window.
    @State private var sidebarCollapseNow = Date()
    private let sidebarCollapseTicker = Timer.publish(
        every: 60, on: .main, in: .common).autoconnect()
    /// Projects whose nvrsion trunk is mid-promotion from the sidebar integrate button —
    /// drives that button's spinner and disabled state so a double-tap can't double-promote.
    @State private var promotingProjects: Set<Project.ID> = []
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue
    @AppStorage(UltraGlass.enabledKey) private var ultraGlass = false
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(HighContrast.enabledKey) private var highContrast = false
    /// Which of the three tabs owns the sidebar column — Sessions (default), Version, or Control.
    /// Driven by `SidebarModeSwitcher` and persisted, so the column comes back where it was left.
    /// Stored as the raw string; `sidebarMode` below tolerates a value this build doesn't know.
    @AppStorage("nucleic.sidebar.mode") private var sidebarModeRaw = SidebarMode.sessions.rawValue

    /// The selected tab, falling back to Sessions for an unrecognized stored value (a mode this
    /// build has dropped, or one written by a newer build).
    private var sidebarMode: SidebarMode { SidebarMode(rawValue: sidebarModeRaw) ?? .sessions }

    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .dark }
    private var textSize: AppTextSize { AppTextSize(rawValue: textSizeRaw) ?? .medium }
    private var palette: AppPalette {
        // Lavender accent only while operating inside a Nucleic Control project; teal otherwise.
        // Resolved through `projectSummary` so a Control project on a peer Mac paints the same
        // lavender a local one does (mesh session sync — remote reads as local) — but resolved
        // when the sidebar snapshot is derived (`SidebarWindowContext`), not here: `contextProjectID`
        // reads `openSession` (replaced on every streamed event), `summaries` and, for a peer's
        // project, the whole `projection`, any of which re-ran this view for an unchanged colour.
        let controlled = store.sidebarPresentation.windowContext.contextIsControlled
        return AppPalette.make(ColorVisionMode(rawValue: colorVisionRaw) ?? .standard,
                               controlled: controlled)
    }

    /// The accent palette for a *specific* project's sidebar rows: lavender for a Nucleic
    /// Control project, teal for every other project. The sidebar lists many projects at once,
    /// so its rows can't inherit the globally-active project's `palette` (which would paint
    /// non-control projects lavender whenever a Control project is open) — each project's header
    /// and session rows resolve their own accent from their own control status.
    private func palette(for project: ProjectSummary) -> AppPalette {
        AppPalette.make(ColorVisionMode(rawValue: colorVisionRaw) ?? .standard,
                        controlled: project.isNucleicControlled)
    }

    /// How long AppKit takes to slide a swiped row closed once its action has fired. Generous
    /// against the ~0.25s the settle animation actually runs, since overshooting only delays the
    /// row's departure by a frame or two while undershooting reintroduces the crash below.
    private let swipeSettleDelay: TimeInterval = 0.35

    /// Runs a swipe action's model change *after* AppKit has finished closing the swipe.
    ///
    /// Every swipe action in ``sessionRow`` removes or moves the very row it was invoked on:
    /// Delete drops it, Archive filters it out of `summaries(for:)` and into a group that is
    /// collapsed by default, Favorite re-sorts it up into the pinned block. Firing that straight
    /// from the button lands the table update *inside* the swipe's closing animation, and when
    /// `-[NSTableRowData(AnimationDelegate) animationDidEnd:]` then runs against a row view that
    /// has already been removed or recycled, `_updateActionButtonPositionsForRowView:edge:` throws.
    ///
    /// That throw comes out of a display-link callback with none of our frames on the stack, so it
    /// cannot be wrapped at a call site the way ``GuardedWindowOrdering`` wraps its own; canary
    /// build 975 aborted on it (`nucleic-canary-2026-08-04-223755.ips`). On macOS 27.2 the same
    /// raise arrives per frame through the swipe's `NSAnimation` handler instead (canary 1056).
    /// This delay is no defense there either: a run of full-swipe archives lands each mutation
    /// in the middle of the *next* row's swipe.
    /// ``SidebarSwipeAnimationGuard`` is what makes it survivable, by putting a frame of ours
    /// underneath it — and it has to exist regardless, because a background list update recycles
    /// rows on its own schedule, not ours.
    ///
    /// This stays because not throwing beats catching, and because it reads better besides: the
    /// swipe closes, *then* the row leaves, rather than the row vanishing mid-slide.
    private func afterSwipeDismissal(_ mutate: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + swipeSettleDelay) {
            MainActor.assumeIsolated(mutate)
        }
    }

    var body: some View {
        @Bindable var store = store
        let _ = UIUpdateCounters.hit(.rootBody)
        let _ = UIUpdateCounters.watchRootDependencies(store: store, panels: panels)
        NavigationSplitView {
            VStack(spacing: 0) {
                // An auto-update prompt, pinned above everything when a background check has
                // found an update (invisible otherwise). Stays put while the list scrolls so it
                // can't be missed; click to update and relaunch. See `UpdateSidebarBanner`.
                UpdateSidebarBanner()
                // The omnisearch bar and the tab switcher (Sessions / Version / Control) are
                // pinned here, above the tabs' own scrolling lists — see `sidebarHeader` for why
                // they can't ride inside them.
                sidebarHeader
                sidebarCarousel
            }
            // Back the column with Safari's sidebar material (see `WindowGlassBackground`).
            // Extends through the safe area so the title-bar region above the list is
            // shielded too.
            //
            // The raw material read as a detached slab of desktop blur, so a wash of the
            // theme's sidebar color layers over it, densifying the glass a step to match
            // the weight of the rest of the chrome.
            .background {
                ZStack {
                    WindowGlassBackground()
                    AppTheme.sidebar.opacity(0.55)
                }
                .ignoresSafeArea()
            }
            .background { SidebarColumnConfigurator(controller: sidebarColumn) }
            .navigationTitle("Nucleic")
            // Declare the column's width the same way Settings does, and — crucially — at the
            // *same* number `SidebarColumnController` pins the AppKit split item to.
            //
            // This used to be `.frame(minWidth: 320)`, left over from before the column had a
            // fixed width, and the former disagreement with the pinned width is what ate the header's
            // side padding. A `.frame(minWidth:)` is a hard floor on the *content*: whatever width
            // the column actually is, the sidebar's VStack still laid itself out at 320 and hung
            // 7pt past each edge, so `sidebarHeader`'s 8pt inset rendered as 1. It came and went
            // with window resizes because the two owners of the column's width take turns — SwiftUI
            // asks for its own width during a layout pass, `lockCollapse()` puts it back to the
            // pinned width on every `didResize` — so the column visibly narrowed and the overhang
            // appeared with it.
            //
            // `.navigationSplitViewColumnWidth` sets the *column's* min/ideal/max instead of
            // flooring the content, so the header is always offered exactly the width it has to
            // draw in and its padding can't be overrun at any window size.
            .navigationSplitViewColumnWidth(
                min: sidebarColumn.fixedWidth,
                ideal: sidebarColumn.fixedWidth,
                max: sidebarColumn.fixedWidth)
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
                    // Fleet activity (mesh casting): the merged cross-host feed with an
                    // unread badge; rows deep-link to their session, local or remote.
                    ActivityFeedBell()
                }
            }
        } detail: {
            VStack(spacing: 0) {
                // Pre-prod warning header (red dev / blue beta / gold rc). Scoped to the
                // detail pane so the area above the sidebar keeps the plain window chrome;
                // renders nothing on a shipping release.
                BuildBanner()
                // Persistent while a newer build has advanced the shared data root: this build
                // reads everything but writes nothing. Styled as BuildBanner's sibling strip — a
                // plain translucent tint under the toolbar glass, white text — in a deep amber so
                // it never reads as a channel color.
                if let notice = store.dataRootReadOnlyNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 15, weight: .heavy))
                        Text(notice)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                        Spacer(minLength: 12)
                        Text("READ-ONLY")
                            .font(.caption2.weight(.heavy))
                            .tracking(0.9)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.16), in: .capsule)
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background(Color(red: 0.70, green: 0.36, blue: 0.04).opacity(0.88))
                    .help(notice)
                    .accessibilityElement(children: .combine)
                }
                // H3 round 6e (E5): two more standing strips in the same style (`GitRecoveryListView.swift`): the
                // damaged list of folders that agents can write (until the user removes the set-aside file and
                // relaunches), and interrupted git operations awaiting the user (with the list behind "Review").
                RememberedRootsDamagedStrip()
                GitRecoveryStrip()
                HostGitNoticeStrip()
                OriginPinStrip()
                // The pane's page switch reads the selection and, for a project page, the project
                // lookups (`projectSummary` walks the projection and the peers). It is its own
                // view so those reads re-run only it, not this whole window.
                RootDetailContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // Extend the pane's fill through the safe area so the title-bar region above
            // the content is backed too — mirroring the sidebar's glass. Without this the
            // detail glass stops at the safe-area inset, leaving the strip under the unified
            // toolbar (where the header sits) over the bare non-opaque window: in Full Glass
            // the header then read as low-opacity desktop with no blur instead of the glass.
            .background { DetailSurface().ignoresSafeArea() }
            // Transient error bubble (e.g. "Autoship failed: …"). Scoped to the detail
            // pane so it centers over the chat interface, not the full window width.
            .overlay(alignment: .bottom) {
                if let error = store.lastError {
                    let target = store.lastErrorSessionID
                    // A benign note (e.g. "nothing to promote") is informational, not a failure —
                    // paint it green so the red styling doesn't make a clean result look like a problem.
                    let bubble: Color = store.lastErrorIsBenign ? .green : .red
                    Text(error)
                        .font(.caption).padding(8)
                        .background(bubble.opacity(0.85), in: .rect(cornerRadius: 8))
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
            .sheet(isPresented: Bindable(store.hostGitNoticeHistory).listPresented) { HostGitNoticeListSheet() }
            .sheet(isPresented: $showingAddProject) { AddProjectSheet() }
            .sheet(isPresented: $store.quickTodoPresented) { QuickTodoSheet() }
            .sheet(item: $store.editingTodoID) { EditTodoSheet(todoID: $0) }
            .sheet(item: $convertingProject) { ConvertToControlSheet(project: $0) }
            .sheet(item: OriginPinText.binding(store, presenter: .window)) { OriginPinSheet(request: $0) }
        }
        // The floating ⌘N/⌘⇧N composer — an in-window overlay, deliberately not a sheet (see
        // `NewChatComposerOverlay` for why the sheet presentations kept failing). Attached to
        // the split-view root so its veil dims the sidebar and detail pane together, the way
        // the sheet presentation used to read.
        .modifier(NewChatComposerPresenter())
        .onReceive(sidebarCollapseTicker) { now in
            // Only a collapsed project reads the clock (its Done-grace check), so with none
            // collapsed the write would re-run this window and the sidebar tree for nothing. The
            // clock is refreshed when a project collapses (`collapseToggle`).
            guard !collapsedProjects.isEmpty else { return }
            UIUpdateCounters.hit(.rootDepTick)
            sidebarCollapseNow = now
        }
        // Pin the unified toolbar's background so it never falls through to the clear
        // host window. Full Glass keeps the system toolbar material; with Full Glass off,
        // explicitly paint the opaque app surface to match the detail pane below it.
        // Settings toggles ("Automatically open VM monitors" / "Float VM monitors in Picture in
        // Picture") are plain UserDefaults, so re-derive from the cached registry when defaults
        // change. Noisy but cheap: the derivation is pure and assigns nothing when unchanged.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            Task { await applyAutoVMMonitor(running: lastKnownRunningVMs) }
        }
        // The user promoted a fanned PiP card — re-derive so the candidate ordering (featured
        // first) catches up with the controller's optimistic swap.
        .onChange(of: VMMonitorPiPState.shared.userFeaturedSessionID) { _, _ in
            Task { await applyAutoVMMonitor(running: lastKnownRunningVMs) }
        }
        // The PiP yields to a foreground docked monitor, so re-decide the moment either half of that
        // changes rather than up to two seconds later: Nucleic coming forward should retract the PiP
        // instantly, and sending it to the back should float it right away.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            syncPictureInPictureMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            syncPictureInPictureMonitor()
        }
        .onChange(of: panels.hasVMMonitor) { syncPictureInPictureMonitor() }
        .onChange(of: store.openSessionID) {
            // Switching chats retires the previous chat's "I closed this" — the new chat gets the
            // monitor its own VM is due — then re-derives against the cached registry right away
            // (the change stream fires on VM transitions, not on chat switches).
            panels.resetVMMonitorDismissal()
            syncPictureInPictureMonitor()
            Task { await applyAutoVMMonitor(running: lastKnownRunningVMs) }
        }
        // The Workers panel follows the chat: hidden while the open one has no workers to list,
        // put back when the user returns to one that does. Keyed on the *predicate* rather than on
        // the session id so it also covers a fan-out starting in the chat you're already in, and
        // stays put when both chats have workers.
        //
        // A modifier of its own, not an `.onChange` here: `openSessionHasWorkers` resolves through
        // the published `projection`, so reading it in this body re-ran the whole window — and the
        // sidebar tree under it — on every fold. In `WorkersPanelFollower` it re-runs only that.
        .modifier(WorkersPanelFollower())
        // The Control tab's systems poll only needs to run while that tab is actually on screen —
        // gate it on the persisted sidebar mode, firing once at appear too so a launch straight
        // into Control starts the poll immediately rather than waiting for the next tab switch.
        .onChange(of: sidebarModeRaw, initial: true) { _, newValue in
            store.setSystemsObserved(SidebarMode(rawValue: newValue) == .control)
        }
        // A live search draws every project's matching archived chats, so the snapshot derives
        // their rows for as long as it lasts (`SidebarArchiveDemand`).
        .onChange(of: SearchQuery(searchText).isEmpty, initial: true) { _, isEmpty in
            store.setSidebarSearchLive(!isEmpty)
        }
        // The demand is the store's, the expansion and query are this window's: closing the window
        // mid-search must not leave every fold building archived rows for nobody.
        .onDisappear { store.resetSidebarArchiveDemand() }
        .modifier(WindowToolbarSurface(fullGlass: ultraGlass))
        // …and re-render the glass when it goes dormant on occlusion / app idle, which
        // pinning the background alone doesn't prevent (see `ToolbarGlassKeeper`).
        .background { ToolbarGlassKeeper() }
        // Make the window itself non-opaque so the sidebar's behind-window glass material
        // samples the desktop, not the window's own content. Without this the main window
        // stays opaque (the detail pane paints a full-bleed `AppTheme.background`), so the
        // sidebar material has nothing behind it to blur and renders as a flat/opaque fill
        // that smears in the adjacent BuildBanner color. The Settings window has no such
        // opaque fill, which is why its identical sidebar material reads as clear glass.
        .background { WindowTranslucencyConfigurator() }
        // Keep the window an ordinary window — level `.normal`, no panel-style collection
        // behaviors — so it always goes behind whatever the user clicks, and never paints over
        // the Dock or an open menu-bar menu (see `MainWindowLevelGuard`).
        .background { MainWindowLevelGuard() }
        // A bannered (non-release) build tints the whole unified toolbar, so recolor the AppKit
        // title that sits in it — the toolbar buttons handle themselves via `.channelBannerHeader()`.
        .background { WindowTitleTint(title: windowTitle) }
        .preferredColorScheme(appearance.colorScheme)
        // High Contrast can't ride the appearance the way the theme does (see ``HighContrast``), so
        // re-key the tree to make every dynamic-color provider resolve again. Routing the flag
        // through `HighContrast.sync` rather than reading it separately is what keeps the switch
        // and the screen in agreement: the value that rebuilds the tree *is* the value the
        // providers read while it resolves, so there is no ordering left to lose.
        .id(HighContrast.sync(highContrast))
        // Keep the "Automatically open VM monitors" watcher live for the whole window: it docks the
        // VM Monitor in the right column while the open chat has a VM up and retracts it when the open
        // chat has none. Event-driven (plan item 7, docs/MAIN_THREAD_PERFORMANCE_PLAN.md): VM
        // boots/shutdowns arrive on the engine's registry change stream; chat switches, settings
        // flips, and PiP fan picks re-derive via the triggers below; and a slow reconciliation task
        // remains as a defensive backstop.
        //
        // Attached *outside* the `.id` above deliberately: inside it, flipping High Contrast changed
        // the subtree's identity and so cancelled and restarted both of these, which is neither
        // free nor wanted — the watcher's lifetime is the window's, not the color scheme's.
        .task { await watchAutoVMMonitor() }
        .task { await reconcileAutoVMMonitor() }
        // Soften the default near-black used by unstyled labels and sidebar titles in light mode.
        // Explicit semantic/categorical foreground styles below still take precedence.
        .foregroundStyle(AppTheme.defaultText)
        .dynamicTypeSize(textSize.dynamicTypeSize)
        .tint(palette.accent)
        .environment(fileSelection)
        .environment(terminalCommands)
        .environment(editor)
        .environment(\.appPalette, palette)
        // App-level: the conflicting agent may not be the foreground session, so the
        // prompt isn't scoped to the open chat. `pendingConflict` is private(set), hence
        // a read-only isPresented binding; the content reads the live head of the queue.
        .sheet(isPresented: .init(
            get: { store.pendingConflict != nil }, set: { _ in })
        ) {
            if let prompt = store.pendingConflict { ConflictSheet(prompt: prompt) }
        }
        .presentsPairingRequests()
        // §5.1 key delivery: asked only when no host could take a dispatch without it. Dismissing
        // declines, and the dispatch proceeds without that Mac.
        .alert(
            "Share “\(store.projectKeySharingRequest?.projectName ?? "")” with \(store.projectKeySharingRequest?.deviceName ?? "that Mac")?",
            isPresented: .init(
                get: { store.projectKeySharingRequest != nil },
                set: { if !$0, store.projectKeySharingRequest != nil { store.answerProjectKeySharing(.decline) } })
        ) {
            Button("Allow for This Project") { store.answerProjectKeySharing(.thisProject) }
            Button("Allow All Projects") { store.answerProjectKeySharing(.allProjects) }
            Button("Don't Allow", role: .cancel) { store.answerProjectKeySharing(.decline) }
        } message: {
            Text("That Mac can rebuild this project from the mesh if this Mac sends it the project's encryption key. It keeps the key but never backs it up to its own iCloud Keychain or passes it on. You can change this in Remote Access.")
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
        .sheet(item: $renamingSession) { summary in
            RenameChatSheet(
                initialTitle: summary.title,
                onRename: { title in
                    Task { await store.renameSession(summary, to: title) }
                    renamingSession = nil
                },
                onCancel: { renamingSession = nil })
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
            if deletingProject?.isNucleicControlled == true {
                Text("Removes the project and all its chats, worktrees, and branches. Because this is a Nucleic Control project, its files are permanently deleted from disk.")
            } else {
                Text("Removes the project and all its chats, worktrees, and branches. Your repository itself is not affected.")
            }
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

    /// Select `newMode`. Just the assignment: the column's slide to that tab is driven entirely by
    /// `sidebarCarousel`, which animates its offset off this value changing. Nothing to sequence
    /// here, and nothing to undo if a second tab is tapped mid-slide — the offset simply retargets.
    private func selectMode(_ newMode: SidebarMode) {
        guard newMode != sidebarMode else { return }
        sidebarModeRaw = newMode.rawValue
    }

    /// The **Sessions** tab: a collapsible cross-project Recent pseudo-project, then the
    /// per-project chat tree.
    /// Rows flow straight into this tab's `tabList(_:)` List — no wrapper view, no nested scroll —
    /// so they keep their swipe actions and the flush-edge `.sidebar` layout.
    @ViewBuilder
    private var sessionsTab: some View {
        if store.localSessionsLoaded {
            loadedSessionsTab
        } else {
            // Until launch hydration publishes this Mac's chats, an empty tree would read as every
            // chat having been wiped. Say what's happening instead.
            hydrangeaConnectingRow
        }
    }

    private var hydrangeaConnectingRow: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Connecting to Hydrangea…")
                .font(.callout)
                .foregroundStyle(AppTheme.softText)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
        .sidebarPlainRow()
        .id("recents.connecting")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connecting to Hydrangea")
    }

    @ViewBuilder
    private var loadedSessionsTab: some View {
        let query = SearchQuery(searchText)
        // The Recent block and the project tree read one presentation snapshot (not `projection`):
        // it changes only when something a row draws changes, so a streamed turn's prose events
        // leave this whole tab's body alone.
        let allRecents = store.sidebarPresentation.recents
        let recents = query.isEmpty ? allRecents
            : allRecents.filter { $0.matches(query) }
        // A search forces Recent open, matching the per-project archived disclosure: matching
        // chats must remain visible even if the user previously collapsed the group.
        let showingRecents = recentsExpanded || !query.isEmpty
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                recentsExpanded.toggle()
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Recent")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.softTextDim)
                        .rotationEffect(.degrees(showingRecents ? 90 : 0))
                    Spacer(minLength: 0)
                }
                Text(store.sidebarPresentation.recentsCaption)
                    .font(.caption)
                    .foregroundStyle(AppTheme.softText)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .sidebarPlainRow()
        .id("recents.header")
        if showingRecents {
            // "Recent" pins the most-recently-active chats across every project, each tagged
            // with its project name (see `recentsRow`). Key them by a Recent-specific identity:
            // the same session appears again under its project in this List, and raw SessionIDs
            // would make SwiftUI recycle the wrong row.
            ForEach(recents, id: \.recentsRowID) { row in
                recentsRow(row)
                    .transition(.opacity)
            }
        }
        Rectangle()
            .fill(AppTheme.hairline)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .sidebarPlainRow()
            .id("recents.divider")
        projectTree
    }

    /// The **Version** tab: GitHub projects' pull requests grouped by what they want from you.
    /// Lives in `VersionPanelView` (like the Control tab's panel), which emits its rows straight
    /// into this List.
    @ViewBuilder
    private var versionTab: some View {
        VersionPanelView(query: searchText)
    }

    /// The omnisearch bar and the tab switcher, pinned above the carousel.
    ///
    /// These used to ride as the shared List's first two rows, so they scrolled away with the
    /// content. They can't anymore: each tab now owns its own List (see `sidebarCarousel`), and a
    /// switcher living inside those would slide off-screen during its own transition — the
    /// control you just clicked would be the thing that leaves. So it stays put above them.
    ///
    /// The horizontal inset is applied by hand here (`SidebarRowMetrics.headerInset`). Inside the
    /// List these inherited `safeAreaPadding`, *plus* the `.sidebar` style's own row inset —
    /// matching only the former leaves the header visibly wider than every row below it.
    private var sidebarHeader: some View {
        VStack(spacing: 0) {
            // Typing here filters whichever tab is showing, so the placeholder names what *that*
            // tab searches.
            SearchField(text: $searchText, placeholder: sidebarMode.searchPlaceholder)
                .padding(.top, 8).padding(.bottom, 8)
            SidebarModeSwitcher(
                mode: sidebarMode,
                deadlocked: !store.deadlockedSessions.isEmpty,
                needsAttention: store.needsAttentionBadgeCount
            ) { selectMode($0) }
                .padding(.top, 2).padding(.bottom, 8)
        }
        .padding(.horizontal, SidebarRowMetrics.headerInset)
    }

    /// The three tabs laid out side by side, with one animated offset sliding the column across
    /// them — a carousel, and the whole point of the per-tab Lists.
    ///
    /// The offset is the *only* thing that moves: all three tabs stay mounted, so a swap builds
    /// and destroys nothing and there's no relayout to hitch on. Earlier attempts kept every tab
    /// in one shared List, which left only one tab in existence at a time — a "slide" there could
    /// only be fade out → tear the list down → rebuild → fade in, and the rebuild was the stutter.
    ///
    /// `.animation(_:value:)` rather than `withAnimation`: it compares `sidebarMode` across
    /// renders, so it animates even though that value derives from `@AppStorage`, whose defaults
    /// write republishes outside any transaction `withAnimation` could open. Keying it to
    /// `sidebarMode` alone also leaves column *resizes* unanimated, which is what you want — the
    /// offset must track a drag exactly, not chase it.
    private var sidebarCarousel: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(SidebarMode.allCases) { mode in
                    tabList(mode).frame(width: geo.size.width)
                }
            }
            .offset(x: -CGFloat(sidebarMode.order) * geo.size.width)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: sidebarMode)
        }
        // The two tabs either side of the visible one would otherwise paint across the detail pane.
        .clipped()
    }

    /// One tab's List. Every tab emits its rows directly into its own list here — never into a
    /// nested ScrollView — which is what keeps `.swipeActions` bound and the flush-edge `.sidebar`
    /// layout intact.
    @ViewBuilder
    private func tabList(_ mode: SidebarMode) -> some View {
        // We drive selection manually (tap sets `openSessionID`) and draw our own
        // gray highlight via `.listRowBackground` below, rather than binding
        // `List(selection:)`. On macOS the built-in sidebar selection paints a
        // capsule in the *system* accent color (a saturated blue), which `.tint`
        // cannot override and which drowns out each row's status dot and icons.
        List {
            switch mode {
            case .sessions:
                sessionsTab
            case .version:
                versionTab
            case .control:
                SidebarControlPanel(query: searchText)
            }
        }
        // Pin the sidebar list style: the List used to be the split view's column root
        // (which applied `.sidebar` automatically), but nesting it under the header
        // would otherwise drop it to the default inset style and break the flush-edge,
        // flat-row layout the comments below depend on.
        .listStyle(.sidebar)
        // Inset the row content from the column edges so text/icons aren't flush
        // against the sides. Applied before `.background` so the sidebar fill stays
        // full-bleed — only the scrollable content is padded.
        .safeAreaPadding(.horizontal, SidebarRowMetrics.listSafeAreaInset)
        .scrollContentBackground(.hidden)
        // Kill the list's elastic overscroll: the top rubber-band bounce is a relayout that
        // makes the unified toolbar's Liquid Glass momentarily re-sample the BuildBanner beneath
        // it, flashing the toolbar buttons the banner tint on scroll-up (see the configurator).
        // One of these per tab now — the configurator handles all three scroll views.
        .background { SidebarScrollElasticityConfigurator() }
    }

    /// The Sessions tab's per-project chat tree, below its Recents block: every project on the
    /// mesh with its live chats, then the archived projects. Rows flow into the Sessions tab's
    /// List exactly as before — this is a `@ViewBuilder` split for legibility, not a container.
    @ViewBuilder
    private var projectTree: some View {
        // Everything below that comes from the projection — the project order, each project's
        // active and archived chats already filtered and sorted, the blocked-peer rows — is read
        // from this one snapshot (`AppStore+SidebarPresentation.swift`), which is assigned only
        // when it differs. This closure assembles per-project rows from that pre-sorted data; it
        // no longer resolves pools, sorts or filters by archive state, and reads no `projection`.
        let snapshot = store.sidebarPresentation
        let _ = UIUpdateCounters.hit(.projectTree)
        if snapshot.sections.isEmpty {
            Text("Add a project to begin").foregroundStyle(AppTheme.softText)
        }
        // Flat rows rather than `Section { } header: { }`: the macOS `.sidebar`
        // list style indents everything nested inside a Section (to reserve room
        // for a section collapse triangle), which pushes session titles right
        // until they clip. Rendering the header as a top-level row and the
        // sessions as its siblings keeps them flush to the column edge.
        //
        // One tree for the whole mesh (mesh session sync): `sidebarProjects` interleaves
        // every connected peer Mac's projects with this Mac's, and `summaries(for:)` serves
        // both origins — so a remote project renders through exactly these rows,
        // differentiated only by its header's globe badge. `sessionsSidebarProjects` is that
        // list resequenced by activity: sticky, so projects you're switching between hold
        // their places (`SidebarProjectOrder`). This tab only — the Version tab and the New
        // Chat picker read `sidebarProjects` and stay alphabetical. Rows are
        // keyed origin-qualified (`rowID` / `sidebarRowID`): a moved session's local
        // tombstone and its live twin mirrored back from its new owner share a raw ID,
        // and duplicate `ForEach` IDs make SwiftUI bleed one row's content into the other.
        // A live omnisearch query filters the whole tree: each project shows only its
        // matching chats, and a project with no match at all drops out entirely.
        let query = SearchQuery(searchText)
        let searching = !query.isEmpty
        // A paired Mac too old to serve the unified projection (§10.7): its chats are *not*
        // silently missing from the tree — one row per blocked peer says why, and what to do
        // about it. Hidden under a search, where the tree is a result list rather than the mesh.
        if !searching {
            // A paired Mac that isn't connected contributes no rows. Name it, so its chats read as
            // on their way (or offline) rather than gone.
            ForEach(store.sidebarMeshStatus) { status in
                meshStatusRow(status)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(snapshot.updateRequired) { entry in
                updateRequiredRow(entry)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        ForEach(snapshot.sections, id: \.rowID) { section in
            let project = section.project
            // While the project's repo is relocating, lock the whole block: its
            // sessions gray out and stop responding to taps/swipes.
            let isMoving = store.moveProgress(of: project.id) != nil
            // Each project's rows carry their own accent (lavender only for Control
            // projects) rather than inheriting the globally-active project's palette, so a
            // non-control project's icons stay teal even while a Control project is open.
            let pal = palette(for: project)
            let allSessions = section.active
            let allArchived = section.archived
            // Under a search, filter both live and archived chats to matches; the project
            // header only renders when at least one of either matches.
            let sessions = searching ? allSessions.filter { $0.matches(query) } : allSessions
            let archived = searching ? allArchived.filter { $0.matches(query) } : allArchived
            // The snapshot carries archived *rows* only for an expanded group or a live search
            // (`SidebarArchiveDemand`); the collapsed header's number is the section's own count.
            let archivedCount = searching ? archived.count : section.archivedCount
            if !searching || !sessions.isEmpty || !archived.isEmpty {
                projectHeader(project, isAnySessionRunning: section.isAnySessionRunning)
                    .environment(\.appPalette, pal)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                if sessions.isEmpty && !searching {
                    Text("No active chats").font(.caption).foregroundStyle(AppTheme.softText)
                }
                // Collapsed projects show only their top few chats — plus protected rows: work in
                // flight, unseen completions, and recently acknowledged Done chats (see
                // `sidebarCollapsedRows`). The footer toggles it; search shows every match.
                let isCollapsed = !searching && collapsedProjects.contains(project.id)
                let visibleSessions = isCollapsed
                    ? AppStore.sidebarCollapsedRows(
                        sessions, limit: collapsedSessionLimit, now: sidebarCollapseNow)
                    : sessions
                ForEach(visibleSessions, id: \.rowID) { row in
                    sessionRow(row)
                        .environment(\.appPalette, pal)
                        .opacity(isMoving ? 0.45 : 1)
                        .disabled(isMoving)
                }
                // Hydrangea chats dispatched from this project that are still waiting for a
                // runner (item 5) — a provisioning row until the real session lands.
                ForEach(store.pendingHydrangeaDispatches.filter { $0.projectID == project.id }) { pending in
                    pendingHydrangeaRow(pending, pal: pal)
                        .environment(\.appPalette, pal)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                // Only worth offering the collapse once there's something hidden by it (and
                // never while searching, when the collapse is overridden). While collapsed
                // that means the *actual* hidden count, which protected chats can drive to zero
                // — then there's nothing left to reveal and the footer goes away with it.
                let hiddenSessions = sessions.count - visibleSessions.count
                if !searching && sessions.count > collapsedSessionLimit
                    && (!isCollapsed || hiddenSessions > 0) {
                    collapseToggle(for: project, hidden: hiddenSessions, collapsed: isCollapsed)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if archivedCount > 0 {
                    archivedHeader(for: project, count: archivedCount)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    // A search forces the archived group open so matching archived chats show.
                    if searching || expandedArchive.contains(project.id) {
                        ForEach(archived, id: \.rowID) { row in
                            sessionRow(row)
                                .environment(\.appPalette, pal)
                                .opacity(isMoving ? 0.45 : 0.7)
                                .disabled(isMoving)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                }
            }
        }
        // The omnisearch "To-dos" results group: matching ideas across every project,
        // shown only while searching (the separate to-do index — text + summary).
        if searching {
            let matchingTodos = store.searchTodos(query)
            if !matchingTodos.isEmpty {
                todoResultsHeader(count: matchingTodos.count)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                ForEach(matchingTodos) { todo in
                    todoResultRow(todo)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
        }
        if !store.archivedProjects.isEmpty {
            archivedProjectsHeader(count: store.archivedProjects.count)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            if archivedProjectsExpanded {
                ForEach(store.archivedProjects) { project in
                    archivedProjectRow(project)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
    }

    /// Window title: the app name on the dashboard, the project name once a chat is
    /// open within a project. Resolved through `projectSummary` so a chat on a peer Mac
    /// titles the window with its project name exactly like a local one.
    ///
    /// Read from the sidebar snapshot (`SidebarWindowContext`), which resolves it when derived: the
    /// open chat's `openSession`, `summaries` and the projection it was read from each change on
    /// every streamed event, and none of those changes the title.
    private var windowTitle: String {
        store.sidebarPresentation.windowContext.title
    }

    /// Drive the auto-opened VM Monitor for the life of the window. When "Automatically open VM
    /// monitors" is on, this docks a monitor in the right column whenever the open chat has a VM up
    /// and retracts it when the open chat has none (or the setting is off). Event-driven (plan
    /// item 7): each registry snapshot streamed from the VM engine — primed with the current state,
    /// then one per boot/readiness/stop/suspend/resume transition — re-derives the monitor and PiP
    /// state; the old 2-second poll is gone. Chat switches, settings flips, and PiP fan picks
    /// re-derive through their own triggers in `body`, and ``reconcileAutoVMMonitor()`` backstops
    /// everything. No-op on unsupported hosts.
    private func watchAutoVMMonitor() async {
        guard store.macVMSupported else { return }
        for await running in await store.macVMChanges() {
            await applyAutoVMMonitor(running: running)
        }
    }

    /// Defensive backstop for the change stream (plan item 7): a slow reconciliation poll that
    /// re-derives the monitor state even if a registry transition somehow failed to emit (or the
    /// stream ended). 30 s — deliberately far off the old 2 s cadence, since routine updates ride
    /// the stream and this exists only to catch drift.
    private func reconcileAutoVMMonitor() async {
        guard store.macVMSupported else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            await applyAutoVMMonitor(running: await store.runningMacVMs())
        }
    }

    /// One derivation pass of the auto-monitor/PiP state from a VM-registry snapshot — the body of
    /// the old 2-second poll, now run per trigger. Observable state is assigned only when the
    /// derived value actually changed (plan item 7), so a no-op trigger (a defaults write, a
    /// backstop tick) never invalidates any view.
    private func applyAutoVMMonitor(running: [MacVMEntry]) async {
        if lastKnownRunningVMs != running { lastKnownRunningVMs = running }
        let runningNames = running.map(\.name)
        let hasVM = openSessionHasRunningVM(in: runningNames)
        if openSessionHasVM != hasVM { openSessionHasVM = hasVM }
        // The user's hand-picked "top" card biases selection until its VM is gone (or its chat is
        // opened), at which point it's cleared and the auto-driver resumes.
        let preferred = VMMonitorPiPState.shared.userFeaturedSessionID
        let candidateIDs = AppStore.pictureInPictureVMSessionIDs(
            runningVMNames: runningNames,
            openSessionID: store.openSessionID,
            preferredSessionID: preferred,
            summaries: store.summaries)
        if let preferred, !candidateIDs.contains(preferred) {
            VMMonitorPiPState.shared.userFeaturedSessionID = nil
        }
        let pipSessionID = AppStore.pictureInPictureVMSessionID(
            runningVMNames: runningNames,
            openSessionID: store.openSessionID,
            currentSessionID: preferred ?? pictureInPictureVMSession?.id,
            summaries: store.summaries)
        if pipSessionID != pictureInPictureVMSession?.id {
            if pipSessionID == store.openSessionID {
                pictureInPictureVMSession = store.openSession
            } else if let pipSessionID {
                pictureInPictureVMSession = await store.liveSnapshot(pipSessionID)?.session
            } else {
                pictureInPictureVMSession = nil
            }
        }
        // Resolve the ordered fan candidates (background VMs, featured first) to Sessions for the
        // hover fan-out. The featured one reuses the just-resolved session; the rest come from each
        // live controller's cheap snapshot.
        var candidates: [Session] = []
        for id in candidateIDs {
            if let featured = pictureInPictureVMSession, featured.id == id {
                candidates.append(featured)
            } else if let session = await store.liveSnapshot(id)?.session {
                candidates.append(session)
            }
        }
        if pictureInPictureVMCandidates != candidates { pictureInPictureVMCandidates = candidates }
        // The docked, in-column monitor (off by default). `autoRevealVMMonitor` respects a monitor
        // the user closed by hand, so the close button isn't fighting this driver.
        if MacVMSettings.autoOpenVMMonitors, hasVM {
            panels.autoRevealVMMonitor()
        } else {
            panels.autoCloseVMMonitor()
        }
        syncPictureInPictureMonitor()
    }

    /// Show or retract the floating Picture-in-Picture monitor (on by default) — the same
    /// follow-the-chat rule as the docked monitor, but hovering above every other window instead of
    /// docking. Read-only, so it never captures the host's mouse or keyboard.
    ///
    /// It yields whenever its owning session is open: that guest is already available in the active
    /// chat, while PiP exists to keep a background session's guest visible. Switching away floats the
    /// cached owner immediately; switching back retracts it. A docked monitor for a different, active
    /// session can remain live alongside the PiP.
    ///
    /// A *suspended* guest stays floated, not retracted: the monitor shows the frozen still it grabbed the
    /// instant it paused under a "Paused" overlay (see ``VMMonitorPanel``), so a suspended VM in the stack
    /// keeps its card rather than yanking the whole PiP away.
    private func syncPictureInPictureMonitor() {
        guard MacVMSettings.pictureInPictureVMMonitors,
              let session = pictureInPictureVMSession,
              session.id != store.openSessionID
        else {
            VMMonitorPiPController.shared.hide()
            return
        }
        // Exclude the featured session from the fan candidates it hands to the controller only if it
        // somehow isn't first; the controller already fans `candidates` minus the featured one.
        VMMonitorPiPController.shared.show(
            session: session, candidates: pictureInPictureVMCandidates, store: store)
    }

    /// Whether the currently open chat has a macOS or Linux VM running right now — the gate for the
    /// auto-opened monitor. False with no chat open (the monitor auto-closes at Home).
    private func openSessionHasRunningVM(in runningNames: [String]) -> Bool {
        guard let sessionID = store.openSessionID else { return false }
        let names = [MacVMManager.vmName(for: sessionID), MacVMManager.linuxVMName(for: sessionID)]
        return runningNames.contains { names.contains($0) }
    }

    /// A move with no real progress (no phase change / download-shrink / copy-growth) for this
    /// long is shown as stalled. Deliberately generous: the pipeline now emits a liveness
    /// heartbeat throughout its opaque phases (iCloud download/conflict scan, bulk copy), so only a
    /// genuinely wedged step goes this long without a single update — a slow-but-working move
    /// shouldn't flicker to "Stalled" and back.
    private let moveStallSeconds: TimeInterval = 45

    /// When a project is collapsed, this many of its top chats (favorites + most-recent, the
    /// order `summaries(for:)` returns) stay visible above the "Show N more" footer — alongside
    /// any in-flight or completion-protected chat that `AppStore.sidebarCollapsedRows` keeps at
    /// its existing rank.
    private let collapsedSessionLimit = 3

    @ViewBuilder
    private func projectHeader(_ project: ProjectSummary, isAnySessionRunning: Bool) -> some View {
        // While a project's repo is relocating it's locked: its open/new-chat buttons are
        // disabled and the name dims, with a "Moving, this may take a while…" tag to the right of
        // the name and a progress bar + liveness/stall indicator + Cancel below.
        let move = store.moveProgress(of: project.id)
        // The full local record behind this header, when the project lives on this Mac — the
        // project-level mutations (rename/convert/archive/delete) act on it. `nil` for a peer
        // Mac's project: those verbs manage this Mac's project *list*, so they stay local-only
        // (the sessions inside a remote project carry the full verb set).
        let localProject = project.isRemote ? nil : store.project(project.id)
        // This project's own accent (lavender only if it's a Control project) — not the
        // globally-active project's, so a non-control project keeps teal even while a Control
        // project is open.
        let pal = palette(for: project)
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
                        // Nucleic Control projects show an atom where a plain sandboxed project
                        // shows the shield.
                        if project.isNucleicControlled {
                            Image(systemName: "atom")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(red: 0.62, green: 0.51, blue: 0.93))
                                .help("\(project.name) is a Nucleic Control project")
                        } else if project.sandboxed {
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(pal.accent)
                                .help("\(project.name) runs sessions in a sandbox container")
                        }
                        // nvrsion projects carry the ∞ badge — the same "nvrsion is on" mark
                        // shown beside the composer in chat — just right of the control symbol.
                        if project.nvrsionActive {
                            Image(systemName: "infinity")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(pal.accent)
                                .help("nvrsion is on for \(project.name) — edits version "
                                    + "continuously in a shared workspace.")
                        }
                        // A project on a peer Mac carries a globe — the *only* mark that
                        // differentiates it from a local project (mesh session sync) — sitting
                        // where the Control/nvrsion badges do.
                        if project.isRemote {
                            Image(systemName: "globe")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.softText)
                                .help("\(project.name) is on \(project.hostLabel ?? "another Mac")"
                                    + " — mirrored live over the mesh")
                        }
                        // While moving, a "this may take a while" tag sits to the right of the
                        // name (and badge) in place of the open-chevron, since the project's
                        // locked and can't be opened.
                        if move == nil {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.softTextDim)
                        } else {
                            Text("Moving, this may take a while…")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(pal.accent)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(move != nil)
                .help(move == nil ? "Open \(project.name)'s overview" : "\(project.name) is moving…")
                .contextMenu {
                    // Project-level mutations act on this Mac's project list, so they apply
                    // only to a local project — a remote header offers none (its sessions
                    // still carry the full menu).
                    if let localProject {
                        Button("Rename…") {
                            afterContextMenuDismissal {
                                renameProjectDraft = localProject.name
                                renamingProject = localProject
                            }
                        }
                        // A controlled repo is already under ~/.nucleic/control/ and can't be moved
                        // or released, so offer the conversion only for non-controlled projects.
                        if !localProject.isNucleicControlled {
                            Button("Convert to Nucleic Control…") {
                                afterContextMenuDismissal { convertingProject = localProject }
                            }
                        }
                        Divider()
                        Button("Archive Project") {
                            Task { await store.setProjectArchived(localProject.id, true) }
                        }
                        Button("Delete Project…", role: .destructive) {
                            afterContextMenuDismissal { deletingProject = localProject }
                        }
                    }
                }
                // Where the per-project "new chat" + used to live. nvrsion projects get a
                // chat-free "Integrate" action here (promote the shared trunk → real branch);
                // every other project leaves this slot empty. Local-only by construction:
                // `nvrsionActive` is carried false for a peer Mac's project (promotion runs
                // against this Mac's trunk checkout).
                if project.nvrsionActive, let localProject {
                    let promoting = promotingProjects.contains(project.id)
                    // Integration squashes the shared trunk into the real branch, so it has to
                    // wait until no chat in this project is mid-turn — promoting under a running
                    // agent would land a half-written trunk.
                    // Carried by the snapshot's section (`SidebarProjectSection.isAnySessionRunning`),
                    // not asked of `summaries` here: that array is rewritten on every transcript
                    // event and subscribed the whole tree to them.
                    let chatsRunning = isAnySessionRunning
                    // When there's landed work waiting on the trunk, this is the live "Integrate"
                    // action (up-arrow). Once everything's promoted and the trunk is back in sync,
                    // it settles into a dimmed checkmark — nothing to integrate, so there's nothing
                    // to press.
                    let pending = store.nvrsionHasPendingIntegration(project.id)
                    // When the trunk has work but the last (auto or manual) integration couldn't
                    // complete — a conflict or a hard failure — the button turns into a red ✗ that
                    // stays clickable for a manual retry once the conflict's resolved on the base branch.
                    let failure = pending ? store.nvrsionIntegrationFailure(project.id) : nil
                    let integrateHelp = !pending
                        ? "\(project.name)'s nvrsion trunk is fully integrated into "
                            + "\(localProject.defaultBranch.value) — nothing to promote."
                        : failure.map { "\($0) (Couldn't integrate automatically.)" }
                            ?? (chatsRunning
                                ? "Finish or stop \(project.name)'s running chats before integrating."
                                : "Integrate \(project.name)'s nvrsion trunk into \(localProject.defaultBranch.value) — "
                                    + "squash the trunk into your real branch as one commit.")
                    Button {
                        Task {
                            promotingProjects.insert(project.id)
                            await store.promoteNvrsionTrunk(project.id)
                            promotingProjects.remove(project.id)
                        }
                    } label: {
                        if promoting {
                            ProgressView().controlSize(.small)
                        } else if failure != nil {
                            Image(systemName: "xmark.circle")
                                .font(.title3)
                                .foregroundStyle(.red)
                        } else if pending {
                            Image(systemName: "arrow.up.to.line")
                                .font(.title3)
                                .foregroundStyle(pal.accent)
                        } else {
                            Image(systemName: "checkmark.circle")
                                .font(.title3)
                                .foregroundStyle(AppTheme.softText)
                        }
                    }
                    .buttonStyle(.plain)
                    // A flagged failure keeps the button live (so the user can retry after resolving),
                    // even though it isn't auto-eligible while a chat runs.
                    .disabled(move != nil || promoting || (chatsRunning && failure == nil) || !pending)
                    .padding(.trailing, 6)
                    .help(integrateHelp)
                }
            }
            if let move {
                // Re-check liveness every 2s (independent of progress events): if no real progress
                // has landed for `moveStallSeconds`, flag the move as stalled — the bar turns amber
                // and a "Stalled" badge replaces the working spinner, so a genuinely wedged move
                // reads apart from a slow-but-working one. While the user is canceling we show a
                // calm "Canceling…" spinner instead (an in-flight step may take a moment to wind
                // down — that's expected, not a stall). Cancel is offered until it's requested.
                TimelineView(.periodic(from: .now, by: 2)) { context in
                    let stalled = !move.canceling
                        && context.date.timeIntervalSince(move.updatedAt) > moveStallSeconds
                    VStack(alignment: .leading, spacing: 2) {
                        ProgressView(value: move.fraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .tint(stalled ? pal.attention : pal.accent)
                        HStack(spacing: 5) {
                            if move.canceling {
                                ProgressView().controlSize(.mini)  // winding down the current step
                            } else if stalled {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(pal.attention)
                                Text("Stalled")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(pal.attention)
                            } else {
                                ProgressView().controlSize(.mini)  // spinning ⇒ actively working
                            }
                            Text(move.phase)
                                .foregroundStyle(AppTheme.softText)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button("Cancel") { store.cancelMove(project.id) }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                                .disabled(move.canceling)
                                .help("Stop this move and leave the original where it is")
                        }
                        .font(.caption2)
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
    private func archivedHeader(for project: ProjectSummary, count: Int) -> some View {
        let isExpanded = expandedArchive.contains(project.id)
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                if isExpanded { expandedArchive.remove(project.id) }
                else { expandedArchive.insert(project.id) }
                // The snapshot derives a project's archived rows only while its group is open;
                // this re-derives synchronously, so the rows arrive in the same transaction.
                store.setSidebarArchiveExpanded(!isExpanded, for: project.id)
            }
        } label: {
            // Chevron sized to sit at the same leading gutter as the session rows'
            // status dot, so the archived group lines up with everything above it.
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.softText)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 8, alignment: .leading)
                Text("Archived (\(count))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.softText)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    /// Footer disclosure that collapses a busy project down to its top `collapsedSessionLimit`
    /// chats (and back). Shown only when there are more chats than that, and — while collapsed —
    /// only while `hidden` chats are actually folded away. Mirrors `archivedHeader`'s
    /// chevron-and-caption styling so it lines up with the session rows above it; the chevron
    /// points up while expanded, right while collapsed.
    @ViewBuilder
    private func collapseToggle(for project: ProjectSummary, hidden: Int, collapsed: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                if collapsed { collapsedProjects.remove(project.id) }
                else {
                    // The minute tick is idle while nothing is collapsed (see `.onReceive` on the
                    // ticker), so the clock the grace check reads may be stale: bring it current.
                    sidebarCollapseNow = Date()
                    collapsedProjects.insert(project.id)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.softText)
                    .rotationEffect(.degrees(collapsed ? 0 : -90))
                    .frame(width: 8, alignment: .leading)
                Text(collapsed ? "Show \(hidden) more" : "Show less")
                    .font(.caption)
                    .foregroundStyle(AppTheme.softText)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    /// Collapsible header for the "Archived Projects" group pinned at the bottom of the
    /// sidebar — mirrors the per-project archived-chats disclosure (`archivedHeader`).
    @ViewBuilder
    private func archivedProjectsHeader(count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) { archivedProjectsExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.softText)
                    .rotationEffect(.degrees(archivedProjectsExpanded ? 90 : 0))
                    .frame(width: 8, alignment: .leading)
                Text("Archived Projects (\(count))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.softText)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    /// A dimmed row for an archived project: its name (plus the control atom), with a
    /// context menu to restore it or delete it outright.
    @ViewBuilder
    private func archivedProjectRow(_ project: Project) -> some View {
        HStack(spacing: 4) {
            Text(project.name)
                .font(.callout.weight(.medium))
                .foregroundStyle(AppTheme.softText)
                .textCase(nil)
            if project.isNucleicControlled {
                Image(systemName: "atom")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color(red: 0.62, green: 0.51, blue: 0.93))
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 3)
        .opacity(0.8)
        .contextMenu {
            Button("Unarchive Project") {
                Task { await store.setProjectArchived(project.id, false) }
            }
            Divider()
            Button("Delete Project…", role: .destructive) {
                afterContextMenuDismissal { deletingProject = project }
            }
        }
    }

    /// Header for the sidebar omnisearch "To-dos" results group — matching ideas across
    /// projects. Mirrors `archivedProjectsHeader`'s caption styling, without a disclosure
    /// (the group only appears while a search matches, so there's nothing to collapse).
    @ViewBuilder
    private func todoResultsHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checklist")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppTheme.softText)
            Text("To-dos (\(count))")
                .font(.caption)
                .foregroundStyle(AppTheme.softText)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    /// One matching to-do in the omnisearch results group: its glanceable summary (or first
    /// line of text), tappable to open the existing edit sheet.
    @ViewBuilder
    private func todoResultRow(_ todo: Todo) -> some View {
        let display: String = {
            if let summary = todo.summary, !summary.isEmpty { return summary }
            return todo.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? todo.text
        }()
        Button {
            store.editingTodoID = todo.id
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "circle")
                    .font(.system(size: 7))
                    .foregroundStyle(AppTheme.softTextDim)
                    .frame(width: 8, alignment: .leading)
                Text(display)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
        .help("Open this to-do")
    }

    /// A Recents-section row: the same `SessionRow` used per-project, but tagged with
    /// its project name as subtext and carrying its own tap/context/swipe handlers.
    /// The row carries its project (resolved through `projectSummary` when the snapshot was
    /// derived), so a recent chat on a peer Mac gets its project name (and control accent)
    /// exactly like a local one. The rollup line above the block is `recentsCaption` on the
    /// snapshot.
    @ViewBuilder
    private func recentsRow(_ row: SidebarSessionPresentation) -> some View {
        let project = row.project
        sessionRow(row, projectName: project?.name)
            // Tag the row with its own project's accent so a recent chat from a non-control
            // project stays teal even when the open project is a Control one.
            .environment(\.appPalette, project.map(palette(for:)) ?? palette)
    }

    /// Whether the hourglass shows. A peer's chat mirrors what its owner published on the row
    /// (`waitingForAccess`), the same way every other mark does; a local chat — and a peer whose
    /// owner predates the field — reads this Mac's own lock queue.
    private func isWaitingForLock(_ summary: SessionSummary, projected: NucleicSessionRow?) -> Bool {
        if summary.hostID != nil, let published = projected?.waitingForAccess { return published }
        return store.sessionsWaitingForAccess.contains(summary.id)
    }

    /// One chat row. The orchestra marker, the projected row behind the summary and the
    /// arrived-by-resuscitation wording are resolved when the snapshot is derived
    /// (`SidebarSessionPresentation`), not looked up here, so building a row reads no projection.
    /// The row is wrapped in an `Equatable` cell keyed by everything it draws or acts on
    /// (`SidebarSessionRowKey`): when a re-evaluation of this builder produces an equal key the
    /// cell's body — and the status dot, title, markers and wash inside it — is not re-run.
    @ViewBuilder
    private func sessionRow(_ row: SidebarSessionPresentation, projectName: String? = nil) -> some View {
        let _ = UIUpdateCounters.hit(.sidebarRowBuild)
        let summary = row.summary
        // A moved-away tombstone (mesh P5) resolves its destination name live from the paired
        // list — so it upgrades from the persisted "another Mac" fallback the moment paired Macs
        // load after a relaunch (`loadSessions` runs before the sync server populates them).
        let movedToName: String? = summary.movedTo.map { moved in
            store.pairedDevices.first { $0.deviceID == moved.deviceID }?.label ?? moved.deviceName
        }
        // Arrived-from provenance (mesh P5): resolve the source Mac's name live from the paired list,
        // falling back to a generic label if it's since been unpaired.
        let arrivedFromName: String? = summary.arrivedFromDeviceID.map { deviceID in
            store.pairedDevices.first { $0.deviceID == deviceID }?.label ?? "another Mac"
        }
        // A session on a peer Mac (mesh session sync) renders through this same row with the
        // same actions — its owner's name feeds the Recents globe marker's tooltip. Verbs
        // dispatch by the summary's own origin (`store.setSessionFavorite(summary, …)` &c.),
        // so the menu below stays one code path for both.
        let remoteHostName: String? = summary.hostID.map { hostID in
            store.pairedDevices.first { $0.deviceID == hostID }?.label ?? "another Mac"
        }
        // The projected row behind this summary — one derivation for the marks below and for the
        // "autoship needs attention" state the context menu offers to clear. Carried by the
        // presentation row (resolved when the snapshot was derived), not looked up in `projection`.
        let projected = row.projected
        let alarmed = projected.map { $0.autoShipFailed == true || $0.autoShipConflict == true }
            ?? (summary.autoShipFailed || summary.autoShipConflict)
        // The selection background lives inside SessionRow (not in
        // `.listRowBackground`) so it travels with the content when swiped —
        // a `.listRowBackground` is anchored to the cell and would stay fixed
        // while `.swipeActions` slides only the row content.
        // Selection is origin-qualified: after a move, the local tombstone and the live twin
        // mirrored from the new owner share a raw id — matching on id alone would paint both.
        let isSelected = store.openSessionID == summary.id && store.openHostID == summary.hostID
        let isWaiting = isWaitingForLock(summary, projected: projected)
        let hostNameForRow = projectName == nil ? nil : remoteHostName
        // B9: a peer's chat whose worktree this Mac keeps a read-only mirror of ("Mirrored
        // here"); live state from the mirror report, so it rides the key, not the presentation.
        let mirroredHerePath = HydrangeaMirroredHereModel.shared.index.treePath(
            for: summary.id, hostID: summary.hostID)
        // The cell is compared on this key alone — the closures below are rebuilt every pass but
        // only read what the key already contains (the row's identity, title, favorite/archived
        // flags, origin and tombstone state), so a stale copy of them acts on the same chat.
        return SidebarEquatableRow(
            key: SidebarSessionRowKey(
                row: row, isSelected: isSelected, isWaitingForLock: isWaiting,
                projectName: projectName, movedToName: movedToName,
                arrivedFromName: arrivedFromName, remoteHostName: hostNameForRow,
                mirroredHerePath: mirroredHerePath),
            content: SessionRow(summary: summary,
                   projected: projected,
                   isSelected: isSelected,
                   isWaitingForLock: isWaiting,
                   projectName: projectName,
                   isOrchestraActive: row.isOrchestraActive,
                   movedToName: movedToName, arrivedFromName: arrivedFromName,
                   arrivedByResuscitation: row.arrivedByResuscitation,
                   remoteHostName: hostNameForRow,
                   mirroredHerePath: mirroredHerePath))
            .equatable()
            .contentShape(Rectangle())
            .onTapGesture { store.openSession(summary) }
            // Starts the mirror-report poll behind `mirroredHerePath` (idempotent).
            .task { store.startMirroredHereTracking() }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .contextMenu {
                // Only names the menu's view. The items — and the store reads behind them
                // (`ownerSupports` / `ownerAccepts` read the peers; `transferDestinations` reads the
                // peers *and* the whole `projection`) — are in `SidebarSessionContextMenu.body`,
                // which SwiftUI runs when the menu is built. `contextMenu`'s content closure is
                // not escaping, so the items used to be built here, for every row, on every pass of
                // this builder, and subscribed the whole sidebar tree to every fold and presence
                // card. Nothing in this closure may read observable state.
                SidebarSessionContextMenu(
                    store: store, summary: summary, alarmed: alarmed,
                    rename: { renamingSession = summary })
            }
            .modifier(SidebarSessionSwipeActions(
                summary: summary,
                favoriteAction: {
                    afterSwipeDismissal {
                        Task { await store.setSessionFavorite(summary, !summary.favorite) }
                    }
                },
                archiveAction: {
                    afterSwipeDismissal {
                        Task { await store.setSessionArchived(summary, !summary.archived) }
                    }
                },
                deleteAction: {
                    afterSwipeDismissal { Task { await store.deleteSession(summary) } }
                }))
    }

    /// A sidebar row for a Hydrangea chat still waiting for a runner (item 5): a globe, the queued
    /// message, and a live provisioning status. Tapping it reopens the provisioning pane.
    @ViewBuilder
    private func pendingHydrangeaRow(_ pending: PendingHydrangeaDispatch, pal: AppPalette) -> some View {
        let isSelected = store.openPendingHydrangea?.id == pending.id
        HStack(spacing: 6) {
            if pending.failure != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9)).foregroundStyle(pal.attention).frame(width: 8, height: 8)
            } else {
                ProgressView().controlSize(.mini).frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(pending.titleLine).lineLimit(1)
                    Image(systemName: "globe")
                        .font(.system(size: 8)).foregroundStyle(AppTheme.softText)
                }
                Text(store.pendingHydrangeaStatus(pending))
                    .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(1)
            }
            Spacer()
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background {
            // Same as SessionRow: drawn to the cell rect so the fill sits inside the
            // right-click ring rather than floating in it (see `SidebarRowMetrics`).
            SidebarRowMetrics.expandToCell(
                RoundedRectangle(cornerRadius: SidebarRowMetrics.highlightCornerRadius,
                                 style: .continuous)
                    .fill(isSelected ? pal.accent.opacity(0.18) : .clear),
                verticalGap: 0
            )
        }
        .contentShape(Rectangle())
        .onTapGesture { store.reopenPendingHydrangea(pending.id) }
        .contextMenu {
            Button(role: .destructive) {
                Task { await store.cancelPendingHydrangea(pending.id) }
            } label: {
                Label("Cancel", systemImage: "xmark.circle")
            }
        }
    }

    /// A paired Mac that isn't connected: "Reconnecting…" with a spinner through the grace window,
    /// then a quiet offline note. Inert, like the update row below.
    @ViewBuilder
    private func meshStatusRow(_ status: SidebarMeshStatusRow) -> some View {
        let text = switch status.state {
        case .reconnecting: "Reconnecting to \(status.label)…"
        case .offline: status.offlineText()
        }
        HStack(spacing: 6) {
            switch status.state {
            case .reconnecting:
                ProgressView().controlSize(.mini).frame(width: 8, height: 8)
            case .offline:
                Image(systemName: "wifi.slash")
                    .font(.system(size: 8)).foregroundStyle(AppTheme.softText)
                    .frame(width: 8, height: 8)
            }
            Text(text)
                .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .contentShape(Rectangle())
        .id("recents.mesh-status.\(status.id)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    /// A paired Mac whose Nucleic is too old to serve the unified projection (§10.7). Its chats
    /// can't be folded into this tree at all — so rather than leave a silent hole, the sidebar
    /// names the Mac and says what unblocks it. Inert: nothing here can be fixed from this side.
    @ViewBuilder
    private func updateRequiredRow(_ entry: NucleicUpdateRequiredEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 9)).foregroundStyle(AppTheme.softText)
                .frame(width: 8, height: 8)
            Text("Update Nucleic on \(entry.hostLabel) to view its chats")
                .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .contentShape(Rectangle())
        .accessibilityLabel("Update Nucleic on \(entry.hostLabel) to view its chats")
    }
}

/// The detail pane's page switch: the open chat, a chat being prepared, a project page, a pull
/// request, or home. Split out of `RootView.body` because the switch reads the selection and, for
/// a project page, `store.project` / `store.projectSummary` — and `projectSummary` walks the whole
/// `projection` and the peers for a project on another Mac. In `RootView.body` any of those
/// re-ran the entire window, sidebar tree included; here they re-run this view.
private struct RootDetailContent: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            if store.openSessionID != nil {
                PaneledChatView()
            } else if let pending = store.openPendingNewChat {
                // A chat sent moments ago whose worktree is still being cut: its shell,
                // put up on the send itself, until the real session lands under it.
                NewChatPreparingView(pending: pending)
            } else if let pending = store.openPendingHydrangea {
                // A Hydrangea chat still waiting for a runner (item 5): live provisioning
                // progress until the real session lands and replaces this view.
                HydrangeaProvisioningView(pending: pending)
            } else if let projectID = store.openProjectID, let project = store.project(projectID) {
                ProjectView(project: project)
            } else if let projectID = store.openProjectID,
                      let summary = store.projectSummary(projectID), summary.isRemote {
                // A project on a peer Mac (mesh session sync): the same overview page,
                // driven by the mirrored summaries instead of local records.
                RemoteProjectView(project: summary)
            } else if let projectID = store.openProjectPullRequests,
                      let project = store.project(projectID) {
                // Every pull request on one project's repo — open, closed, and merged.
                // Ranked above the single-PR page because drilling into a row clears this
                // selection (`openPullRequestDetail(root:number:)`), so the two are never
                // both meaningfully set; a project that has since been removed falls
                // through to whatever else is selected rather than stranding the pane.
                ProjectPullRequestsView(project: project)
            } else if let pull = store.openPullRequestDetail {
                // A pull request opened from the Version tab, as a page rather than the
                // sheet the in-chat chip puts up. Deliberately the *last* branch before
                // home: `openPullRequestDetail(root:number:)` clears the chat and project
                // selections when it runs, so the only way both are set is a chat/project
                // opened afterwards — and that newer selection should win. Ranking the PR
                // here means the stale value simply stops being consulted, which saves
                // hanging a second observer off `openSessionID`'s already-heavy `didSet`.
                PullRequestDetailView(selection: pull, chrome: .pane)
            } else {
                HomeView()
            }
        }
    }
}

/// Keeps the Workers panel following the open chat (`PanelLayoutStore.syncWorkers`). A modifier of
/// its own because `AppStore.openSessionHasWorkers` resolves through the published `projection`
/// (the open chat's worker anchor and worker tree), so an `.onChange` on it in `RootView.body`
/// subscribed the whole window to every fold. Here only this modifier's body re-runs on one; the
/// view it modifies is untouched.
private struct WorkersPanelFollower: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(PanelLayoutStore.self) private var panels

    func body(content: Content) -> some View {
        content.onChange(of: store.openSessionHasWorkers, initial: true) { _, hasWorkers in
            panels.syncWorkers(hasWorkers: hasWorkers)
        }
    }
}

/// A sidebar chat row's context menu, as a view of its own so its items are built when SwiftUI
/// builds the menu — not when `RootView.sessionRow` builds the row.
///
/// `contextMenu`'s content closure is not escaping, so everything inside it ran at row-build time:
/// for every row, on every pass of the tree builder. That put reads in the tree's observation
/// scope that no row draws — `ownerSupports` / `ownerAccepts` read `meshPeers`, and
/// `transferDestinations(for:)` reads `meshPeers` and (through `projectionTransferReady`) the whole
/// `projection` — so each presence card and each fold re-ran the sidebar tree. Here those reads
/// happen in this view's body, once per menu.
///
/// `store` is passed in rather than read from the environment, so the menu depends on nothing but
/// its arguments and the store reads in its own body.
private struct SidebarSessionContextMenu: View {
    let store: AppStore
    let summary: SessionSummary
    /// Autoship flagged a failure or conflict on this chat (resolved by the row from the snapshot's
    /// projected row, not read from the store here).
    let alarmed: Bool
    /// Opens the row's Rename sheet; run once the menu has dismissed.
    let rename: @MainActor () -> Void

    var body: some View {
        let _ = UIUpdateCounters.hit(.sidebarMenuBody)
        // A moved-away tombstone (mesh P5) lives on another Mac now — none of the mutating
        // actions apply here (they'd no-op without a controller), so only offer Delete to
        // dismiss the local record.
        if summary.movedTo == nil {
            // Autoship hit a failure or conflict and lit the sidebar's "needs attention"
            // alarm — the breathing amber pulse plus the warning triangle. Offer an explicit
            // "Acknowledge" to quiet it without opening the chat. Opening already retires a
            // *failure* marker, but a conflict marker persists until the work lands, so this
            // is the only by-hand way to dismiss that one. Offered whoever owns the chat:
            // the acknowledge is a product command routed to its owner (§10.11), so a
            // peer's alarm is quieted where the autoship state actually lives.
            if alarmed, store.ownerRouter.ownerSupports(summary.hostID, { $0.canRouteAppMessages }) {
                Button("Acknowledge", systemImage: "checkmark.shield") {
                    let key = NucleicProjectionSessionKey(
                        hostID: summary.hostID ?? store.projectionLocalHostID,
                        sessionID: summary.id)
                    Task {
                        await store.ownerRouter.route(.acknowledgeAutoShipAlarm(session: key))
                    }
                }
                Divider()
            }
            // "Awaiting Input" that's actually done: let the user flip it to "Done" by hand
            // (its disposition becomes `.completed`) so a chat stuck on the wrong state can be
            // cleared without sending it another turn. Only offered while the row reads
            // "Awaiting Input" — hidden once it's already Done or in any other state.
            // Offered whoever owns the chat, like Acknowledge: the owner router flips the
            // disposition where it lives, and the republished summary updates every row.
            if summary.status == .awaitingInput, summary.disposition != .completed,
               store.ownerRouter.ownerAccepts(summary.hostID, \.markSessionDone) {
                Button("Mark Done", systemImage: "checkmark.circle") {
                    Task {
                        await store.ownerRouter.markSessionDone(
                            summary.id, on: summary.hostID, about: summary.title)
                    }
                }
                Divider()
            }
            Button("Rename…", systemImage: "pencil") {
                afterContextMenuDismissal(rename)
            }
            Button(summary.favorite ? "Unfavorite" : "Favorite",
                   systemImage: summary.favorite ? "star.slash" : "star") {
                Task { await store.setSessionFavorite(summary, !summary.favorite) }
            }
            Button(summary.archived ? "Unarchive" : "Archive",
                   systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox") {
                Task { await store.setSessionArchived(summary, !summary.archived) }
            }
            // Move to another machine (mesh P5). Offered for any live chat, whoever owns it:
            // a local one moves from here, a peer's one is moved by its owner on request —
            // including "bring it here", which is why this shows on remote rows too.
            let destinations = store.transferDestinations(for: summary)
            if !destinations.isEmpty {
                Menu("Transfer…", systemImage: "macbook") {
                    ForEach(destinations) { destination in
                        Button(destination.label) {
                            Task { await store.transferSession(summary, to: destination) }
                        }
                    }
                }
            }
            Divider()
        }
        Button("Delete", systemImage: "trash", role: .destructive) {
            Task { await store.deleteSession(summary) }
        }
    }
}

/// The sidebar's swipe surface: Favorite leading, Archive and Delete trailing.
///
/// Both edges allow a full swipe, which commits the *first* button of that edge's set — so the
/// declaration order below is the interaction, not just the layout. SwiftUI lays each set out from
/// its own edge inward, so the first button is the one nearest that edge: Archive leads the
/// trailing set to sit right-most and be what a full right-to-left swipe commits, which is what
/// makes archiving a run of chats a repeated flick rather than a swipe-then-click each time.
/// Delete sits inboard of it, reachable only as a deliberate short swipe and a press.
///
/// Every one of these actions removes or moves the very row it was invoked on, and that is what
/// AppKit throws on mid-animation — see ``RootView/afterSwipeDismissal`` for the delay that keeps
/// our own mutations clear of the closing swipe, and ``SidebarSwipeAnimationGuard`` for the
/// unrelated background updates that no delay of ours can order around.
private struct SidebarSessionSwipeActions: ViewModifier {
    let summary: SessionSummary
    let favoriteAction: () -> Void
    let archiveAction: () -> Void
    let deleteAction: () -> Void

    /// A moved-away tombstone (mesh P5) lives on another Mac now: Favorite and Archive would no-op
    /// without a controller, so its trailing set is Delete alone and its leading set is empty.
    /// Both edges therefore drop `allowsFullSwipe` — a full swipe commits the first button, which
    /// on the empty leading set does not exist and on the trailing set would be a full-swipe
    /// delete.
    private var isTombstone: Bool { summary.movedTo != nil }

    func body(content: Content) -> some View {
        content
            .onAppear {
                SidebarSwipeAnimationGuard.install()
                SidebarFullSwipeConsumer.install()
            }
            .swipeActions(edge: .leading, allowsFullSwipe: !isTombstone) {
                if !isTombstone {
                    Button(action: favoriteAction) {
                        Label(summary.favorite ? "Unfavorite" : "Favorite",
                              systemImage: summary.favorite ? "star.slash" : "star")
                    }
                    .tint(.yellow)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: !isTombstone) {
                if !isTombstone {
                    Button(action: archiveAction) {
                        Label(summary.archived ? "Unarchive" : "Archive",
                              systemImage: summary.archived
                                ? "tray.and.arrow.up" : "archivebox")
                    }
                    .tint(.gray)
                }
                Button(role: .destructive, action: deleteAction) {
                    Label("Delete", systemImage: "trash")
                }
            }
    }
}

/// Geometry shared between the sidebar List and the row highlights drawn inside it.
///
/// Right-clicking a row makes AppKit stroke its blue context-menu ring around the *cell* —
/// the full table-row rect, which ignores the list's `safeAreaPadding` and includes the
/// 1pt gap between rows. SwiftUI offers no hook to reshape that ring on macOS
/// (`ContentShapeKinds.contextMenuPreview` is unavailable here), so the fills underneath
/// are drawn to the cell's rect instead: they bleed back over the list's horizontal safe
/// area and the inter-row gap, and use the ring's rounder corner. That way the gray
/// selection pill (and the attention/unseen washes layered on it) sit exactly inside the
/// blue box rather than as a smaller, squarer rectangle floating in it.
enum SidebarRowMetrics {
    /// The List's horizontal safe-area inset — row content is inset by it, the cell is not.
    ///
    /// It stacks on top of the ~8pt inset the `.sidebar` list style already gives row content, so
    /// what it really sets is the gap between a row's highlight and the text inside it. Kept
    /// deliberately small: the pinned header above sits at `headerInset` with no such stacking, so
    /// anything larger here leaves the rows looking narrow beside the search field and switcher.
    static let listSafeAreaInset: CGFloat = 3
    /// Half the gap between rows; the cell spans it, the row content doesn't.
    static let rowGap: CGFloat = 1
    /// Matches the corner AppKit rounds the context-menu ring to.
    static let highlightCornerRadius: CGFloat = 8
    /// The pinned header's horizontal inset (see `RootView.sidebarHeader`). The header sits
    /// *outside* the tab Lists, so it gets none of the `.sidebar` style's own row inset — with
    /// only `listSafeAreaInset` it renders wider than every row beneath it. This lines its search
    /// field and switcher up with the left edge of a selected row's highlight, which is the
    /// strongest vertical edge in the column.
    static let headerInset: CGFloat = 8

    /// Grows a row-sized highlight out to the cell rect the context-menu ring traces.
    /// `verticalGap` is the row's own outer padding — 0 for a row that adds none.
    static func expandToCell<V: View>(_ view: V, verticalGap: CGFloat = rowGap) -> some View {
        view.padding(.horizontal, -listSafeAreaInset).padding(.vertical, -verticalGap)
    }
}

/// The `Equatable` cell the sidebar wraps each `SessionRow` in. SwiftUI re-runs the wrapped row's
/// body only when `key` differs from the previous pass's, so re-evaluating the sidebar builders —
/// for any reason — costs a comparison per row instead of a body, a diff and a layout.
///
/// The key (`SidebarSessionRowKey`) is the whole contract: the presentation row plus every flag
/// the parent resolves from live state that the row draws (selection, the lock hourglass, the
/// names looked up from the paired-device list). `content` is deliberately not compared — it is
/// built from exactly those values, and the action closures around the cell read only fields the
/// key contains.
private struct SidebarEquatableRow<Content: View>: View, Equatable {
    nonisolated let key: SidebarSessionRowKey
    let content: Content

    nonisolated static func == (
        lhs: SidebarEquatableRow<Content>, rhs: SidebarEquatableRow<Content>
    ) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        let _ = UIUpdateCounters.hit(.sidebarRowBody)
        content
    }
}

struct SessionRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    let summary: SessionSummary
    /// The projected row this summary was folded from (design §10), when the call site could
    /// resolve one. The "needs you" wash, the unread mark and the autoship alarm read it, so a
    /// peer's chat marks itself from exactly the state its owner published — the summary's own
    /// bridged copies are only the fallback for a row the projection hasn't folded yet.
    var projected: NucleicSessionRow? = nil
    var isSelected: Bool = false
    /// Whether a user-blocked session receives the sidebar's animated attention wash. Some
    /// embedded surfaces have their own lifecycle and status treatment.
    var showsAttention: Bool = true
    /// Whether this surface treats a newly completed session as unread. The sidebar does; the
    /// Workers panel already reports completion inline and must stay visually quiet once a
    /// worker stops.
    var showsUnseenCompletion: Bool = true
    /// A surface-specific status label. Workers use their single-turn lifecycle here, where an
    /// idle worker is Done rather than an interactive chat waiting for another prompt.
    var statusLabel: String? = nil
    /// Blocked in the `LockManager` queue — the status dot becomes an hourglass so the
    /// sidebar reads "waiting" at a glance, matching the open session's "Waiting for
    /// access" label.
    var isWaitingForLock: Bool = false
    /// When set (e.g. in the cross-project "Recents" section), the project name is
    /// shown as subtext below the title so a session reads in context away from its
    /// project header.
    var projectName: String? = nil
    /// Whether Orchestra is *actually in effect* for this chat — drives the gold marker. Gated on
    /// the project being under Nucleic Control by the call site (`store.orchestraActive`), not the
    /// raw `summary.isOrchestra`, so a stray "orchestra" effort on an uncontrolled project doesn't
    /// flash an orchestration the host has withheld (mirrors the composer's effort pill).
    var isOrchestraActive: Bool = false
    /// When this row is a moved-away tombstone (mesh P5), the destination Mac's current display
    /// name (resolved live from the paired-device list by the call site). Non-nil ⇒ the status
    /// line reads "Moved to <name>" and the auto/orchestra/autoship markers are suppressed.
    var movedToName: String? = nil
    /// When this session arrived from another Mac (mesh P5), that Mac's current display name
    /// (resolved live by the call site). Non-nil ⇒ a subtle inbound marker sits by the title.
    var arrivedFromName: String? = nil
    /// Whether that arrival was a resuscitation: the tooltip then reads "Resuscitated from <name>".
    var arrivedByResuscitation: Bool = false
    /// When this session lives on a peer Mac (mesh session sync) *and* the row renders outside
    /// its project's header (the cross-project Recents section), that Mac's display name —
    /// drives a small globe by the project subtext, the same mark the project header carries.
    /// Nil under a remote project header (the header's globe already says it) and for local rows.
    var remoteHostName: String? = nil
    /// B9: where this Mac keeps a read-only mirror of this peer chat's worktree. Non-nil ⇒ a
    /// "Mirrored here · read-only" line with Reveal in Finder sits under the status line.
    var mirroredHerePath: String? = nil

    /// The dark selection still needs light glyphs. The much softer light selection lets each
    /// glyph keep its normal semantic color instead of turning into a low-contrast white mark.
    private var selectionNeutral: Color {
        isSelected && colorScheme == .dark ? .white : AppTheme.softText
    }

    private var selectionAccent: Color {
        isSelected && colorScheme == .dark ? .white : palette.accent
    }

    /// Finished and not yet opened — the bolded title and the trailing dot.
    private var isUnseenCompletion: Bool { projected?.unseenCompletion ?? summary.unseenCompletion }

    /// Blocked on the user, its own request or one its workers raised — the breathing wash.
    private var needsAttention: Bool { projected?.needsAttention ?? summary.needsAttention }

    /// Autoship turned itself off after a hard error. An absent facet is *unknown*, which reads
    /// here as "no alarm" — never as the legacy value from a summary the projection already folded.
    private var autoShipFailed: Bool {
        guard let projected else { return summary.autoShipFailed }
        return projected.autoShipFailed == true
    }

    /// Autoship hit a merge conflict and stayed armed.
    private var autoShipConflict: Bool {
        guard let projected else { return summary.autoShipConflict }
        return projected.autoShipConflict == true
    }

    /// The most recent autoship *succeeded* and nothing has happened since.
    private var lastEventWasAutoship: Bool {
        guard let projected else { return summary.lastEventWasAutoship }
        return projected.lastEventWasAutoship == true
    }

    var body: some View {
        let _ = UIUpdateCounters.hit(.sessionRowBody)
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
                        .fontWeight(
                            showsUnseenCompletion && isUnseenCompletion ? .semibold : .regular)
                    // A session that arrived from another Mac (mesh P5) carries a subtle inbound
                    // marker; the source name rides its tooltip so it doesn't crowd the row.
                    if let arrivedFromName {
                        Image(systemName: "arrow.down.forward")
                            .font(.system(size: 8)).foregroundStyle(AppTheme.softText)
                            .help(ResuscitationProvenance.arrivalLabel(
                                from: arrivedFromName, byResuscitation: arrivedByResuscitation))
                    }
                }
                HStack(spacing: 4) {
                    if let projectName {
                        Text(projectName)
                            .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(1)
                        // A chat on a peer Mac carries the same globe its project header
                        // shows, so a Recents row (which has no header above it) still reads
                        // its origin at a glance.
                        if let remoteHostName {
                            Image(systemName: "globe")
                                .font(.system(size: 8)).foregroundStyle(AppTheme.softText)
                                .help("On \(remoteHostName) — mirrored live over the mesh")
                        }
                        Text("·").font(.caption2).foregroundStyle(AppTheme.softTextDim)
                    }
                    if let movedToName {
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 8)).foregroundStyle(AppTheme.softText)
                        Text("Moved to \(movedToName)")
                            .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(1)
                    } else {
                        Text(statusLabel ?? projected?.statusLabel ?? summary.statusLabel)
                            .font(.caption2).foregroundStyle(AppTheme.softText)
                    }
                    if movedToName == nil, let foldedHost = summary.foldedHostLabel {
                        // A chat running on another device — a peer Mac or a Hydrangea Cloud runner
                        // — folded under this Mac's section for the same project (every device holds
                        // the same projects, so the header is shared and the row says where it runs).
                        Image(systemName: "globe").font(.system(size: 8))
                            .foregroundStyle(selectionNeutral)
                            .help("Runs on \(foldedHost) — mirrored live over the mesh")
                            .accessibilityLabel("On \(foldedHost)")
                    }
                    if movedToName == nil, summary.auto {
                        // The deep dark-mode selection needs white; the subtle light-mode
                        // selection leaves the semantic accent legible as-is.
                        Image(systemName: "bolt.fill").font(.system(size: 8))
                            .foregroundStyle(selectionAccent)
                    }
                    if movedToName == nil, isOrchestraActive {
                        // Orchestration mode marker, sat beside the Auto bolt. Always the
                        // signature orchestra gold (not switched on selection like the bolt):
                        // the gold *is* the "orchestra is on" signal, and it stays legible
                        // against the mid-gray highlight where the teal accent would wash out.
                        Image(systemName: "music.note.list").font(.system(size: 8))
                            .foregroundStyle(AppTheme.orchestra)
                            .accessibilityLabel("Orchestra")
                    }
                    if movedToName == nil, !autoShipFailed && !autoShipConflict
                        && lastEventWasAutoship {
                        // The most recent autoship here *succeeded* (the branch shipped)
                        // and nothing's happened since — a glanceable marker, sat directly
                        // beside the Auto bolt. Cleared once a new turn lands, or by a
                        // later failed/conflict autoship (which never lights this). White
                        // on the dark selection highlight so it stays legible. Suppressed when
                        // autoship failed or a conflict is pending (the warning below takes
                        // precedence).
                        Image(systemName: "shippingbox.fill").font(.system(size: 8))
                            .foregroundStyle(selectionAccent)
                            .accessibilityLabel("Autoship ran")
                    }
                }
                if movedToName == nil, let mirroredHerePath {
                    // B9: this chat runs on another Mac, which this Mac mirrors read-only
                    // (edits made here are backed up, then overwritten). Reveal shows the
                    // mirror's tree in Finder.
                    HStack(spacing: 4) {
                        Image(systemName: "externaldrive.badge.checkmark").font(.system(size: 8))
                            .foregroundStyle(selectionNeutral)
                        Text("Mirrored here · read-only")
                            .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(1)
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting(
                                [URL(fileURLWithPath: mirroredHerePath)])
                        }
                        .buttonStyle(.plain)
                        .font(.caption2).foregroundStyle(selectionAccent)
                        .help("Reveal the read-only mirror of this chat's worktree in Finder")
                    }
                    .help("This Mac keeps a read-only copy of this chat's worktree; local edits are backed up, then overwritten")
                }
            }
            Spacer()
            if movedToName == nil, autoShipFailed || autoShipConflict {
                // Autoship needs attention — either it hit a hard error and turned itself off
                // (`autoShipFailed`), or it hit a merge conflict but stayed ARMED
                // (`autoShipConflict`). Same glanceable icon; the label distinguishes them. A
                // sticky marker that persists until the user resolves it (a clean merge clears
                // the conflict; re-enabling clears the failure). The Auto bolt above stays
                // visible for an armed-with-conflict chat, so it reads "armed + needs attention".
                // Takes precedence over the shipped marker, which is suppressed while it's up.
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2)
                    .foregroundStyle(palette.attention)
                    .accessibilityLabel(autoShipFailed
                        ? "Autoship failed — turned off"
                        : "Autoship conflict — needs attention, still armed")
            }
            if (projected?.blockingApprovalCount ?? summary.blockingApprovalCount) > 0 {
                // Its own pending requests *and* any its Orchestra workers raised — those are
                // answered in this chat's composer, and the worker has no row of its own.
                Image(systemName: "pause.circle.fill").foregroundStyle(palette.attention)
            }
            if let diff = summary.diffStat, diff.filesChanged > 0 {
                Text("+\(diff.added) −\(diff.removed)")
                    .font(.caption2.monospaced()).foregroundStyle(AppTheme.softText)
            }
            if movedToName == nil, showsUnseenCompletion, isUnseenCompletion {
                // Unread dot: the chat finished its work and the user hasn't opened it
                // yet. Cleared the moment they do. It keeps the semantic accent on the soft
                // light selection and switches to white on the deeper dark selection (the row
                // can't be both selected and unread for long, but selection can land before the
                // open-driven clear).
                Circle().fill(selectionAccent)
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
            // Selection sits underneath; a chat blocked on the user gets a breathing
            // amber wash layered over it (over the gray, so a selected-and-blocked chat
            // still reads as needing you). The pulse view only exists while needed, so
            // its appearance/removal starts and ends the animation. A finished-but-unseen
            // chat (the same state that bolds its title) gets a steady green wash instead —
            // calmer than the pulse, and it clears the moment the chat is viewed.
            // Grown out to the cell rect so the fill lines up with the blue context-menu
            // ring AppKit strokes there — see `SidebarRowMetrics`.
            SidebarRowMetrics.expandToCell(
                ZStack {
                    if isSelected {
                        RoundedRectangle(cornerRadius: SidebarRowMetrics.highlightCornerRadius,
                                         style: .continuous)
                            .fill(AppTheme.selection)
                    }
                    if showsAttention && needsAttention {
                        AttentionPulseFill()
                    } else if showsUnseenCompletion, isUnseenCompletion {
                        UnseenCompletionFill()
                    }
                }
            )
        }
        .padding(.vertical, SidebarRowMetrics.rowGap)
        .contentShape(Rectangle())
    }
}

/// A soft amber wash behind a sidebar row that's blocked on the user, breathing to pull
/// the eye. It swells from a faint resting tint up to a brighter peak and back on a slow
/// beat — never collapsing to nothing, so the row stays marked even at the trough. Self
/// contained: the caller gates it on `needsAttention`, so it only ever exists while a
/// row needs attention.
///
/// The beat is computed per frame from a `TimelineView`'s date rather than run as an animation.
/// It used to be `.easeInOut(duration: 1.3).repeatForever(autoreverses: true)` armed by
/// `.onAppear`, and a `repeatForever` never completes: the animation group stayed in flight for
/// the life of the row — even with the window occluded or in the background — keeping the main
/// thread in display cycles (`NSDisplayCycleFlush` → `runAnimationGroup`) on an otherwise idle app.
/// The gate pauses the clock whenever the row can't be seen, and the paused wash holds at the
/// midpoint of the beat. Honors Reduce Motion — holds at a steady mid tint instead of pulsing.
private struct AttentionPulseFill: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One full swell and back, matching the 1.3s ease each half of the old autoreverse took.
    private static let period: TimeInterval = 2.6

    var body: some View {
        AmbientMotionGate { clock in
            // Slow ambient light, not direct manipulation: 20fps reads as continuous.
            TimelineView(.animation(minimumInterval: 1 / 20, paused: !clock.running || reduceMotion)) { context in
                // Steady mid tint under Reduce Motion; otherwise oscillate faint (0.10) ↔ bright
                // (0.30). The status dot and trailing icons stay legible over the wash.
                let opacity = reduceMotion
                    ? 0.18
                    : 0.10 + 0.20 * swell(at: context.date, since: clock.start, running: clock.running)
                RoundedRectangle(cornerRadius: SidebarRowMetrics.highlightCornerRadius, style: .continuous)
                    .fill(palette.attention.opacity(opacity))
            }
            // Refuse animations inherited from an ancestor transaction: nothing here is animatable.
            .transaction { $0.animation = nil }
        }
        .accessibilityHidden(true)
    }

    /// Position in the beat: 0 at the faint resting tint, 1 at the bright peak. A smoothstep
    /// triangle, which eases into and out of both ends the way `easeInOut` autoreverse did.
    /// Paused for visibility it holds at the midpoint.
    private func swell(at date: Date, since start: Date, running: Bool) -> Double {
        guard running else { return 0.5 }
        let elapsed = max(0, date.timeIntervalSince(start))
        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
        let triangle = phase < 0.5 ? phase * 2 : (1 - phase) * 2
        return triangle * triangle * (3 - 2 * triangle)
    }
}

/// A soft green wash behind a sidebar row that finished its work but hasn't been opened yet
/// — the same `unseenCompletion` state that bolds the row's title. It's the calm sibling of
/// `AttentionPulseFill`: a finished chat is read-when-you-can, not blocked-on-you, so it holds
/// a steady tint instead of breathing. Self contained: the caller gates it on `unseenCompletion`,
/// so it only exists while the chat is unseen, clearing the instant the chat is viewed. Uses the
/// palette's `success` colour, which stays distinct from `attention` across colour-vision modes.
private struct UnseenCompletionFill: View {
    @Environment(\.appPalette) private var palette

    var body: some View {
        // A steady mid tint — matching the resting weight of the attention wash so the two
        // read as siblings — minus the pulse. The status dot and trailing icons stay legible.
        RoundedRectangle(cornerRadius: SidebarRowMetrics.highlightCornerRadius, style: .continuous)
            .fill(palette.success.opacity(0.18))
            .accessibilityHidden(true)
    }
}

extension SessionStatus {
    var label: String { displayName }

    /// Sidebar label, refined by the last turn's disposition: an idle session whose
    /// agent finished the work reads as "Done" rather than "Awaiting input".
    func label(disposition: TurnDisposition?) -> String {
        if self == .awaitingInput, disposition == .completed { return "Done" }
        // Waiting on an armed background watch (`nucleic_monitor`), not on you.
        if self == .awaitingInput, disposition == .waitingBackground { return "Monitoring…" }
        return displayName
    }
}

/// Shared window-toolbar treatment for the main and Settings windows.
struct WindowToolbarSurface: ViewModifier {
    let fullGlass: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if fullGlass {
            content.toolbarBackground(.visible, for: .windowToolbar)
        } else {
            content
                .toolbarBackground(AppTheme.background, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
        }
    }
}

/// Clears the host window's opaque backing so the behind-window glass materials blur the
/// desktop instead of the window's own content. The sidebar is always material-backed; the
/// detail pane joins it only in Full Glass mode (see `DetailSurface`), and otherwise keeps
/// an opaque `AppTheme.background` fill of its own. Matches the Settings window, which is
/// non-opaque for the same reason.
struct WindowTranslucencyConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Hop to the next runloop pass so `nsView.window` is resolved (same pattern as
        // `SidebarColumnConfigurator` / `SettingsWindowConfigurator`). SwiftUI can reset
        // these on relayout, so reapplying on each update keeps the window non-opaque.
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }
}

/// Widens the host window when the layout's minimum width grows past what the window currently
/// has — docking a side panel into an empty column, most often (see `PanelWidthPolicy`).
///
/// The scene's `.frame(minWidth:)` is what publishes that minimum to AppKit as the window's
/// `contentMinSize`, and it stops the *user* dragging the window under it. What it does not do is
/// move a window that was already narrower when the minimum rose: `contentMinSize` bounds the
/// resize, it isn't retroactive. Without this the freshly docked panel would have to come out of
/// the chat's own width, which is the overlap this whole policy exists to prevent — so the window
/// makes room for it instead.
struct WindowMinimumWidthConfigurator: NSViewRepresentable {
    let minimumWidth: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        let minimumWidth = minimumWidth
        // Deferred for the same reason as the configurators above: `nsView.window` isn't
        // resolved until the view is in the hierarchy.
        DispatchQueue.main.async {
            guard let window = nsView.window, let content = window.contentView else { return }
            // Never during a live resize — the user's own drag is already bounded by
            // `contentMinSize`, and pushing back mid-gesture fights the cursor.
            guard !window.inLiveResize else { return }
            let deficit = minimumWidth - content.frame.width
            guard deficit > 0.5 else { return }

            var frame = window.frame
            frame.size.width += deficit
            // Growing rightwards can run off the display, so cap at the visible frame and slide
            // the window back left to keep the added width on screen. A screen narrower than the
            // minimum simply gets the full width it has; the layout degrades from there, which is
            // better than a window whose right edge is somewhere off the side of the display.
            if let visible = window.screen?.visibleFrame {
                frame.size.width = min(frame.size.width, visible.width)
                if frame.maxX > visible.maxX {
                    frame.origin.x = max(visible.minX, visible.maxX - frame.width)
                }
            }
            guard frame != window.frame else { return }
            window.setFrame(frame, display: true, animate: false)
        }
    }
}
