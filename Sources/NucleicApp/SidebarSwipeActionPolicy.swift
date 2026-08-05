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
