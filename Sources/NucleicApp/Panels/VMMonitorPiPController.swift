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

/// Drives the featured PiP card's *stack hint*: when other background VMs are available the edge of one
/// more card peeks out on the side the deck fans toward, and that peek hides while the deck is fanned
/// open. Reactive so toggling these never rebuilds the hosting view (which would restart the capture).
@MainActor
@Observable
final class VMMonitorPiPStackModel {
    /// There is more than one background VM, so hint a stack by peeking a card edge on the fan side.
    var hasOthers = false
    /// Which side the deck fans toward (and the peek shows on): `true` = trailing/right, `false` = leading/left.
    var fanRight = true
    /// The deck is currently fanned open — hide the resting peek while the real sibling cards are out.
    var fanned = false
    fileprivate init() {}
}

/// **Picture-in-Picture VM monitor.** A small always-on-top window that shows a background chat's live VM
/// screen so the user can keep watching that guest while working in — and over — any other window, even
/// another app. It hosts the same read-only ``VMMonitorPanel`` the in-chat monitor uses, so like every
/// other VM interface surface it is **look-only**: it merely polls and renders the guest framebuffer
/// (no `VZVirtualMachineView`, no key window, no synthesized HID), and therefore **never captures the
/// host's mouse or keyboard**. The floating window itself is a non-activating panel that can't become
/// key/main, so clicking or dragging it never steals focus or routes input at the guest.
///
/// **Stacking + fan-out.** When more than one background session has a running VM, the featured card
/// hints a *deck*: the edge of one more card peeks out on the side there is room to fan toward. Hovering
/// slides the deck open horizontally — a sibling PiP window per other background VM, each **sliding out
/// from behind** the card in front of it (see ``fanOut(store:)``), coming to rest in a non-overlapping
/// row straight off to the side (never into a corner). Clicking a fanned card promotes that VM to the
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
    /// The session whose PiP the user explicitly closed — kept closed until they switch chats (or its
    /// VM disappears), so the 2-second auto-driver doesn't immediately reopen it under them.
    private var dismissedSession: SessionID?

    /// The ordered background sessions with running guests (featured first), as handed in by RootView.
    /// The featured window shows `candidates.first`; hovering fans the rest.
    private var candidates: [Session] = []
    /// The transient fan-out windows, one per non-featured candidate, keyed by session. Non-empty only
    /// while the deck is fanned open (on hover); torn down on collapse, which cancels their captures.
    private var fanPanels: [SessionID: NSPanel] = [:]
    private var fanShown = false
    /// Reactive stack hint (peek edge / fan side / fanned) shared into the featured card's SwiftUI content.
    private let stackModel = VMMonitorPiPStackModel()
    /// The `AppStore` from the most recent `show`, so a hover (which originates in a tracking-area
    /// callback, not a RootView call) can build fan cards without threading the store through.
    private var currentStore: AppStore?

    /// Which windows the cursor is currently over — the featured one keys on `"featured"`, each fan card
    /// on its session's raw id. The fan stays open while this is non-empty and collapses (after a short
    /// grace) once it drains, so crossing the gaps between cards doesn't dismiss it.
    private var hoveredTokens: Set<String> = []
    private static let featuredToken = "featured"
    /// Debounces collapse so moving the cursor between the featured window and a fan card — briefly over
    /// neither — doesn't retract the fan.
    private var collapseTask: Task<Void, Never>?
    private static let collapseGrace: Duration = .milliseconds(250)

    /// Gap between adjacent fanned cards so they never overlap (they slide clear of one another).
    private static let fanGap: CGFloat = 12
    private static let fanOutDuration: TimeInterval = 0.30
    private static let fanInDuration: TimeInterval = 0.22

    private override init() { super.init() }

    /// Show (or update) the floating PiP. `session` is the featured guest; `candidates` is the ordered
    /// background sessions (featured first) that the deck fans out to. Idempotent: re-showing the same
    /// featured chat just refreshes the stack hint and brings it forward. Respects a manual close.
    func show(session: Session, candidates: [Session], store: AppStore) {
        // The user closed the PiP for exactly this chat's VM — honor that until the chat changes.
        if dismissedSession == session.id { return }
        dismissedSession = nil
        currentStore = store
        self.candidates = candidates

        if let panel {
            if shownSession != session.id {
                panel.contentView = featuredContainer(for: session, store: store)
                shownSession = session.id
            }
            updateStackHint()
            if !panel.isVisible { panel.orderFrontRegardless() }
            VMMonitorPiPState.shared.setVisibleSession(session.id)
            return
        }

        let panel = makePanel()
        panel.delegate = self
        panel.contentView = featuredContainer(for: session, store: store)
        Self.positionTopTrailing(panel)
        panel.orderFrontRegardless()
        self.panel = panel
        self.shownSession = session.id
        updateStackHint()
        VMMonitorPiPState.shared.setVisibleSession(session.id)
    }

    /// Retract the PiP (no background chat has a VM, the docked monitor took over, or the setting was
    /// turned off). Keeps the panel instance for reuse and clears any manual-dismissal so a returning VM
    /// shows again.
    func hide() {
        collapseFan(animated: false)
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
        collapseFan(animated: false)
        panel.orderOut(nil)
        VMMonitorPiPState.shared.setVisibleSession(nil)
    }

    /// The ⌘W close sticks for the current chat's VM until the user switches chats.
    func windowWillClose(_ notification: Notification) {
        collapseFan(animated: false)
        dismissedSession = shownSession
        VMMonitorPiPState.shared.setVisibleSession(nil)
    }

    /// Keep the peek/fan side pointed at open space as the user drags the featured window around.
    func windowDidMove(_ notification: Notification) {
        updateStackHint()
    }

    // MARK: - Stack hint

    /// Refresh the resting stack hint from the current candidates and window position: peek a card edge
    /// only when there are other VMs, on whichever side has room to fan.
    private func updateStackHint() {
        stackModel.hasOthers = candidates.count > 1
        if let panel { stackModel.fanRight = Self.fansRight(for: panel.frame, screen: panel.screen) }
    }

    // MARK: - Fan-out

    /// Fan the deck open: a sibling PiP window per non-featured background VM. Each starts stacked exactly
    /// behind the featured card (and ordered below it) and **slides out from behind** it — and from behind
    /// the card ahead of it — into a non-overlapping row straight off to the side. Cheap to tear down: the
    /// windows (and their captures) exist only while hovering.
    private func fanOut(store: AppStore) {
        guard let panel, candidates.count > 1 else { return }
        let others = candidates.filter { $0.id != shownSession }
        guard !others.isEmpty else { return }
        collapseFan(animated: false)  // clear any stragglers before rebuilding
        let right = Self.fansRight(for: panel.frame, screen: panel.screen)
        stackModel.fanRight = right
        stackModel.fanned = true
        let slots = Self.fanSlots(around: panel.frame, screen: panel.screen, count: others.count, right: right)

        // Slide each card out from *behind* the one ahead of it: card 0 sits just under the featured
        // window, card 1 just under card 0, and so on, all starting fully occluded at the featured frame.
        var below = panel.windowNumber
        var animations: [(NSPanel, NSRect)] = []
        for (index, session) in others.enumerated() {
            let card = makePanel()
            card.contentView = fanContainer(for: session, store: store)
            card.setFrame(panel.frame, display: false)
            card.order(.below, relativeTo: below)
            below = card.windowNumber
            fanPanels[session.id] = card
            animations.append((card, index < slots.count ? slots[index] : panel.frame))
        }
        fanShown = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fanOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for (card, slot) in animations { card.animator().setFrame(slot, display: true) }
        }
    }

    /// Retract every fanned card (sliding them back behind the featured window when `animated`) and drop
    /// their hover tokens — the featured window's is kept if the cursor is still over it. Cancels the
    /// pending collapse timer and un-hides the resting peek.
    private func collapseFan(animated: Bool) {
        collapseTask?.cancel()
        collapseTask = nil
        let cards = Array(fanPanels.values)
        fanPanels.removeAll()
        fanShown = false
        stackModel.fanned = false
        hoveredTokens = hoveredTokens.intersection([Self.featuredToken])
        guard !cards.isEmpty else { return }
        guard animated, let home = panel?.frame else {
            for card in cards { card.orderOut(nil) }
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fanInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for card in cards { card.animator().setFrame(home, display: true) }
        }, completionHandler: {
            // AppKit fires this on the main thread once the slide-back finishes; assert that isolation
            // so ordering the (main-actor) windows out doesn't trip Swift 6 concurrency checking.
            MainActor.assumeIsolated { for card in cards { card.orderOut(nil) } }
        })
    }

    /// Promote a fanned card to the featured "top" window. Records the pick as a transient bias
    /// (`userFeaturedSessionID`) that RootView keeps until the VM stops or its chat opens, optimistically
    /// swaps the featured window's content so the click feels instant, and collapses the fan.
    private func select(_ session: Session, store: AppStore) {
        VMMonitorPiPState.shared.userFeaturedSessionID = session.id
        if let panel, shownSession != session.id {
            panel.contentView = featuredContainer(for: session, store: store)
            shownSession = session.id
            updateStackHint()
            VMMonitorPiPState.shared.setVisibleSession(session.id)
        }
        collapseFan(animated: false)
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
            self.collapseFan(animated: true)
        }
    }

    // MARK: - Geometry

    /// Which side the deck fans toward: whichever has more room between the featured window and the edge
    /// of its screen, so the cards slide into open space rather than off-screen. Defaults to the right.
    private static func fansRight(for featured: NSRect, screen: NSScreen?) -> Bool {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return true }
        let roomRight = visible.maxX - featured.maxX
        let roomLeft = featured.minX - visible.minX
        return roomRight >= roomLeft
    }

    /// Frames for `count` fan cards laid out **straight to the side** in a single row — same height/`y` as
    /// the featured window, stepped by a full card width plus a gap so they never overlap. Each is clamped
    /// inside the visible frame. Computed from the live featured frame, so it follows a dragged window.
    static func fanSlots(around featured: NSRect, screen: NSScreen?, count: Int, right: Bool) -> [NSRect] {
        let size = featured.size
        let visible = (screen ?? NSScreen.main)?.visibleFrame
        let direction: CGFloat = right ? 1 : -1
        let step = size.width + fanGap
        return (1...max(count, 1)).prefix(count).map { i in
            var x = featured.origin.x + direction * step * CGFloat(i)
            if let visible { x = min(max(x, visible.minX), visible.maxX - size.width) }
            return NSRect(x: x, y: featured.origin.y, width: size.width, height: size.height)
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

    /// The featured window's content: the live monitor, wrapped in the reactive stack hint (a peeking
    /// card edge when other background VMs exist), draggable anywhere, and hover-tracked so entering it
    /// fans the deck.
    private func featuredContainer(for session: Session, store: AppStore) -> NSView {
        let monitor = VMMonitorPanel(session: session, isPictureInPicture: true)
            .environment(store)
            .frame(minWidth: 240, minHeight: 150)
        let root = AnyView(
            VMMonitorPiPStackHint(model: stackModel) { monitor }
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

/// The featured PiP card's *stack hint*: when other background VMs are available (`model.hasOthers`) and
/// the deck isn't fanned open (`!model.fanned`), the edge of one more card peeks out on the fan side —
/// hinting there's a card behind this one and which way it slides. The live `content` is inset a few
/// points on that side to reveal the peek, and the hint fades away as the real cards slide out.
private struct VMMonitorPiPStackHint<Content: View>: View {
    let model: VMMonitorPiPStackModel
    @ViewBuilder let content: () -> Content
    private let peek: CGFloat = 8

    var body: some View {
        let showing = model.hasOthers && !model.fanned
        ZStack {
            if showing {
                // A card tucked behind this one, its rounded edge peeking out on the fan side. A dark
                // gray (not the monitor's black) plus a hairline border so the edge reads as a *separate*
                // card behind, not just a seam.
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(white: 0.17))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    .transition(.move(edge: model.fanRight ? .trailing : .leading).combined(with: .opacity))
            }
            content()
                .padding(model.fanRight ? .trailing : .leading, showing ? peek : 0)
        }
        .animation(.easeOut(duration: 0.18), value: showing)
    }
}
