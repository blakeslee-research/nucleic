import AppKit
import os
import NucleicExceptionGuard

// File scope so the deferred retry — which runs outside any actor-isolated instance — can log
// without capturing MainActor-isolated state (same reason as `guardedPopoverLog`).
private let windowOrderingGuardLog = Logger(subsystem: "com.nucleic", category: "window-ordering")

/// Orders windows through the ObjC exception guard, so the macOS 27 beta's stale autofill
/// `NSRemoteView` can't corrupt the Swift concurrency runtime on its way out of an AppKit call.
///
/// **The crash this exists for** — canary build 975, `nucleic-canary-2026-08-04-214420.ips`:
///
/// The OS bug is the one ``GuardedPopover`` already documents: the password-autofill completion
/// list AppKit attaches to secure text fields is a remote view served by
/// `SafariPlatformSupport.Helper`, and on the 27 beta its window-order observer can outlive its
/// panel — left observing with a nil expected window, so it asserts
/// (`NSInternalInconsistencyException`) the next time anything orders a window on screen. What
/// build 975 showed is that this is **not popover-specific**: the notification it chokes on is
/// posted by `-[NSWindow _reallyDoOrderWindowAboveOrBelow:]`, so *every* window this process
/// orders in is exposed. There it fired under `MacVMComputerSurface.activate`'s
/// `orderFrontRegardless`, materializing an off-screen VM surface.
///
/// The reason that has to be caught *at the call site*, rather than left to whoever swallows it:
/// `activate` is `async`, so the throw was inside a main-actor job and the unwind crossed the
/// concurrency runtime's frames. `libswift_Concurrency` is built without exception cleanups, so
/// `swift_job_run`'s stack-allocated `ExecutorTrackingInfo` is never popped from the thread-local
/// it registered itself in — and from then on `ExecutorTrackingInfo::current()` on the main thread
/// points into a dead stack frame. Every later isolation check reads its "active executor" out of
/// that frame: harmless while the bytes are stale-but-plausible, fatal once the stack is reused.
/// Build 975 died five minutes after the throw, in SwiftUI's own pointer hit test
/// (`PointerBridge.mouseMoved` → `NSViewResponder.platformCurrentEvent` → `MainActor
/// .assumeIsolated` → `swift_task_isCurrentExecutorWithFlags` → `swift_getObjectType` on what by
/// then was a main-thread stack address). The unified log has the pair: the ViewBridge assertion
/// at 21:39:09.815, the segfault at 21:44:15.
///
/// That is the same corruption behind canary 889 (see Package.swift), which is why the fix there —
/// `-disable-dynamic-actor-isolation` — could only ever be a partial one: it drops the checks the
/// compiler inserts into *our* target, and leaves every check compiled into SwiftUI. Dodging
/// callers can't fix this; the throw's unwind path is the bug, so that's what this closes.
@MainActor
enum GuardedWindowOrdering {
    /// Delay before the single retry. Per the unified log the throwing ViewBridge service
    /// terminates itself within ~40 ms of the first throw ("terminated following Error …
    /// NSViewBridgeErrorException"), so one deferred attempt lands — same constant and same
    /// reasoning as ``GuardedPopover``.
    static let retryDelay: TimeInterval = 0.1

    /// Runs `body` — an AppKit window-ordering call — with any `NSException` it raises caught in
    /// *this* frame, so the unwind stops here instead of crossing the caller's Swift frames.
    /// Returns whether it completed without throwing.
    ///
    /// A throw leaves AppKit's ordering half-done (the assertion fires from the
    /// will-order-on-screen notification, before the window is actually ordered), so a failure is
    /// retried once on a later run-loop turn rather than dropped — otherwise a surface that threw
    /// would stay off-screen and render blank.
    @discardableResult
    static func perform(
        _ label: String, retriesLeft: Int = 1, _ body: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        guard let exception = NUCCatchException({ body() }) else { return true }
        windowOrderingGuardLog.fault(
            """
            \(label, privacy: .public) raised \(exception.name.rawValue, privacy: .public): \
            \(exception.reason ?? "no reason", privacy: .public) — \
            \(retriesLeft > 0 ? "retrying" : "giving up", privacy: .public)
            """)
        guard retriesLeft > 0 else { return false }
        // A plain run-loop turn, not a `Task`: the retry can throw the same way, and the fewer
        // concurrency frames under an AppKit call that might unwind, the better.
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) {
            perform(label, retriesLeft: retriesLeft - 1, body)
        }
        return false
    }
}

/// The guarded ordering calls. Every one of these is a drop-in for the `NSWindow` method it names
/// and should be preferred over it everywhere in the app — see ``GuardedWindowOrdering`` for why an
/// unguarded one is not just a crash risk but a runtime-corruption risk.
///
/// `orderOut` is guarded too, even though the assertion is on the *will-order-on-screen*
/// notification: ordering out the key window makes AppKit order its successor **in**, so it reaches
/// the same path.
///
/// No `sender:` parameter: every ordering call in the app passes `nil`, and dropping it keeps the
/// retry's captured closure `Sendable` (an `Any?` sender would not be).
extension NSWindow {
    func guardedOrderFrontRegardless() {
        GuardedWindowOrdering.perform("orderFrontRegardless") { [weak self] in
            self?.orderFrontRegardless()
        }
    }

    func guardedMakeKeyAndOrderFront() {
        GuardedWindowOrdering.perform("makeKeyAndOrderFront") { [weak self] in
            self?.makeKeyAndOrderFront(nil)
        }
    }

    func guardedOrderOut() {
        GuardedWindowOrdering.perform("orderOut") { [weak self] in self?.orderOut(nil) }
    }
}
