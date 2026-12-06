import SwiftUI
import HydrangeaProtocol

/// Chooses the navigation shell by width so one universal binary serves every idiom:
///   • **compact** (iPhone, a closed iPhone Duo, and iPad in Slide Over / narrow split) → the
///     four-tab `TabView`.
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

/// Where the compact shell's tab bar lives. THE one switch for the iPhone Duo's closed pose.
enum DuoBarStrategy {
    /// Keep our own `NucleicTabBar` (and "+") and lay it out vertically in the column the system
    /// reserves on the side edge, clear of the camera.
    case customVerticalBar
    /// On that pose, hide the custom bar and let the system's tab bar (which goes vertical by
    /// itself) carry navigation; "new chat" falls back to the per-page "+" discs.
    case systemTabBar
}

/// The compact shell's bar placement for the current window.
enum CompactBarMode: Equatable {
    /// Ordinary iPhone: our floating glass capsule at the bottom (unchanged look).
    case bottom
    /// Bars are vertical (closed Duo, either orientation): our custom bar in the side column.
    case side(HorizontalEdge)
    /// Bars are vertical and the system tab bar carries navigation (`DuoBarStrategy.systemTabBar`).
    case system

    /// **The switch.** Change this one constant to `.systemTabBar` to hand the closed-Duo pose over
    /// to the system tab bar if the custom vertical bar proves not to be robust on the simulator.
    static let duoStrategy: DuoBarStrategy = .customVerticalBar

    static func resolve(verticalEdge: HorizontalEdge?) -> CompactBarMode {
        guard let verticalEdge else { return .bottom }
        switch duoStrategy {
        case .customVerticalBar: return .side(verticalEdge)
        case .systemTabBar: return .system
        }
    }
}

/// Geometry of the compact shell's custom bar, in one place.
private enum BarMetrics {
    /// The horizontal bar never grows past this — on a wide window it stays a pill, not a ribbon.
    static let maxBottomWidth: CGFloat = 460
    /// Gap between a side bar and the edges of the column the system reserves for its own bars.
    static let sideMargin: CGFloat = 8
    /// Room for the glass bar's drop shadow, so a hidden bar is wholly off screen.
    static let shadowBleed: CGFloat = 24
}

/// The "+" on a page (iPad / system-bar fallback) versus the shell's one shared "+" beside the tab
/// bar (compact). Set by each shell; read by Home and a project page.
private struct ShowsPageNewChatButtonKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether pages draw their own floating "+" (and host the composer). False in the ordinary
    /// compact shell, which carries one shared "+" in its bar.
    var showsPageNewChatButton: Bool {
        get { self[ShowsPageNewChatButtonKey.self] }
        set { self[ShowsPageNewChatButtonKey.self] = newValue }
    }
}

/// The iPhone shell: a four-tab `TabView` whose *system* tab bar is suppressed in favour of our
/// own `NucleicTabBar` (below). We draw the bar ourselves because SwiftUI's per-navigation
/// `.toolbar(.hidden, for: .tabBar)` restores the system bar late (~1s) and un-animated when you
/// pop back from a pushed `SessionDetailView` — long enough that the floating "+" renders low
/// (anchored to a bottom safe-area inset that hasn't grown yet) and is briefly untappable before
/// snapping up. (Confirmed still true on iOS 26's native Liquid Glass bar — a "go native" experiment
/// reproduced exactly this ~1s un-animated restore, so owning the bar remains the right call.)
/// Owning the bar lets us slide it out/in with a spring the instant a session opens or closes, so
/// the return is smooth and the "+" reflows in one coordinated animation — and lets the "+" ride
/// beside the tabs, which the native bar can't host. `NucleicTabBar` draws its own animated
/// selection "bubble" so we keep the native look the experiment was after.
///
/// **Closed iPhone Duo.** There the system's bars go vertical on one side edge
/// (`\.verticalBarEdge`), and a custom bar the system doesn't know about would be left at the
/// bottom while content avoided an empty side column. So when the bars are vertical this shell lays
/// the same bar out vertically in that column, centred in the room the camera leaves (see
/// `floatingControl`), and reserves the content inset on that edge instead of the bottom. See
/// `CompactBarMode` for the switch that hands that pose to the system tab bar instead.
///
/// A notification tap routes to the Sessions tab; `AdaptiveRootView` consumes `pendingRoute` and
/// `NavigationModel` pushes the chat.
struct CompactRootView: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalBarEdge) private var verticalEdge
    @Environment(\.reservedLayout) private var layout
    @Environment(\.layoutDirection) private var layoutDirection
    /// Measured size of the floating bottom bar (including its padding), fed back into the content
    /// inset so tab content lays out exactly clear of it (no guessing, no overlap). Kept apart from
    /// `sideBarSize` so a fold never lays content out against the other pose's measurement.
    @State private var bottomBarSize = CGSize(width: 0, height: 72)
    /// Measured size of the vertical bar in a side column.
    @State private var sideBarSize = CGSize(width: 68, height: 0)
    /// Whether the vertical bar sits on the physical right of the window (measured, see `sideBar`).
    @State private var sideBarOnRight: Bool?

    private var mode: CompactBarMode { .resolve(verticalEdge: verticalEdge) }

    /// The bar owns its edge on the top-level tabs, but yields it to a pushed chat's floating glass
    /// chat bar and to the new-chat composer while it's up — both slide it out, so the composer
    /// doesn't just stack on top of a lingering tab bar. Derived from the shared navigation stacks
    /// (not `store.compactDetailPresented`), so it flips the instant a back-swipe begins.
    private var showsBar: Bool { !nav.compactChatPresented && nav.newChat == nil }

    /// The "+" is inert without control scope or a project to start in, so it's shown only when a
    /// chat could actually be kicked off (mirrors `NewChatAffordance.canStart`).
    private var canStartChat: Bool { store.canControl && !store.dashboard.projects.isEmpty }

    /// The column a side bar occupies: its width plus a margin each side.
    private var sideColumnWidth: CGFloat { sideBarSize.width + 2 * BarMetrics.sideMargin }

    /// Room reserved under / beside each tab's scroll content for the floating bar — zero when a
    /// chat or the composer hides it (so those run full-bleed) or when the system bar is in use.
    private var contentInsets: EdgeInsets {
        guard showsBar else { return EdgeInsets() }
        switch mode {
        case .bottom:
            return EdgeInsets(top: 0, leading: 0, bottom: bottomBarSize.height, trailing: 0)
        case .side(let edge):
            // The system already reserves a side column for its own bars; only the part of our bar
            // that does not fit inside it needs extra room.
            let extra = max(0, sideColumnWidth - layout.safeInsets.value(on: edge))
            return edge == .leading
                ? EdgeInsets(top: 0, leading: extra, bottom: 0, trailing: 0)
                : EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: extra)
        case .system:
            return EdgeInsets()
        }
    }

    private var usesSystemTabBar: Bool { mode == .system }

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

    var body: some View {
        TabView(selection: Binding(get: { nav.tabIndex }, set: { nav.tabIndex = $0 })) {
            HomeView().tabBarVisibility(systemBar: usesSystemTabBar, hiddenByChat: nav.compactChatPresented)
                .tabItem { Label("Home", systemImage: "house") }.tag(0)
            SessionsView().tabBarVisibility(systemBar: usesSystemTabBar, hiddenByChat: nav.compactChatPresented)
                .tabItem { Label("Sessions", systemImage: "square.stack.3d.up") }
                .badge(store.needsYouCount).tag(1)
            ProjectsView().tabBarVisibility(systemBar: usesSystemTabBar, hiddenByChat: nav.compactChatPresented)
                .tabItem { Label("Projects", systemImage: "folder") }.tag(2)
            SettingsView().tabBarVisibility(systemBar: usesSystemTabBar, hiddenByChat: nav.compactChatPresented)
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(3)
        }
        // Each tab's scroll view reads this and reserves room for the floating bar directly on
        // itself (via `.compactTabBarInset()`). Neither a `safeAreaInset` nor `contentMargins` on
        // the tab root reaches the pages' scroll content through the `TabView`, so it must be applied
        // to the `List`/`ScrollView` itself. Zero (its default) on iPad, which has no bar.
        .environment(\.barContentInsets, contentInsets)
        .environment(\.showsPageNewChatButton, usesSystemTabBar)
        // The bottom bar lives in an always-mounted overlay and slides on `offset`, so it travels
        // continuously off the bottom of the screen (its own measured height past the home-indicator
        // inset) instead of a transition that removes it mid-descent and makes it pop.
        .overlay(alignment: .bottom) {
            if mode == .bottom {
                bottomBar
                    .measuredSize($bottomBarSize)
                    .offset(y: showsBar ? 0 : bottomBarSize.height + layout.safeInsets.bottom + BarMetrics.shadowBleed)
            }
        }
        // The vertical bar of a closed Duo: a floating control pinned to the side edge, living in the
        // column the system reserves there (so it ignores that safe area) and nudged clear of the
        // camera. It slides out toward its own edge.
        .floatingControl(
            alignment: sideEdge.alignment, safeAreaEdges: .horizontal
        ) {
            if case .side(let edge) = mode {
                sideBar(edge: edge)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9),
                   value: showsBar)
        // The project-picker (or project-locked) composer, presented for the shared "+" (no per-page
        // disc on compact). Its open/closed state is the shared model's, so it survives a fold.
        .newChatAffordance(project: newChatProject, isPresented: newChatBinding,
                           showsButton: false, enabled: !usesSystemTabBar)
        // Floating UI outside the shell (the error bubble) keeps clear of the bar.
        .onChange(of: contentInsets, initial: true) { _, insets in nav.chromeInsets = insets }
    }

    private var sideEdge: HorizontalEdge {
        if case .side(let edge) = mode { return edge }
        return .trailing
    }

    /// The bottom bar: the tab capsule, with the "+" disc riding to its right in the width freed by
    /// dropping the To-dos tab (the iOS 26 tab-bar-plus-accessory shape). Capped in width so it
    /// stays a pill on a wide window.
    private var bottomBar: some View {
        barContent(axis: .horizontal, showsLabels: true)
            .frame(maxWidth: BarMetrics.maxBottomWidth)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
    }

    /// The vertical bar for a closed Duo: the same items stacked, falling back to icon-only (then a
    /// scrolling strip) when the room the camera leaves is short — closed landscape is Compact × Compact.
    private func sideBar(edge: HorizontalEdge) -> some View {
        ViewThatFits(in: .vertical) {
            barContent(axis: .vertical, showsLabels: true)
            barContent(axis: .vertical, showsLabels: false)
            ScrollView(.vertical) { barContent(axis: .vertical, showsLabels: false) }
                .scrollIndicators(.hidden)
        }
        .measuredSize($sideBarSize)
        .frame(width: max(sideColumnWidth, layout.safeInsets.value(on: edge)))
        .padding(.vertical, BarMetrics.sideMargin)
        // Which physical side of the window the bar is really on, read from where it IS (before the
        // hiding offset below, which only pushes it further the same way). Deriving it from the edge
        // and the layout direction hid the bar toward the wrong side — across the chat — in a
        // right-to-left layout.
        .onGeometryChange(for: Bool.self) { [windowWidth = layout.size.width] proxy in
            windowWidth > 0 && proxy.frame(in: .global).midX > windowWidth / 2
        } action: { sideBarOnRight = $0 }
        .offset(x: showsBar ? 0 : hiddenSideOffset(edge: edge))
    }

    /// How far a hidden side bar travels: its whole column plus the shadow, toward its own edge.
    private func hiddenSideOffset(edge: HorizontalEdge) -> CGFloat {
        let distance = max(sideColumnWidth, layout.safeInsets.value(on: edge)) + BarMetrics.shadowBleed
        let physicalRight = sideBarOnRight
            ?? ((edge == .trailing) == (layoutDirection == .leftToRight))
        // A horizontal `.offset` follows the layout direction on iOS (measured on a right-to-left
        // run: a positive offset moved the bar toward the physical LEFT), so convert the physical
        // direction we want into offset space.
        let toward = physicalRight ? distance : -distance
        return layoutDirection == .rightToLeft ? -toward : toward
    }

    private func barContent(axis: Axis, showsLabels: Bool) -> some View {
        let arrangement = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 10))
            : AnyLayout(VStackLayout(spacing: 10))
        return arrangement {
            NucleicTabBar(selection: Binding(get: { nav.tabIndex }, set: { nav.tabIndex = $0 }),
                          needsYou: store.needsYouCount, axis: axis, showsLabels: showsLabels)
            if canStartChat {
                Button { nav.beginNewChat() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: showsLabels ? 56 : 48, height: showsLabels ? 56 : 48)
                        .contentShape(Circle())
                        .glassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New chat")
            }
        }
    }
}

private extension View {
    /// Report the view's size in whole points (rounded so sub-point churn never re-lays-out).
    func measuredSize(_ size: Binding<CGSize>) -> some View {
        onGeometryChange(for: CGSize.self) {
            CGSize(width: $0.size.width.rounded(), height: $0.size.height.rounded())
        } action: { size.wrappedValue = $0 }
    }

    /// Our own bar replaces the system tab bar everywhere except when `systemBar` hands the closed
    /// Duo over to it — and even then the system bar yields to a pushed chat.
    func tabBarVisibility(systemBar: Bool, hiddenByChat: Bool) -> some View {
        toolbar(systemBar && !hiddenByChat ? .visible : .hidden, for: .tabBar)
    }
}

/// Insets the compact shell's floating bar wants reserved around a tab's scroll content, published
/// down the environment by `CompactRootView`: the bar's height at the bottom on an ordinary iPhone,
/// the part of its width that overflows the system's side column on a closed Duo, zero on iPad.
private struct BarContentInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    var barContentInsets: EdgeInsets {
        get { self[BarContentInsetsKey.self] }
        set { self[BarContentInsetsKey.self] = newValue }
    }
}

extension View {
    /// Reserve room for the compact shell's floating tab bar around a scroll view, so its content
    /// clears the bar when scrolled to the end — on whichever edge the bar is on (bottom, or the
    /// side column of a closed Duo). Apply this directly to the `List`/`ScrollView` inside a tab — a
    /// `safeAreaInset` on the scroll view itself reliably insets its content, unlike one on the tab
    /// root, which the `TabView` doesn't forward. A no-op at regular width (iPad), where the
    /// environment inset is zero. All three edges are always applied (zero when unused), so the
    /// scroll view keeps its identity — and its scroll position — when the bar changes edge.
    func compactTabBarInset() -> some View { modifier(BarContentInsetsReader()) }
}

private struct BarContentInsetsReader: ViewModifier {
    @Environment(\.barContentInsets) private var insets
    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: insets.bottom) }
            .safeAreaInset(edge: .leading, spacing: 0) { Color.clear.frame(width: insets.leading) }
            .safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: insets.trailing) }
    }
}

/// Our own tab bar for the compact shell — a floating Liquid Glass capsule of four items
/// (Home, Sessions, Projects, Settings), standing in for the system tab bar so `CompactRootView`
/// can animate its visibility itself (see that view for why) while keeping the iOS 26 floating-glass
/// look. Real `glassEffect` on iOS 26; an ultra-thin material capsule with a hairline edge + soft
/// shadow on earlier systems, matching the app's `glassSurface`/`glassCircle`. The Sessions item
/// carries the "needs you" badge the system tab item used to. `axis: .vertical` stacks the items for
/// the side column of a closed iPhone Duo.
struct NucleicTabBar: View {
    @Binding var selection: Int
    /// Sessions blocking on a human — the red badge on the Sessions item (was the tab item badge).
    var needsYou: Int
    /// `.horizontal` along the bottom edge; `.vertical` in a side column.
    var axis: Axis = .horizontal
    /// Titles under the symbols. Dropped (symbols only) when a vertical bar is short on room.
    var showsLabels = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Ties every item's selected-capsule to one shared geometry, so the "bubble" interpolates its
    /// frame from the old tab to the new one instead of cross-fading — the native bar's slide.
    @Namespace private var bubble

    private struct Item { let index: Int; let title: String; let icon: String }
    private let items = [
        Item(index: 0, title: "Home", icon: "house"),
        Item(index: 1, title: "Sessions", icon: "square.stack.3d.up"),
        Item(index: 2, title: "Projects", icon: "folder"),
        Item(index: 3, title: "Settings", icon: "gearshape"),
    ]

    var body: some View {
        let arrangement = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))
        arrangement {
            ForEach(items, id: \.index) { item in
                itemButton(item)
            }
        }
        .padding(.horizontal, axis == .horizontal ? 6 : 5)
        .padding(.vertical, axis == .horizontal ? 5 : 6)
        .glassBar()
        // Drive the bubble's slide (and the label/tint crossfade) off the selection itself, so any
        // change — tap here or a programmatic jump from a notification — springs across.
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.78),
                   value: selection)
    }

    private func itemButton(_ item: Item) -> some View {
        let selected = selection == item.index
        return Button {
            selection = item.index
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.icon)
                    .font(.system(size: 21, weight: selected ? .semibold : .regular))
                    .frame(height: 24)
                    .overlay(alignment: .topTrailing) {
                        if item.index == 1, needsYou > 0 {
                            Text(needsYou > 99 ? "99+" : "\(needsYou)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Palette.attention, in: Capsule())
                                .offset(x: 14, y: -6)
                                .fixedSize()
                        }
                    }
                if showsLabels {
                    Text(item.title).font(.system(size: 10, weight: .medium))
                }
            }
            .foregroundStyle(selected ? Palette.accent : Color.secondary)
            .frame(maxWidth: axis == .horizontal ? .infinity : nil)
            .frame(width: axis == .vertical ? (showsLabels ? 58 : 48) : nil)
            .padding(.vertical, 8)
            // The selected item rides a soft accent-tinted capsule that slides between tabs — only
            // the selected item mounts it, and the shared `bubble` geometry makes the single capsule
            // travel to the new tab, echoing the system floating bar's highlighted-tab indicator.
            .background {
                if selected {
                    Capsule()
                        .fill(Palette.accent.opacity(0.15))
                        .matchedGeometryEffect(id: "selectionBubble", in: bubble)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

private extension View {
    /// The floating tab bar's Liquid Glass capsule backing — the capsule twin of `glassSurface`.
    /// Real `glassEffect` on iOS 26; an ultra-thin material capsule with a hairline edge and soft
    /// shadow on earlier systems so it still lifts off the content.
    @ViewBuilder
    func glassBar() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular, in: .capsule)
        } else {
            background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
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
        // Pages draw their own floating "+" here — there is no tab bar to carry a shared one.
        .environment(\.showsPageNewChatButton, true)
        .environment(\.sidebarIsOverlay, sidebarIsOverlay)
        .background { keyboardShortcuts }
        .onAppear { nav.chromeInsets = EdgeInsets() }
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
