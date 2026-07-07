import SwiftUI
import AppKit

/// Works around a macOS 26 Liquid Glass quirk: the window's unified-toolbar material
/// stops compositing after the window is occluded (covered by another window) or the
/// app goes idle, leaving the toolbar a flat fill — showing the BuildBanner color flat
/// beneath it — until a manual window resize forces it to re-render. `.toolbarBackground`
/// guarantees the toolbar *has* a material, but can't keep that material from going
/// dormant.
///
/// We can't observe the dropout directly, but it's reliably cured by a relayout (the
/// resize the user reaches for). So we reproduce that relayout by nudging the window frame a
/// pixel and immediately back. The two `setFrame` calls coalesce within one runloop pass, so
/// there's no visible jump, but the toolbar re-composites its glass.
///
/// The nudge runs on two schedules. Discrete AppKit events that are known to leave the
/// material dormant — the window being revealed, refocused, un-minimized, or moved to another
/// display, and the app reactivating or un-hiding — fire it immediately. But the material also
/// drops *while the window stays key and frontmost* (the toolbar re-renders constantly as the
/// sidebar tracks live session state, and any of those re-renders can drop it) with no
/// notification to hang a repair on. A low-frequency heartbeat covers that gap: the same
/// invisible nudge, reapplied every second-and-a-half while the window is up, so a mid-use
/// dropout self-heals within a beat instead of sitting broken until the next focus change.
struct ToolbarGlassKeeper: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        // The host view isn't in a window yet during `makeNSView`; the MainActor hop
        // lets `view.window` resolve first (same pattern as `SidebarColumnConfigurator`).
        Task { @MainActor in coordinator.attach(to: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        Task { @MainActor in coordinator.attach(to: nsView.window) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var heartbeat: Timer?

        /// Idempotent: registers once for the window / app events that leave the toolbar
        /// material dormant, and starts the heartbeat that catches dropouts no event covers.
        func attach(to window: NSWindow?) {
            guard observers.isEmpty, let window else { return }
            self.window = window
            let center = NotificationCenter.default
            // Window-scoped triggers: the material commonly drops while the window is
            // occluded, unfocused, minimized, or on another display, and doesn't resume
            // when that resolves.
            let windowEvents: [NSNotification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeScreenNotification,
            ]
            // App-scoped triggers: reactivating or un-hiding the app after it sat in the
            // background is the other common cause.
            let appEvents: [NSNotification.Name] = [
                NSApplication.didBecomeActiveNotification,
                NSApplication.didUnhideNotification,
            ]
            observers =
                windowEvents.map { name in
                    center.addObserver(forName: name, object: window, queue: .main) {
                        [weak self] _ in MainActor.assumeIsolated { self?.repairIfVisible() }
                    }
                }
                + appEvents.map { name in
                    center.addObserver(forName: name, object: nil, queue: .main) {
                        [weak self] _ in MainActor.assumeIsolated { self?.repairIfVisible() }
                    }
                }

            // Heartbeat for the dropouts no event announces (see the type doc). `.common`
            // mode so it keeps firing during runloop tracking; `repairIfVisible` bails out
            // when the window is hidden or being live-resized, so the beat is a no-op unless
            // there's actually a visible, settled window to repair.
            let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.repairIfVisible() }
            }
            RunLoop.main.add(timer, forMode: .common)
            heartbeat = timer
        }

        private func repairIfVisible() {
            guard let window, window.occlusionState.contains(.visible),
                  !window.inLiveResize else { return }
            let frame = window.frame
            guard frame.height > 2 else { return }
            // Shrink by a pixel (anchored at the top edge — AppKit's origin is
            // bottom-left, so raise the origin as height drops) then restore. Shrinking
            // rather than growing avoids fighting the screen's bottom/top bounds.
            var nudged = frame
            nudged.size.height -= 1
            nudged.origin.y += 1
            window.setFrame(nudged, display: false)
            window.setFrame(frame, display: true)
        }
        // No deinit-time observer removal: this coordinator lives for the window's
        // session (same as `SidebarColumnController`'s resize observer), and the blocks
        // capture `self` weakly, so a stale registration is harmless.
    }
}
