import SwiftUI
import AppKit
import NucleicCore

/// Standalone popup windows that host **ephemeral, out-of-project (Scratch) chats** — a full agent
/// with its tools running in a disposable scratch workspace, deliberately kept out of the main
/// window's sidebar/project layout. One window per scratch session, opened from the ⌘N composer's
/// **Ephemeral** button (or the New Scratch Chat command).
///
/// The main window renders exactly one session through `AppStore.openSession*`; a scratch chat lives
/// *off* that slot, so this window drives its session directly by id through the store's
/// session-scoped helpers (`liveSnapshot`/`subscribeLive`/`sendToSession`/…). Closing the window
/// hands off to `AppStore.handleEphemeralWindowClosed`, which discards a truly-ephemeral chat (and
/// its scratch dir) or leaves a Saved one in place.
@MainActor
final class EphemeralChatWindowController: NSObject, NSWindowDelegate {
    static let shared = EphemeralChatWindowController()

    /// Open windows, keyed by session id, so re-opening the same scratch chat refocuses its window.
    private var windows: [SessionID: NSWindow] = [:]

    private override init() { super.init() }

    /// Open (or refocus) the window for a scratch session.
    func open(sessionID: SessionID, store: AppStore) {
        if let window = windows[sessionID] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let content = EphemeralChatWindowView(sessionID: sessionID)
            .environment(store)
            .frame(minWidth: 420, minHeight: 360)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Scratch chat"
        window.contentViewController = NSHostingController(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        // Cascade so several scratch windows don't stack exactly on top of each other.
        window.setFrameOrigin(NSPoint(x: window.frame.origin.x + CGFloat(windows.count) * 28,
                                      y: window.frame.origin.y - CGFloat(windows.count) * 28))
        window.makeKeyAndOrderFront(nil)
        windows[sessionID] = window
    }

    /// A window closing (red button / ⌘W) discards a truly-ephemeral chat; a Saved one is kept and
    /// can be reopened later. `AppStore` makes that decision from its Saved set.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key,
              let store = (window.contentViewController as? NSHostingController<AnyView>) != nil
                ? nil : storeFor(window)
        else {
            // Fall through: still forget the window so it can reopen cleanly.
            if let window = notification.object as? NSWindow,
               let id = windows.first(where: { $0.value === window })?.key {
                windows.removeValue(forKey: id)
            }
            return
        }
        windows.removeValue(forKey: id)
        Task { await store.handleEphemeralWindowClosed(id) }
    }

    /// Recover the `AppStore` injected into the window's hosting controller so the close handler can
    /// call back into it. The rootView type is opaque, so read it back from the environment via the
    /// stored reference instead; kept simple by capturing the store per window.
    private var storesByWindow: [ObjectIdentifier: AppStore] = [:]
    private func storeFor(_ window: NSWindow) -> AppStore? { storesByWindow[ObjectIdentifier(window)] }
}
