import Foundation
import Testing

@testable import NucleicApp

/// The hysteresis band behind the sidebar's trailing swipe action set.
///
/// The bug this guards: gating the Delete button on the raw column width re-evaluated the action
/// set on every tick of a divider drag, so a column parked at the boundary added and removed a
/// swipe button continuously — and changing that set while a row sits swiped open is what AppKit
/// throws on, out of a display-link callback that nothing of ours can catch (see
/// `RootView.afterSwipeDismissal`).
@Suite("Sidebar swipe action policy")
struct SidebarSwipeActionPolicyTests {
    private typealias Policy = SidebarSwipeActionPolicy

    @Test func macOS27DisablesTheCrashingAppKitSwipeSurface() {
        let version = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        #expect(!Policy.actionsEnabled(on: version))
    }

    @Test func olderAppKitKeepsSidebarSwipeActions() {
        let version = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 0)
        #expect(Policy.actionsEnabled(on: version))
    }

    @Test func futureAppKitRequiresExplicitRequalification() {
        let version = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)
        #expect(!Policy.actionsEnabled(on: version))
    }

    @Test func wideColumnOffersDelete() {
        #expect(Policy.showsDelete(atSidebarWidth: 500, current: false))
    }

    @Test func narrowColumnDropsDelete() {
        #expect(!Policy.showsDelete(atSidebarWidth: 320, current: true))
    }

    /// "At or above", per the threshold's contract.
    @Test func thresholdItselfOffersDelete() {
        #expect(Policy.showsDelete(atSidebarWidth: Policy.showDeleteThreshold, current: false))
    }

    /// Inside the band neither answer is forced: whatever is on screen stays on screen.
    @Test(arguments: [false, true])
    func bandHoldsCurrentValue(current: Bool) {
        let mid = (Policy.hideDeleteThreshold + Policy.showDeleteThreshold) / 2
        #expect(Policy.showsDelete(atSidebarWidth: mid, current: current) == current)
        #expect(
            Policy.showsDelete(atSidebarWidth: Policy.hideDeleteThreshold, current: current)
                == current)
    }

    /// The regression itself: a drag wobbling across the boundary must not flip the action set on
    /// every tick. Gating on the bare width made each pixel either side of the threshold its own
    /// add/remove of the Delete button.
    @Test func jitterAtTheBoundaryDoesNotFlipTheActionSet() {
        var shown = false
        var flips = 0
        // A drag that creeps up to the threshold, crosses it, then wobbles either side.
        for width in [350, 358, 359, 361, 359, 358, 361, 357, 360, 358] as [CGFloat] {
            let next = Policy.showsDelete(atSidebarWidth: width, current: shown)
            if next != shown { flips += 1 }
            shown = next
        }
        #expect(shown)  // ended inside the band, holding the value it crossed into
        #expect(flips == 1)  // and Delete appeared exactly once, on the one real crossing
    }

    /// The band damps jitter; it doesn't freeze the rule. A decisive resize still changes the set.
    @Test func decisiveResizeStillFlipsBothWays() {
        var shown = Policy.showsDelete(atSidebarWidth: 420, current: false)
        #expect(shown)
        shown = Policy.showsDelete(atSidebarWidth: 330, current: shown)
        #expect(!shown)
        shown = Policy.showsDelete(atSidebarWidth: 420, current: shown)
        #expect(shown)
    }
}
