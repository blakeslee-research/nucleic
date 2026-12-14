import AppKit
import ObjectiveC
import os
import NucleicExceptionGuard

// File scope so the swizzled replacements — which run from an AppKit animation callback outside any
// actor-isolated instance — can log without capturing MainActor-isolated state (same reason as
// `guardedPopoverLog` and `windowOrderingGuardLog`).
private let swipeAnimationGuardLog = Logger(subsystem: "com.nucleic", category: "sidebar-swipe")

/// Keeps an `NSTableView` row-action (swipe) animation that finishes against a recycled row view
/// from terminating the app, so the sidebar can keep its swipe actions on macOS 27.
///
/// **The crash this exists for** — canary builds 975 and 981
/// (`nucleic-canary-2026-08-04-223755.ips`):
///
/// SwiftUI's `List` is an `NSTableView`, and `.swipeActions` are `NSTableViewRowAction`s animated by
/// `NSTableRowData`. When a row sits swiped open and anything rebuilds the list — one of our own
/// actions pulling its row out from under the swipe, or, far more often, an unrelated live update
/// (a session changing status, a token count ticking) — SwiftUI can recycle that row view while
/// AppKit still holds it for the in-flight animation. `-[NSTableRowData animationDidEnd:]` then runs
/// its cleanup against a view that is already gone, and the static
/// `_updateActionButtonPositionsForRowView` it calls into raises.
///
/// That raise is unsurvivable in a way the popover and window-ordering ones are not, and for a
/// different reason than either: it comes out of a display-link callback, so AppKit's own event-loop
/// `@try` is nowhere on the stack and neither is any frame of ours. There is no call site to wrap —
/// the throwing frame is reached only from AppKit's animation machinery — so the exception unwinds
/// to the top of the thread and `_objc_terminate` ends the process.
///
/// Which is why the previous mitigation could not work and the surface was switched off instead:
/// ``RootView.afterSwipeDismissal`` delays *our* mutation past the animation, but the recycling
/// that actually triggers this is someone else's update, and no amount of delay on our side moves
/// that. Removing the feature removed the only path that opened a swipe; it did not close the path
/// that throws.
///
/// This closes it, by the one method available for a frame we do not call: replace
/// `animationDidEnd:` / `animationDidStop:` with versions that invoke the original *through*
/// ``NUCCatchException``. The `@try` now sits directly beneath the throw, so the unwind stops in our
/// replacement instead of crossing AppKit's callback and dying at the top of the thread. Nothing
/// else changes: on the overwhelmingly common non-throwing path the original runs and returns
/// exactly as before, one zero-cost exception frame poorer.
///
/// What is given up when it *does* throw: the rest of that callback's cleanup — reuse-queueing the
/// row views animated away, and clearing the animation bookkeeping. That work concerns a row view
/// SwiftUI has already released, and the next list update re-runs the same teardown against live
/// state, so the cost of catching is a row view that lingers until then. Set against process death,
/// mid-swipe, on a background list update the user did not cause.
///
/// Not swizzled: `animation:didReachProgressMark:`, the third `NSTableRowData` animation callback.
/// It runs *during* the animation, while the row view is still alive and the recycle has not
/// happened yet; guarding it would broaden the swizzle past the failure actually observed.
///
/// **The second path — macOS 27.2** (canary 0.10.35 (1056), `crash-1214`, after archiving from
/// the sidebar):
///
/// 27.2 reworked the swipe. `NSTableRowData` now drives it with a *handler-based* `NSAnimation`
/// rather than as that animation's delegate, so the throw arrives per frame instead of at the end:
///
///     -[NSAnimation setCurrentProgress:]
///       -[NSAnimation _callHandlerWithProgress:didStop:didFinish:]
///         -[NSTableRowData _setSwipeAmount:fromSwipe:]
///           -[NSTableRowData _updateActionButtonPositionsForRowView:edge:exposedPercentage:]  ← raises
///
/// `animationDidEnd:` is never reached on that path, so the guard above was bypassed. (On 27.0
/// `NSTableRowData` has neither `_setSwipeAmount:fromSwipe:` nor the button-positioning method;
/// both are new in 27.2.) The trigger is the same as before: the list rebuilds under a row whose
/// swipe is still animating. Archiving a run of chats with repeated full swipes does that on its
/// own. Each archive lands ``RootView/afterSwipeDismissal``'s delay after its swipe, which is
/// right in the middle of the *next* row's swipe.
///
/// The 27.2 table methods are private and new, and their exact signatures could not be checked.
/// So the guard sits one frame up, on `NSAnimation`'s handler call, which is present with the same
/// shape on 27.0 (`v@:fBB`). It is the one funnel through which an animation's progress, stop and
/// finish all reach the handler block, so one wrap covers all three. If a future AppKit drops or
/// reshapes it, the public `setCurrentProgress:` (`v@:f`) is wrapped instead. That covers the
/// per-frame path in the crash, though not a handler that runs from `stopAnimation`.
///
/// The cost is scope: this wraps *every* handler-based `NSAnimation` in the process, not only the
/// table's. All of those are AppKit internals here (Nucleic creates none). An exception from any of
/// them would otherwise reach a display-link callback with no `@try` above it and end the process,
/// so catching it changes a crash into a logged fault and nothing else.
@MainActor
enum SidebarSwipeAnimationGuard {
    /// Installs the guard once per process. Idempotent and cheap to call from a view body — after
    /// the first call this is a single lazy-initialization check.
    static func install() { _ = installSwizzles }

    /// The animation-completion callbacks AppKit invokes on `NSTableRowData` once a row-action
    /// animation finishes or is cut short. Both take a single object and return void, so one
    /// signature covers the pair.
    nonisolated static let guardedSelectors = ["animationDidEnd:", "animationDidStop:"]

    /// `NSAnimation`'s private funnel into a handler-based animation's block (the 27.2 swipe
    /// path): `void (id self, SEL _cmd, float progress, BOOL didStop, BOOL didFinish)`.
    nonisolated static let handlerSelector = "_callHandlerWithProgress:didStop:didFinish:"

    /// The public fallback for ``handlerSelector``: `void (id self, SEL _cmd, float progress)`.
    nonisolated static let progressSelector = "setCurrentProgress:"

    /// Which selectors this OS actually let us wrap — the `NSTableRowData` callbacks by bare name,
    /// the `NSAnimation` one prefixed `NSAnimation.`. Read by the tests, which treat a short list
    /// as a failure worth reporting rather than a quiet loss of protection.
    private(set) static var installedSelectors: [String] = []

    /// The ObjC type encoding both callbacks must have for the replacement below to be
    /// ABI-compatible: `void (id self, SEL _cmd, id animation)`. AppKit spells its encodings with
    /// byte offsets interleaved (`v24@0:8@16`), which say nothing about the shape, so they are
    /// stripped before the comparison.
    nonisolated static func hasExpectedShape(_ encoding: String) -> Bool {
        shape(of: encoding) == "v@:@"
    }

    /// The encoding with its byte offsets stripped: `v28@0:8f16B20B24` → `v@:fBB`.
    nonisolated static func shape(of encoding: String) -> String {
        encoding.filter { !$0.isNumber }
    }

    /// Runs `body` — one call through to an AppKit animation callback — with any `NSException` it
    /// raises caught in *this* frame, so the unwind stops here instead of leaving AppKit's
    /// display-link callback for the top of the thread. Returns whether it completed normally.
    ///
    /// `nonisolated` because it is called from the swizzled replacement, which AppKit invokes with
    /// no knowledge of Swift actors.
    @discardableResult
    nonisolated static func containing(_ label: String, _ body: () -> Void) -> Bool {
        guard let exception = NUCCatchException(body) else { return true }
        swipeAnimationGuardLog.fault(
            """
            Row-action animation callback \(label, privacy: .public) raised \
            \(exception.name.rawValue, privacy: .public): \
            \(exception.reason ?? "no reason", privacy: .public) — caught; the row view it \
            animated had already been recycled
            """)
        return false
    }

    private static let installSwizzles: Void = {
        // A private class, so it is resolved by name and its absence is survivable: a future AppKit
        // that renames or drops it leaves the app unguarded rather than mis-swizzled, which is the
        // right way round — the swipe surface still works, and the crash it guards is one AppKit
        // would have had to change this machinery to still produce.
        guard let rowData = NSClassFromString("NSTableRowData") else {
            swipeAnimationGuardLog.notice("NSTableRowData is absent — sidebar swipe guard not installed")
            return
        }
        for name in guardedSelectors {
            let selector = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(rowData, selector) else {
                swipeAnimationGuardLog.notice(
                    "NSTableRowData has no \(name, privacy: .public) — not guarded")
                continue
            }
            // Verify the signature before rewriting it. Calling through a mismatched
            // `@convention(c)` cast would be undefined behavior, and a private method is exactly
            // the kind that can change shape between OS releases — so a surprise here declines to
            // install rather than guessing.
            let encoding = method_getTypeEncoding(method).map { String(cString: $0) } ?? ""
            guard hasExpectedShape(encoding) else {
                swipeAnimationGuardLog.fault(
                    """
                    NSTableRowData \(name, privacy: .public) has unexpected encoding \
                    \(encoding, privacy: .public) — not guarded
                    """)
                continue
            }
            typealias AnimationCallback = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(
                method_getImplementation(method), to: AnimationCallback.self)
            let replacement: @convention(block) (AnyObject, AnyObject?) -> Void = { target, animation in
                containing(name) { original(target, selector, animation) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
            installedSelectors.append(name)
        }
        if let installed = installAnimationHandlerGuard() { installedSelectors.append(installed) }
    }()

    /// Wraps ``handlerSelector`` on `NSAnimation` or, failing that, ``progressSelector`` — see the
    /// type's documentation for the 27.2 path this covers and why it is placed here. Returns the
    /// label of what was wrapped, or `nil` if neither could be.
    ///
    /// The method is swapped on `NSAnimation` itself, so it covers every subclass that does not
    /// override it, plus every override that calls `super`.
    ///
    /// `nonisolated` so the replacement blocks formed here inherit no actor isolation: unlike the
    /// table's delegate callbacks, an `NSAnimation` may run `.nonblockingThreaded`, off the main
    /// thread.
    nonisolated private static func installAnimationHandlerGuard() -> String? {
        let animation: AnyClass = NSAnimation.self
        let handler = NSSelectorFromString(handlerSelector)
        if let method = class_getInstanceMethod(animation, handler),
           shape(of: method_getTypeEncoding(method).map { String(cString: $0) } ?? "") == "v@:fBB" {
            typealias Handler = @convention(c) (AnyObject, Selector, Float, ObjCBool, ObjCBool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Handler.self)
            let replacement: @convention(block) (AnyObject, Float, ObjCBool, ObjCBool) -> Void = {
                target, progress, didStop, didFinish in
                containing("NSAnimation.\(handlerSelector)") {
                    original(target, handler, progress, didStop, didFinish)
                }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
            return "NSAnimation.\(handlerSelector)"
        }
        swipeAnimationGuardLog.notice(
            """
            NSAnimation \(handlerSelector, privacy: .public) is absent or reshaped — guarding \
            \(progressSelector, privacy: .public) instead
            """)
        let progress = NSSelectorFromString(progressSelector)
        guard let method = class_getInstanceMethod(animation, progress) else { return nil }
        let encoding = method_getTypeEncoding(method).map { String(cString: $0) } ?? ""
        guard shape(of: encoding) == "v@:f" else {
            swipeAnimationGuardLog.fault(
                """
                NSAnimation \(progressSelector, privacy: .public) has unexpected encoding \
                \(encoding, privacy: .public) — not guarded
                """)
            return nil
        }
        typealias Progress = @convention(c) (AnyObject, Selector, Float) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Progress.self)
        let replacement: @convention(block) (AnyObject, Float) -> Void = { target, value in
            containing("NSAnimation.\(progressSelector)") { original(target, progress, value) }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return "NSAnimation.\(progressSelector)"
    }
}
