import AppKit
import ObjectiveC
import Testing

@testable import NucleicApp

/// The sidebar swipe guard has to stop an exception raised inside an `NSAnimation` handler from
/// ending the process. That is the macOS 27.2 swipe path, where `NSTableRowData` drives the row
/// actions with a handler-based animation and its button layout raises for a row the list has
/// already rebuilt. The table half of that crash can't be staged without a real swipe, so these
/// tests raise from a handler of their own, through the same `NSAnimation` funnel.
@MainActor
@Suite("Sidebar swipe animation guard")
struct SidebarSwipeAnimationGuardTests {
    @Test("the NSAnimation handler path is wrapped on this OS")
    func installsAnimationHandlerGuard() {
        SidebarSwipeAnimationGuard.install()
        let installed = SidebarSwipeAnimationGuard.installedSelectors
        #expect(installed.contains("NSAnimation.\(SidebarSwipeAnimationGuard.handlerSelector)")
            || installed.contains("NSAnimation.\(SidebarSwipeAnimationGuard.progressSelector)"))
    }

    @Test("a handler that raises mid-animation is caught, not fatal")
    func raisingHandlerIsContained() throws {
        SidebarSwipeAnimationGuard.install()
        let setHandler = NSSelectorFromString("_setProgressHandler:")
        let animation = NSAnimation(duration: 1, animationCurve: .linear)
        try #require(animation.responds(to: setHandler), "NSAnimation has no _setProgressHandler:")

        var calls = 0
        // No parameters declared: whatever AppKit passes is ignored, which is ABI-safe for a
        // block, and keeps this test from depending on the private handler's exact signature.
        let handler: @convention(block) () -> Void = {
            calls += 1
            NSException(
                name: .internalInconsistencyException,
                reason: "simulated -[NSTableRowData _updateActionButtonPositionsForRowView:…]",
                userInfo: nil
            ).raise()
        }
        animation.perform(setHandler, with: handler as AnyObject)

        // Which public calls reach the handler differs by release: 27.2 calls it per frame from
        // `setCurrentProgress:` (the crash's frame), while 27.0 calls it only on stop and finish.
        // So the funnel is driven two ways that both go through whatever IMP the guard installed.
        // Unguarded, either raise would unwind out of the test and abort the process.

        // 1. The funnel itself, dispatched the way AppKit dispatches it.
        let funnel = NSSelectorFromString(SidebarSwipeAnimationGuard.handlerSelector)
        if SidebarSwipeAnimationGuard.installedSelectors.contains(
            "NSAnimation.\(SidebarSwipeAnimationGuard.handlerSelector)"),
           let imp = class_getMethodImplementation(NSAnimation.self, funnel) {
            typealias Handler = @convention(c) (AnyObject, Selector, Float, ObjCBool, ObjCBool) -> Void
            unsafeBitCast(imp, to: Handler.self)(animation, funnel, 0.5, false, false)
            #expect(calls == 1)
        }

        // 2. A real AppKit path: stopping a running animation reports `didStop` to the handler.
        let before = calls
        animation.animationBlockingMode = .nonblocking
        animation.start()
        animation.currentProgress = 0.75
        animation.stop()
        #expect(calls > before)
    }

    @Test("encoding shapes strip byte offsets")
    func shapeStripsOffsets() {
        #expect(SidebarSwipeAnimationGuard.shape(of: "v28@0:8f16B20B24") == "v@:fBB")
        #expect(SidebarSwipeAnimationGuard.hasExpectedShape("v24@0:8@16"))
    }
}
