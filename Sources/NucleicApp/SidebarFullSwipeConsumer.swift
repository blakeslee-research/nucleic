import AppKit
import ObjectiveC
import os

// File scope for the same reason as `swipeAnimationGuardLog`: the swizzled replacement runs from
// AppKit's swipe machinery, outside any actor-isolated instance.
private let fullSwipeConsumerLog = Logger(subsystem: "com.nucleic", category: "sidebar-swipe")

/// Gives a trailing swipe exactly one full-swipe action, so AppKit expands it the way Mail does —
/// and so that action is never the destructive one.
///
/// **What SwiftUI hands AppKit.** `.swipeActions(allowsFullSwipe:)` is a per-*edge* flag, but
/// AppKit's `allowsFullSwipe` is a per-*action* one, and SwiftUI bridges the two by setting it on
/// every action in the set. Our trailing set therefore arrives with both Archive and Delete
/// claiming the full swipe.
///
/// **Why that costs us the Mail behaviour.** The expansion is not something to hand-animate:
/// AppKit already implements it. `NSTableRowView` has a `consumingActionButton` — the button a full
/// swipe commits, which grows to fill the row while its siblings collapse — and
/// `NSTableViewActionButtonsGroupView` sizes it from `_consumeButtonWidthRatio` against
/// `_hasConsumingButton`. But `NSTableSwipeData` only arms that path via
/// `hasMoreThanOneButtonAndAConsumer`, and *a* consumer means exactly one. With the flag set on
/// both, there is no single consumer to promote, `_consumingActionButton` stays nil, and the two
/// buttons just track the drag at a fixed width — which is what the sidebar does today.
///
/// **Why it is also a safety fix.** An action with `allowsFullSwipe` left on is an action a full
/// swipe can commit. Leaving it on Delete means a continuous right-to-left drag can delete a
/// session outright, with no button press and no confirmation. So the rule here is not "make
/// Archive the consumer" but the stronger, order-independent one: *a destructive action is never
/// the full-swipe default*. Delete stays a button you have to actually hit.
///
/// Stating it by style rather than by position is deliberate. Which end of the returned array
/// AppKit draws edge-most is undocumented, and SwiftUI hands the set over reversed from its
/// declaration order, so a rule phrased as "element 0" or "the last one" would be a guess with a
/// destructive failure mode if it were backwards. Style is a fact each action carries.
///
/// The normalization is a no-op unless the set actually mixes one non-destructive action with at
/// least one destructive one — the sidebar's trailing shape. A leading set (Favorite alone) has no
/// destructive action and is left exactly as SwiftUI built it, as is any other table in the app,
/// which matters because the swizzle is necessarily class-wide: `_editActionsForRow:actionEdge:`
/// is where the actions can be reached, and there is no per-instance hook.
@MainActor
enum SidebarFullSwipeConsumer {
    /// Installs the normalization once per process. Idempotent and cheap to call from a view body.
    static func install() { _ = installSwizzle }

    /// AppKit's private accessor for a row's swipe actions, called once per row per edge as a swipe
    /// begins. Both the actions and the edge are available here, and nowhere public.
    nonisolated static let guardedSelector = "_editActionsForRow:actionEdge:"

    /// Whether the swizzle went in. The tests treat `false` as a reportable loss of the behavior
    /// rather than something to pass over quietly.
    private(set) static var isInstalled = false

    /// The encoding `_editActionsForRow:actionEdge:` must have for the replacement below to be
    /// ABI-compatible: `id (id self, SEL _cmd, NSInteger row, NSInteger edge)`. As in
    /// ``SidebarSwipeAnimationGuard``, AppKit interleaves byte offsets that say nothing about the
    /// shape, so they are stripped before comparing.
    nonisolated static func hasExpectedShape(_ encoding: String) -> Bool {
        encoding.filter { !$0.isNumber } == "@@:qq"
    }

    /// The encoding of `setAllowsFullSwipe:`: `void (id self, SEL _cmd, BOOL value)`.
    nonisolated static func hasSetterShape(_ encoding: String) -> Bool {
        encoding.filter { !$0.isNumber } == "v@:B"
    }

    /// Marks exactly one action in `actions` as the full-swipe consumer and clears the flag on the
    /// rest, returning the action promoted — or `nil` if the set was left untouched.
    ///
    /// Untouched means one of: no destructive action present (nothing to protect against, and
    /// SwiftUI's own choice of default is fine), or no single non-destructive candidate to promote.
    /// In that second case the flag is cleared across the board instead: a set that is all
    /// destructive, or that offers two plausible defaults, is one where committing *something* on a
    /// continuous drag is worse than making the user aim at a button.
    ///
    /// `nonisolated` because it runs from the swizzled replacement, which AppKit calls with no
    /// knowledge of Swift actors.
    @discardableResult
    nonisolated static func designateConsumer(
        in actions: [NSTableViewRowAction]
    ) -> NSTableViewRowAction? {
        guard actions.contains(where: { $0.style == .destructive }) else { return nil }
        let candidates = actions.filter { $0.style != .destructive }
        guard candidates.count == 1, let consumer = candidates.first else {
            for action in actions { setAllowsFullSwipe(false, on: action) }
            return nil
        }
        for action in actions { setAllowsFullSwipe(action === consumer, on: action) }
        return consumer
    }

    /// Reads AppKit's private per-action full-swipe flag. Returns `nil` if the accessor is gone.
    nonisolated static func allowsFullSwipe(of action: NSTableViewRowAction) -> Bool? {
        let selector = NSSelectorFromString("allowsFullSwipe")
        guard action.responds(to: selector),
              let method = class_getInstanceMethod(NSTableViewRowAction.self, selector),
              (method_getTypeEncoding(method).map { String(cString: $0) } ?? "")
                  .filter({ !$0.isNumber }) == "B@:"
        else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(action, selector)
            .boolValue
    }

    /// Writes the flag, reporting whether it took. Goes through the setter's IMP rather than KVC so
    /// a renamed property is a `false` return rather than an `NSUnknownKeyException`.
    @discardableResult
    nonisolated static func setAllowsFullSwipe(_ value: Bool, on action: NSTableViewRowAction) -> Bool {
        let selector = NSSelectorFromString("setAllowsFullSwipe:")
        guard let method = fullSwipeSetter() else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(
            action, selector, ObjCBool(value))
        return true
    }

    /// The verified `setAllowsFullSwipe:` method, or `nil` if this AppKit does not have it in the
    /// shape we call it in.
    ///
    /// Resolved per call rather than cached: `Method` is an `OpaquePointer`, which is not
    /// `Sendable` and so cannot be held in a `nonisolated` static under Swift 6. The lookup is a
    /// runtime hash probe and this runs a handful of times per swipe, so there is nothing to save.
    nonisolated static func fullSwipeSetter() -> Method? {
        let selector = NSSelectorFromString("setAllowsFullSwipe:")
        guard let method = class_getInstanceMethod(NSTableViewRowAction.self, selector) else {
            return nil
        }
        let encoding = method_getTypeEncoding(method).map { String(cString: $0) } ?? ""
        return hasSetterShape(encoding) ? method : nil
    }

    private static let installSwizzle: Void = {
        // Both halves are private API, so each absence is survivable and declines to install: the
        // swipe surface keeps working with SwiftUI's own defaults, minus the expansion.
        guard fullSwipeSetter() != nil else {
            fullSwipeConsumerLog.notice(
                "NSTableViewRowAction has no setAllowsFullSwipe: — full-swipe consumer not installed")
            return
        }
        let selector = NSSelectorFromString(guardedSelector)
        guard let method = class_getInstanceMethod(NSTableView.self, selector) else {
            fullSwipeConsumerLog.notice(
                "NSTableView has no \(guardedSelector, privacy: .public) — full-swipe consumer not installed")
            return
        }
        let encoding = method_getTypeEncoding(method).map { String(cString: $0) } ?? ""
        guard hasExpectedShape(encoding) else {
            fullSwipeConsumerLog.fault(
                """
                NSTableView \(guardedSelector, privacy: .public) has unexpected encoding \
                \(encoding, privacy: .public) — full-swipe consumer not installed
                """)
            return
        }
        typealias EditActions = @convention(c) (AnyObject, Selector, Int, Int) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: EditActions.self)
        let replacement: @convention(block) (AnyObject, Int, Int) -> AnyObject? = { table, row, edge in
            let actions = original(table, selector, row, edge)
            if let actions = actions as? [NSTableViewRowAction] { designateConsumer(in: actions) }
            return actions
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        isInstalled = true
    }()
}
