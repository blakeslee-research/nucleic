import SwiftUI
import AppKit
import Observation
import NucleicCore

/// Whether the floating PiP monitor is on screen right now, published so the *docked* ``VMMonitorPanel``
/// can idle its capture loop while the PiP is showing the very same guest — one screen, one poller.
@MainActor
@Observable
final class VMMonitorPiPState {
    static let shared = VMMonitorPiPState()
    private(set) var visibleSessionID: SessionID?
    /// The background VM the user last hand-picked from the fanned-out stack (see ``VMMonitorPiPController``).
    /// A *transient bias*, not a hard pin: `RootView.watchAutoVMMonitor` feeds it to the PiP selector so
    /// the pick floats first while it's still a running background VM, and clears it once that VM is gone
    /// (or its chat is opened), at which point the auto-driver resumes.
    var userFeaturedSessionID: SessionID?

    fileprivate func setVisibleSession(_ sessionID: SessionID?) { visibleSessionID = sessionID }
    private init() {}
}

/// **Picture-in-Picture VM monitor.** A small always-on-top window that shows a background chat's live VM
/// screen so the user can keep watching that guest while working in — and over — any other window, even
/// another app. It hosts the same read-only ``VMMonitorPanel`` the in-chat monitor uses, so like every
/// other VM interface surface it is **look-only**: it merely polls and renders the guest framebuffer
/// (no `VZVirtualMachineView`, no key window, no synthesized HID), and therefore **never captures the
/// host's mouse or keyboard**. The floating window itself is a non-activating panel that can't become
/// key/main, so clicking or dragging it never steals focus or routes input at the guest.
///
/// **Stacking + fan-out.** When more than one background session has a running VM, the featured window
/// reads as a *stack* of cards, and hovering it fans out a sibling PiP window per background VM (see
/// ``fanOut(store:)``). The fan is **space-aware**: it cascades toward whichever corner of the display
/// has room (a PiP parked top-left fans down-and-right). Clicking a fanned card promotes that VM to the
/// featured "top" window (``select(_:store:)``) — a transient pick the auto-driver keeps until the VM
/// stops or its chat is opened. Hover uses an `.activeAlways` `NSTrackingArea` (see ``HoverTrackingView``)
/// rather than SwiftUI `.onHover`, because the PiP floats over *other* apps while Nucleic is in the
/// background, where SwiftUI hover (active-app only) would never fire.
///
/// Driven by `RootView.watchAutoVMMonitor`: while the "Float VM monitors in Picture in Picture" setting
/// is on (default) and a background chat has a VM running, the PiP follows the conversation — appearing
/// for that chat's guest and retracting when there is none. It also stands down whenever the docked
/// monitor is already showing that guest in the foreground; the docked panel in turn idles its capture
/// loop while the PiP is up, so only ever one of the two polls the featured guest.
///
/// The window is deliberately chrome-less — no title bar, no border — so the guest's screen is the whole
/// of it. A manual close sticks until the user switches chats (or the VM goes away), so the driver
/// doesn't fight the red button.
@MainActor
final class VMMonitorPiPController: NSObject, NSWindowDelegate {
    static let shared = VMMonitorPiPController()

    private var panel: NSPanel?
    /// The session the featured window is currently rendering, so content is rebuilt only when it changes.
    private var shownSession: SessionID?
    /// The stack depth (extra cards drawn behind the featured card) baked into the current featured
    /// content, so the "stacked" hint is rebuilt only when the number of background VMs actually changes.
    private var lastDepth = 0
    /// The session whose PiP the user explicitly closed — kept closed until they switch chats (or its
    /// VM disappears), so the 2-second auto-driver doesn't immediately reopen it under them.
    private var dismissedSession: SessionID?

    /// The ordered background sessions with running guests (featured first), as handed in by RootView.
    /// The featured window shows `candidates.first`; hovering fans the rest.
    private var candidates: [Session] = []
    /// The transient fan-out windows, one per non-featured candidate, keyed by session. Non-nil only
    /// while the stack is fanned open (on hover); torn down on collapse, which cancels their captures.
    private var fanPanels: [SessionID: NSPanel] = [:]
    private var fanShown = false
    /// The `AppStore` from the most recent `show`, so a hover (which originates in a tracking-area
    /// callback, not a RootView call) can build fan cards without threading the store through.
    private var currentStore: AppStore?

    /// Which windows the cursor is currently over — the featured one keys on `"featured"`, each fan card
    /// on its session's raw id. The fan stays open while this is non-empty and collapses (after a short
    /// grace) once it drains, so crossing the small gaps between cards doesn't dismiss it.
    private var hoveredTokens: Set<String> = []
    private static let featuredToken = "featured"
    /// Debounces collapse so moving the cursor between the featured window and a fan card — briefly over
    /// neither — doesn't retract the fan.
    private var collapseTask: Task<Void, Never>?
    private static let collapseGrace: Duration = .milliseconds(250)

    private override init() { super.init() }

    /// Show (or update) the floating PiP. `session` is the featured guest; `candidates` is the ordered
    /// background sessions (featured first) that the stack fans out to. Idempotent: re-showing the same
    /// featured chat just refreshes the stack depth and brings it forward. Respects a manual close.
    func show(session: Session, candidates: [Session], store: AppStore) {
        // The user closed the PiP for exactly this chat's VM — honor that until the chat changes.
        if dismissedSession == session.id { return }
        dismissedSession = nil
        currentStore = store
        self.candidates = candidates
        let depth = stackDepth(for: candidates)

        if let panel {
            if shownSession != session.id {
                panel.contentView = featuredContainer(for: session, store: store, depth: depth)
                shownSession = session.id
                lastDepth = depth
            } else if lastDepth != depth {
                // Same guest, but background VMs came or went — refresh the stacked-card hint.
                panel.contentView = featuredContainer(for: session, store: store, depth: depth)
                lastDepth = depth
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
            VMMonitorPiPState.shared.setVisibleSession(session.id)
            return
        }

        let panel = makePanel()
        panel.delegate = self
        panel.contentView = featuredContainer(for: session, store: store, depth: depth)
        Self.positionTopTrailing(panel)
        panel.orderFrontRegardless()
        self.panel = panel
        self.shownSession = session.id
        self.lastDepth = depth
        VMMonitorPiPState.shared.setVisibleSession(session.id)
    }

    /// Retract the PiP (no background chat has a VM, the docked monitor took over, or the setting was
    /// turned off). Keeps the panel instance for reuse and clears any manual-dismissal so a returning VM
    /// shows again.
    func hide() {
        collapseFan()
        panel?.orderOut(nil)
        shownSession = nil
        dismissedSession = nil
        VMMonitorPiPState.shared.setVisibleSession(nil)
    }

    /// Retract the PiP because its guest is *suspended* (frozen in RAM), keeping the window ready to
    /// float again the instant the VM resumes. Unlike ``hide()`` this preserves the shown/dismissed
    /// bookkeeping, so ``show(session:candidates:store:)`` re-floats the very same window on resume and
    /// still honors a manual close made before the pause. No-op when already hidden.
    func hideForSuspension() {
        guard let panel, panel.isVisible else { return }
        collapseFan()
        panel.orderOut(nil)
        VMMonitorPiPState.shared.setVisibleSession(nil)
    }

    /// The ⌘W close sticks for the current chat's VM until the user switches chats.
    func windowWillClose(_ notification: Notification) {
        collapseFan()
        dismissedSession = shownSession
        VMMonitorPiPState.shared.setVisibleSession(nil)
    }

    // MARK: - Fan-out

    /// Number of extra cards to draw behind the featured one (0, 1, or 2) — a hint that there's a stack
    /// to fan out. Capped at two so the peek stays legible regardless of how many VMs are running.
    private func stackDepth(for candidates: [Session]) -> Int {
        min(max(candidates.count - 1, 0), 2)
    }

    /// Fan the stack open: a sibling PiP window per non-featured background VM, cascaded from the
    /// featured window toward open screen space. Cheap to tear down — the windows (and their captures)
    /// exist only while hovering.
    private func fanOut(store: AppStore) {
        guard let panel, candidates.count > 1 else { return }
        let others = candidates.filter { $0.id != shownSession }
        guard !others.isEmpty else { return }
        collapseFan()  // clear any stragglers before rebuilding
        let frames = Self.fanFrames(around: panel.frame, screen: panel.screen, count: others.count)
        for (index, session) in others.enumerated() {
            let card = makePanel()
            card.contentView = fanContainer(for: session, store: store)
            if index < frames.count { card.setFrame(frames[index], display: true) }
            card.orderFrontRegardless()
            fanPanels[session.id] = card
        }
        fanShown = true
    }

    /// Retract every fanned card and drop their hover tokens (the featured window's is kept if the cursor
    /// is still over it). Cancels the pending collapse timer.
    private func collapseFan() {
        collapseTask?.cancel()
        collapseTask = nil
        for card in fanPanels.values { card.orderOut(nil) }
        fanPanels.removeAll()
        fanShown = false
        hoveredTokens = hoveredTokens.intersection([Self.featuredToken])
    }

    /// Promote a fanned card to the featured "top" window. Records the pick as a transient bias
    /// (`userFeaturedSessionID`) that RootView keeps until the VM stops or its chat opens, optimistically
    /// swaps the featured window's content so the click feels instant, and collapses the fan.
    private func select(_ session: Session, store: AppStore) {
        VMMonitorPiPState.shared.userFeaturedSessionID = session.id
        if let panel, shownSession != session.id {
            let depth = stackDepth(for: candidates)
            panel.contentView = featuredContainer(for: session, store: store, depth: depth)
            shownSession = session.id
            lastDepth = depth
            VMMonitorPiPState.shared.setVisibleSession(session.id)
        }
        collapseFan()
    }

    // MARK: - Hover coordination

    private func hoverEnter(_ token: String) {
        hoveredTokens.insert(token)
        collapseTask?.cancel()
        collapseTask = nil
        if !fanShown, let store = currentStore { fanOut(store: store) }
    }

    private func hoverExit(_ token: String) {
        hoveredTokens.remove(token)
        guard hoveredTokens.isEmpty else { return }
        collapseTask?.cancel()
        collapseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.collapseGrace)
            guard let self, !Task.isCancelled, self.hoveredTokens.isEmpty else { return }
            self.collapseFan()
        }
    }

    // MARK: - Geometry

    /// Frames for `count` fan cards cascading from the featured window toward the screen corner with the
    /// most room: a window in the left half fans right, in the top half fans down, and so on. Cards are
    /// the featured size and **overlap** (step < card size) so the cursor never crosses a true gap moving
    /// between them; each is clamped inside the visible frame. Recomputed from the live frame on every
    /// fan-out, so it follows a window the user has dragged.
    static func fanFrames(around featured: NSRect, screen: NSScreen?, count: Int) -> [NSRect] {
        let size = featured.size
        let stepX = size.width * 0.42
        let stepY = size.height * 0.42
        let visible = (screen ?? NSScreen.main)?.visibleFrame
        // Room to the right of center → fan right (+x); upper half → fan down (−y, AppKit is y-up).
        let dxDir: CGFloat = (visible.map { featured.midX < $0.midX } ?? true) ? 1 : -1
        let dyDir: CGFloat = (visible.map { featured.midY > $0.midY } ?? true) ? -1 : 1
        return (1...max(count, 1)).prefix(count).map { i in
            var x = featured.origin.x + dxDir * stepX * CGFloat(i)
            var y = featured.origin.y + dyDir * stepY * CGFloat(i)
            if let visible {
                x = min(max(x, visible.minX), visible.maxX - size.width)
                y = min(max(y, visible.minY), visible.maxY - size.height)
            }
            return NSRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    /// Park a freshly-created PiP in the top-trailing corner of the main screen — the conventional
    /// PiP home, out of the way of most window content.
    private static func positionTopTrailing(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { panel.center(); return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let margin: CGFloat = 16
        let origin = NSPoint(
            x: visible.maxX - size.width - margin,
            y: visible.maxY - size.height - margin)
        panel.setFrameOrigin(origin)
    }

    // MARK: - Window + content construction

    /// A chrome-less, non-activating floating panel: no title bar and no border, so the window *is* the
    /// guest screen. `.nonactivatingPanel` keeps a click from activating the app, and ``NonKeyPanel``
    /// refuses key/main outright — belt-and-suspenders against ever capturing input. Locked to the guest's
    /// 16:10 aspect (content letterboxes anyway). Shared by the featured window and every fan card.
    private func makePanel() -> NSPanel {
        let panel = NonKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        // Nothing behind the content to show through: the rounded corners are clipped by the SwiftUI
        // content, so the window itself must not paint its own square backdrop behind them.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Float above every other window — and every other app: a raised level, visible across Spaces
        // and over full-screen apps, and staying put when Nucleic isn't frontmost (that's the point of
        // a PiP).
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.aspectRatio = NSSize(width: 16, height: 10)
        return panel
    }

    /// The featured window's content: the live monitor, wrapped in the stacked-card hint when other
    /// background VMs exist, draggable anywhere, and hover-tracked so entering it fans the stack.
    private func featuredContainer(for session: Session, store: AppStore, depth: Int) -> NSView {
        let monitor = VMMonitorPanel(session: session, isPictureInPicture: true)
            .environment(store)
            .frame(minWidth: 240, minHeight: 150)
        let root = AnyView(
            Group {
                if depth > 0 {
                    PiPStackedMonitor(depth: depth) { monitor }
                } else {
                    monitor
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            // With the title bar gone there's no handle to move the window by, and
            // `isMovableByWindowBackground` never fires because the hosting view swallows the drag.
            // This gives the whole monitor back as the drag handle.
            .gesture(WindowDragGesture()))
        return hostContainer(root: root, token: Self.featuredToken)
    }

    /// A fanned card's content: the live monitor for one background VM, with a transparent tap-catcher
    /// on top that promotes it to featured (so the tap selects rather than triggering the monitor's own
    /// look-only click-flash), and hover tracking so moving onto the card keeps the fan open.
    private func fanContainer(for session: Session, store: AppStore) -> NSView {
        let root = AnyView(
            VMMonitorPanel(session: session, isPictureInPicture: true)
                .environment(store)
                .frame(minWidth: 240, minHeight: 150)
                .overlay(
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { [weak self] in self?.select(session, store: store) })
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)))
        return hostContainer(root: root, token: session.id.rawValue)
    }

    /// Host a SwiftUI `root` in a hover-tracking container sized to fill the panel. The container's
    /// `.activeAlways` tracking area (see ``HoverTrackingView``) reports enter/exit even when Nucleic
    /// isn't the frontmost app — essential for a PiP that lives over other apps.
    private func hostContainer(root: some View, token: String) -> NSView {
        let hosting = NSHostingView(rootView: root)
        hosting.layer?.masksToBounds = true
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let container = HoverTrackingView()
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.onEnter = { [weak self] in self?.hoverEnter(token) }
        container.onExit = { [weak self] in self?.hoverExit(token) }
        return container
    }
}

/// A panel that refuses to become key or main, so it can never route the host's keyboard/mouse at the
/// guest — the read-only PiP monitor only ever displays a captured frame. Its close/resize/drag controls
/// still work (those are mouse-driven and need no key status).
private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A content view that reports cursor enter/exit for the whole panel via an **`.activeAlways`** tracking
/// area. That option is the crux: the PiP floats over *other* apps while Nucleic is in the background,
/// where SwiftUI's `.onHover` (which tracks only in the active app) would never fire — so the hover
/// fan-out would be dead exactly when it's most useful. `.inVisibleRect` keeps the area glued to the
/// bounds across resizes without recomputing the rect.
private final class HoverTrackingView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// The featured PiP card drawn as the top of a *stack*: `depth` dimmed rounded-rect silhouettes peek from
/// behind its top-right corner, hinting that hovering fans out the other running VMs. The live `content`
/// is inset just enough on the top and trailing edges to reveal them.
private struct PiPStackedMonitor<Content: View>: View {
    let depth: Int
    @ViewBuilder let content: () -> Content
    private let peek: CGFloat = 7

    var body: some View {
        let inset = CGFloat(depth) * peek
        ZStack(alignment: .bottomLeading) {
            ForEach(1...max(depth, 1), id: \.self) { i in
                // Card `i` (1 = just behind … depth = farthest back) sits progressively higher and more
                // to the right, so each corner peeks past the one in front of it.
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    .opacity(0.5)
                    .padding(.top, inset - CGFloat(i) * peek)
                    .padding(.trailing, inset - CGFloat(i) * peek)
                    .padding(.leading, CGFloat(i) * peek)
                    .padding(.bottom, CGFloat(i) * peek)
            }
            content()
                .padding(.top, inset)
                .padding(.trailing, inset)
        }
    }
}
