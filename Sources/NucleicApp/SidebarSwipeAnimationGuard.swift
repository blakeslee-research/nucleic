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
@MainActor
enum SidebarSwipeAnimationGuard {
    /// Installs the guard once per process. Idempotent and cheap to call from a view body — after
    /// the first call this is a single lazy-initialization check.
    static func install() { _ = installSwizzles }

    /// The animation-completion callbacks AppKit invokes on `NSTableRowData` once a row-action
    /// animation finishes or is cut short. Both take a single object and return void, so one
    /// signature covers the pair.
    nonisolated static let guardedSelectors = ["animationDidEnd:", "animationDidStop:"]

    /// Which of ``guardedSelectors`` this OS actually let us wrap. Read by the tests, which treat
    /// a short list as a failure worth reporting rather than a quiet loss of protection.
    private(set) static var installedSelectors: [String] = []

    /// The ObjC type encoding both callbacks must have for the replacement below to be
    /// ABI-compatible: `void (id self, SEL _cmd, id animation)`. AppKit spells its encodings with
    /// byte offsets interleaved (`v24@0:8@16`), which say nothing about the shape, so they are
    /// stripped before the comparison.
    nonisolated static func hasExpectedShape(_ encoding: String) -> Bool {
        encoding.filter { !$0.isNumber } == "v@:@"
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
    }()
}
