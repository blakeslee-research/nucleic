import Foundation

/// Pure state transition behind the sidebar's trailing swipe action set.
///
/// In a narrow column Archive and Delete can't both fit, so Delete is dropped rather than left to
/// clip off-screen (it stays reachable from the row's context menu). That decision reads the live
/// column width — which changes on every tick of a divider drag, and a swipe action set that
/// changes *while a row sits swiped open* is one of the things AppKit throws on, out of a
/// display-link callback where none of our frames are on the stack to catch it. See
/// `RootView.afterSwipeDismissal` for that crash in full.
///
/// So the boundary is a band rather than a point: the set changes only on a decisive resize, never
/// from the jitter of a column parked at the edge. Keeping the decision free of SwiftUI state makes
/// that band directly testable.
enum SidebarSwipeActionPolicy {
    /// macOS 27's AppKit can finish an `NSTableView` swipe animation against a row view SwiftUI has
    /// already recycled after an unrelated live update. The resulting exception escapes a display
    /// link callback and terminates the process. Delaying the button's own mutation did not fix it:
    /// canary builds 975 and 981 hit the same `_updateActionButtonPositionsForRowView` abort.
    /// Keep the convenience surface off until a later AppKit implementation is deliberately
    /// requalified; the context menu retains Favorite, Archive, and Delete.
    static var actionsEnabled: Bool {
        actionsEnabled(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func actionsEnabled(on version: OperatingSystemVersion) -> Bool {
        version.majorVersion < 27
    }

    /// At or above this column width the trailing swipe offers Delete beside Archive. Set above the
    /// sidebar's 320 `minWidth` to leave a comfortable margin.
    static let showDeleteThreshold: CGFloat = 360
    /// The column must fall back below this before Delete is dropped again.
    static let hideDeleteThreshold: CGFloat = 344

    /// Whether the trailing swipe should offer Delete at `width`, given what it offers now.
    /// Between the two thresholds the current answer stands.
    static func showsDelete(atSidebarWidth width: CGFloat, current: Bool) -> Bool {
        if width >= showDeleteThreshold { return true }
        if width < hideDeleteThreshold { return false }
        return current
    }
}
