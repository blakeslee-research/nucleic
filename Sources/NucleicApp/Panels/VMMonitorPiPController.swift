import SwiftUI
import AppKit
import NucleicCore

/// **Picture-in-Picture VM monitor.** A small always-on-top window that shows the open chat's live VM
/// screen so the user can keep watching the guest while working in — and over — any other window, even
/// another app. It hosts the same read-only ``VMMonitorPanel`` the in-chat monitor uses, so like every
/// other VM interface surface it is **look-only**: it merely polls and renders the guest framebuffer
/// (no `VZVirtualMachineView`, no key window, no synthesized HID), and therefore **never captures the
/// host's mouse or keyboard**. The floating window itself is a non-activating panel that can't become
/// key/main, so clicking or dragging it never steals focus or routes input at the guest.
///
/// Driven by `RootView.watchAutoVMMonitor`: while the "Float VM monitors in Picture in Picture" setting
/// is on (default) and the open chat has a VM running, the PiP follows the conversation — appearing for
/// that chat's guest and retracting when the chat has none. A manual close sticks until the user
/// switches chats (or the VM goes away), so the driver doesn't fight the red button.
@MainActor
final class VMMonitorPiPController: NSObject, NSWindowDelegate {
    static let shared = VMMonitorPiPController()

    private var panel: NSPanel?
    /// The session the PiP is currently rendering, so content is rebuilt only when the chat changes.
    private var shownSession: SessionID?
    /// The session whose PiP the user explicitly closed — kept closed until they switch chats (or its
    /// VM disappears), so the 2-second auto-driver doesn't immediately reopen it under them.
    private var dismissedSession: SessionID?

    private override init() { super.init() }

    /// Show (or update) the floating PiP for `session`'s VM. Idempotent: re-showing the same chat just
    /// brings it forward. Respects a manual close for that same chat.
    func show(session: Session, store: AppStore) {
        // The user closed the PiP for exactly this chat's VM — honor that until the chat changes.
        if dismissedSession == session.id { return }
        dismissedSession = nil

        if let panel {
            if shownSession != session.id {
                panel.contentView = hostingView(for: session, store: store)
                panel.title = Self.title(for: session)
                shownSession = session.id
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }

        // A HUD-styled, non-activating utility panel: dark PiP chrome with a close button, resizable,
        // draggable by its background. `.nonactivatingPanel` keeps a click from activating the app, and
        // `NonKeyPanel` refuses key/main outright — belt-and-suspenders against ever capturing input.
        let panel = NonKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow, .hudWindow],
            backing: .buffered, defer: false)
        panel.title = Self.title(for: session)
        panel.contentView = hostingView(for: session, store: store)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        // Float above every other window — and every other app: a raised level, visible across Spaces
        // and over full-screen apps, and staying put when Nucleic isn't frontmost (that's the point of
        // a PiP). The guest screen is 16:10, so lock the frame to it (content letterboxes anyway).
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.aspectRatio = NSSize(width: 16, height: 10)
        Self.positionTopTrailing(panel)
        panel.orderFrontRegardless()
        self.panel = panel
        self.shownSession = session.id
    }

    /// Retract the PiP (the open chat has no VM, or the setting was turned off). Keeps the panel
    /// instance for reuse and clears any manual-dismissal so a returning VM shows again.
    func hide() {
        panel?.orderOut(nil)
        shownSession = nil
        dismissedSession = nil
    }

    /// The red-button / ⌘W close sticks for the current chat's VM until the user switches chats.
    func windowWillClose(_ notification: Notification) {
        dismissedSession = shownSession
    }

    private func hostingView(for session: Session, store: AppStore) -> NSHostingView<some View> {
        NSHostingView(
            rootView: VMMonitorPanel(session: session)
                .environment(store)
                .frame(minWidth: 240, minHeight: 150))
    }

    private static func title(for session: Session) -> String { "VM Monitor" }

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
}

/// A panel that refuses to become key or main, so it can never route the host's keyboard/mouse at the
/// guest — the read-only PiP monitor only ever displays a captured frame. Its close/resize/drag controls
/// still work (those are mouse-driven and need no key status).
private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
