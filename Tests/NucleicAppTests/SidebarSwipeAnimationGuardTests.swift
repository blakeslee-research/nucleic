import AppKit
import ObjectiveC
import Testing

@testable import NucleicApp

/// Containment tests for ``SidebarSwipeAnimationGuard`` — the guard that lets the sidebar keep its
/// swipe actions on macOS 27, by catching the raise that comes out of an `NSTableRowData` row-action
/// animation finishing against a row view SwiftUI has already recycled.
///
/// Note what "the test passed" means here, as in `GuardedWindowOrderingTests`: an `NSException` that
/// escaped `containing` would be an uncaught ObjC exception and would kill the test process
/// outright, so *reaching the assertion at all* is the containment check.
@MainActor
@Suite("Sidebar swipe animation guard")
struct SidebarSwipeAnimationGuardTests {
    private typealias Guard = SidebarSwipeAnimationGuard

    private static func raise() {
        NSException(
            name: .internalInconsistencyException,
            reason: "row view was recycled before its action animation ended",
            userInfo: nil
        ).raise()
    }

    @Test func nonRaisingCallbackRunsOnceAndReportsSuccess() {
        var calls = 0
        let ok = Guard.containing("animationDidEnd:") { calls += 1 }
        #expect(ok)
        #expect(calls == 1)
    }

    /// The crash this whole file exists for: the raise must not propagate to the caller's frame —
    /// which, in production, is AppKit's display-link callback with nothing below it but
    /// `_objc_terminate`.
    @Test func raisingCallbackIsContainedAndReportsFailure() {
        var calls = 0
        let ok = Guard.containing("animationDidEnd:") {
            calls += 1
            Self.raise()
        }
        #expect(!ok)
        #expect(calls == 1)
    }

    /// Unlike a retrying guard, this one swallows and moves on: the callback's remaining cleanup
    /// concerns a row view that is already gone, and the next list update redoes it against live
    /// state. So a contained raise must leave the process usable, not queue more work.
    @Test func containmentIsRepeatable() {
        for _ in 0..<3 { #expect(!Guard.containing("animationDidStop:") { Self.raise() }) }
        #expect(Guard.containing("animationDidStop:") {})
    }

    // MARK: The AppKit surface the guard is installed on

    /// Both callbacks must still exist on `NSTableRowData` with the shape the swizzle casts to.
    /// This is the assumption that silently rots: an AppKit that renames or reshapes them leaves
    /// the guard uninstalled and the crash live again, with nothing in the UI to say so. Failing
    /// here is the notice that it needs requalifying.
    @Test(arguments: SidebarSwipeAnimationGuard.guardedSelectors)
    func appKitStillExposesTheGuardedCallback(name: String) throws {
        let rowData = try #require(
            NSClassFromString("NSTableRowData"), "AppKit no longer has NSTableRowData")
        let method = try #require(
            class_getInstanceMethod(rowData, NSSelectorFromString(name)),
            "NSTableRowData no longer implements \(name)")
        let encoding = try #require(method_getTypeEncoding(method).map { String(cString: $0) })
        #expect(Guard.hasExpectedShape(encoding), "\(name) changed shape to \(encoding)")
    }

    /// …and having verified that, the guard must actually take on this OS.
    @Test func installWrapsEveryGuardedCallback() {
        Guard.install()
        #expect(Guard.installedSelectors == Guard.guardedSelectors)
    }

    /// Installation is driven from a view body — every sidebar row's `onAppear` — so repeating it
    /// has to be free, and must never stack a second wrapper on the first.
    @Test func installIsIdempotent() {
        Guard.install()
        Guard.install()
        #expect(Guard.installedSelectors == Guard.guardedSelectors)
    }

    /// `v24@0:8@16` is what AppKit 27 spells; the offsets vary by architecture and say nothing
    /// about the ABI, so only the shape is compared. The rejected case is the real sibling
    /// signature (`animationDidStop:finished:`), which takes an extra `BOOL` — casting to it would
    /// be undefined behavior, so the shape check has to be what stops it.
    @Test(arguments: [
        ("v24@0:8@16", true),
        ("v@:@", true),
        ("v28@0:8@16B24", false),
        ("v28@0:8@16f24", false),
        ("v16@0:8", false),
        ("@24@0:8@16", false),
    ])
    func onlyTheVoidObjectShapeIsAccepted(encoding: String, accepted: Bool) {
        #expect(Guard.hasExpectedShape(encoding) == accepted)
    }
}
