import SwiftUI
import AppKit
import ObjectiveC
import os

// File scope so the swizzled `setLevel:` replacement — which runs outside any actor — can use it
// without capturing MainActor-isolated state (same reason as `guardedPopoverLog`).
private let windowOrderingLog = Logger(subsystem: "com.nucleic", category: "window-ordering")

/// Keeps the main window an *ordinary* window: level `.normal`, and none of the collection
/// behaviors that exempt a window from normal stacking.
///
/// The bug this exists for: intermittently the main window would refuse to go behind another
/// app's window when that window was clicked, and paint over the Dock and over menus pulled
/// down from the menu bar. Those are not three bugs — they're one. A window's stacking is
/// decided entirely by its `level` (the WindowServer's `kCGWindowLayer`), and on this machine
/// the Dock sits at layer 20, the menu bar at 24, and an open menu at 101. Any window that
/// outranks the app's own windows *at all* stops backgrounding; one raised far enough also
/// clears the Dock and menus. A window can also stop behaving like an ordinary window without
/// a level change at all — `.canJoinAllSpaces` / `.stationary` / `.fullScreenAuxiliary` are how
/// a utility panel opts out of normal window management, and on the main window they read to
/// the user as the same "it won't go away" symptom.
///
/// Nothing in Nucleic sets the main window's level deliberately — verified by inspection, and
/// this guard would be a no-op if that stayed true. But the app *does* elevate other windows
/// (`SettingsWindowConfigurator` floats Settings while it's key, `VMMonitorPiPController` and
/// `MacVMOperatorAssistController` run floating panels, `MacVMComputerSurface` floats its
/// off-screen VM surface). Any of those getting confused about *which* window it's adjusting is
/// a one-line mistake that strands the main window above everything, in a state nothing else in
/// the app ever clears; a level is sticky until someone sets it back, which is why the symptom
/// persists until relaunch and why it looks random.
///
/// One tempting explanation is ruled out: the app also hosts AppKit remote views — popovers —
/// which attach an `_NSPopoverWindow` as a *child* of ours, and a leaked one stays attached for
/// the session. That can't cause this. Measured on the host: `addChildWindow(_:ordered:)` clamps
/// the child's level *down* to the parent's, and raising a child afterwards leaves the parent at
/// its own layer. A child never promotes its parent. (The leak is still worth not having, and
/// `GuardedPopover` no longer creates one — but it is not this bug.)
///
/// So rather than guess at the culprit, this makes the invariant self-healing. It's cheap
/// (compare-and-set on a handful of window events), it can't mask a legitimate feature (nothing
/// legitimately raises this window), and — via ``WindowLevelOriginTracer`` on non-release builds
/// — it names whoever broke the invariant the next time it happens, so a recurrence is a
/// one-line diagnosis instead of another investigation.
struct MainWindowLevelGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        // No window during `makeNSView`; the hop lets `view.window` resolve (same pattern as
        // `ToolbarGlassKeeper` / `SidebarColumnConfigurator`).
        Task { @MainActor in context.coordinator.adopt(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in context.coordinator.adopt(nsView.window) }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []

        /// Idempotent: adopts the window once, then re-asserts the invariant on every SwiftUI
        /// update as well as on the AppKit events that bracket a stacking change.
        func adopt(_ window: NSWindow?) {
            guard let window else { return }
            if self.window !== window {
                detach()
                self.window = window
                MainWindowOrdering.markGuarded(window)
                WindowLevelOriginTracer.installIfDiagnostic()
                let center = NotificationCenter.default
                // App deactivation is the exact moment the user sees the bug — another app was
                // clicked and we didn't go behind it — so that's where correcting matters most.
                // The rest are the cheap places a drift is likely to have just landed: focus
                // changes, the window being covered/revealed, and AppKit's fullscreen exit
                // (during which enforcement is deliberately skipped, so re-assert after).
                let events: [(Notification.Name, Any?)] = [
                    (NSApplication.didResignActiveNotification, nil),
                    (NSApplication.didBecomeActiveNotification, nil),
                    (NSWindow.didBecomeKeyNotification, window),
                    (NSWindow.didResignKeyNotification, window),
                    (NSWindow.didChangeOcclusionStateNotification, window),
                    (NSWindow.didExitFullScreenNotification, window),
                ]
                for (name, object) in events {
                    observers.append(center.addObserver(forName: name, object: object, queue: .main) {
                        [weak self] _ in MainActor.assumeIsolated { self?.enforce() }
                    })
                }
            }
            enforce()
        }

        private func enforce() {
            guard let window else { return }
            MainWindowOrdering.restoreOrdinaryOrdering(of: window)
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            window = nil
        }
    }
}

/// What an inspected window has that an ordinary window shouldn't. Split out from the window
/// itself so the decision is a pure function over two values — testable without a WindowServer.
struct WindowOrderingDrift: Equatable {
    /// The offending level, when it wasn't `.normal`.
    var level: NSWindow.Level?
    /// The forbidden collection behaviors that were set, when any were.
    var behavior: NSWindow.CollectionBehavior?

    var isEmpty: Bool { level == nil && behavior == nil }

    /// Log-friendly description of what drifted, for the `.fault` line.
    var summary: String {
        var parts: [String] = []
        if let level { parts.append("level \(level.rawValue) (expected 0)") }
        if let behavior {
            let names: [(NSWindow.CollectionBehavior, String)] = [
                (.canJoinAllSpaces, "canJoinAllSpaces"),
                (.stationary, "stationary"),
                (.fullScreenAuxiliary, "fullScreenAuxiliary"),
            ]
            let set = names.filter { behavior.contains($0.0) }.map(\.1)
            parts.append("collectionBehavior [\(set.joined(separator: ", "))]")
        }
        return parts.joined(separator: ", ")
    }
}

@MainActor
enum MainWindowOrdering {
    /// Collection behaviors that make a window opt out of ordinary window management. Every one
    /// of these is legitimate on a floating utility panel and wrong on the main window: together
    /// they're how a window follows you across Spaces, ignores Exposé, and sits alongside another
    /// app's fullscreen space. `.fullScreenPrimary` — the one a normal zoomable window wants — is
    /// deliberately absent, and left alone.
    static let forbiddenBehavior: NSWindow.CollectionBehavior =
        [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

    /// The pure decision: given a window's level and collection behavior, what (if anything) is
    /// wrong for an ordinary document window?
    static func drift(
        level: NSWindow.Level, collectionBehavior: NSWindow.CollectionBehavior
    ) -> WindowOrderingDrift {
        let forbidden = collectionBehavior.intersection(forbiddenBehavior)
        return WindowOrderingDrift(
            level: level == .normal ? nil : level,
            behavior: forbidden.isEmpty ? nil : forbidden
        )
    }

    /// Whether it's safe to touch this window's ordering right now. AppKit owns both of these
    /// transitions and re-asserting mid-flight would fight it: a fullscreen window is in a space
    /// of AppKit's making, and a live resize is a frame animation we shouldn't interleave with
    /// (the same reason `ToolbarGlassKeeper` waits it out).
    static func isQuiescent(_ window: NSWindow) -> Bool {
        !window.styleMask.contains(.fullScreen) && !window.inLiveResize
    }

    /// Compare-and-set the invariant. Returns what it had to correct, or `nil` when the window
    /// was already fine (the overwhelmingly common case) or was mid-transition.
    @discardableResult
    static func restoreOrdinaryOrdering(of window: NSWindow) -> WindowOrderingDrift? {
        guard isQuiescent(window) else { return nil }
        let found = drift(level: window.level, collectionBehavior: window.collectionBehavior)
        guard !found.isEmpty else { return nil }
        if found.level != nil { window.level = .normal }
        if let behavior = found.behavior { window.collectionBehavior.subtract(behavior) }
        // `.fault` because reaching here means something in the app left the main window in a
        // state the user experiences as broken. It should never fire; if it does, the paired
        // tracer line (non-release builds) names the caller that set it.
        windowOrderingLog.fault(
            "Main window ordering drifted and was restored — \(found.summary, privacy: .public)")
        return found
    }

    // MARK: Guarded-window marking

    private nonisolated(unsafe) static var guardedKey: UInt8 = 0

    /// Tags the window the guard owns, so the tracer can watch exactly that one window and stay
    /// silent for every other window in the process — including the ones the app floats on
    /// purpose. An associated object rather than a stored reference: readable from the swizzled
    /// setter on any thread, and it can't keep a closed window alive.
    static func markGuarded(_ window: NSWindow) {
        objc_setAssociatedObject(window, &guardedKey, true, .OBJC_ASSOCIATION_RETAIN)
    }

    nonisolated static func isGuarded(_ window: NSWindow) -> Bool {
        objc_getAssociatedObject(window, &guardedKey) != nil
    }
}

/// Non-release diagnostic. Replaces `-[NSWindow setLevel:]` once, class-wide, with a version
/// that calls through unchanged but logs a backtrace when something raises the *guarded* window
/// above `.normal`. The guard above repairs the symptom; this is what identifies the cause,
/// because a stranded window level carries no record of who set it — by the time the user
/// notices, the call is long gone from every log.
///
/// Same shape as `FixedDividerCursorSuppressor`: `method_setImplementation` on the existing
/// method, no reclassing of any instance, and the replacement always invokes the original. The
/// added cost on the hot path is one associated-object read plus an integer compare, and the
/// window filter means the log only ever fires for the one window that must never be raised.
/// Gated to non-release channels so a shipping build carries no swizzle at all.
@MainActor
private enum WindowLevelOriginTracer {
    static func installIfDiagnostic() {
        guard BuildInfo.current.channel != .release else { return }
        _ = installSwizzle
    }

    private static let installSwizzle: Void = {
        let selector = #selector(setter: NSWindow.level)
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        // `NSInteger`, not `NSWindow.Level`: the method's ABI is a plain integer, and spelling it
        // that way keeps the block signature exactly what the runtime will call.
        typealias SetLevel = @convention(c) (NSWindow, Selector, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: SetLevel.self)
        let replacement: @convention(block) (NSWindow, Int) -> Void = { window, level in
            original(window, selector, level)
            guard level != NSWindow.Level.normal.rawValue, MainWindowOrdering.isGuarded(window)
            else { return }
            // Skip the frames for this block itself; the interesting caller is a few up.
            let stack = Thread.callStackSymbols.dropFirst(2).prefix(12).joined(separator: " ⏎ ")
            windowOrderingLog.fault(
                "Main window raised to level \(level, privacy: .public) by: \(stack, privacy: .public)")
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }()
}
