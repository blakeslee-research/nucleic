import AppKit
import ObjectiveC
import Testing

@testable import NucleicApp

/// Covers ``SidebarFullSwipeConsumer`` on two fronts.
///
/// The first is the promotion rule itself, which is pure and worth pinning precisely because its
/// failure mode is asymmetric: promoting nothing costs the Mail-style expansion, while promoting a
/// destructive action means a continuous drag deletes a session. The order-independence test is the
/// point of the whole design — SwiftUI hands the set over reversed from declaration order, and the
/// rule has to land identically either way.
///
/// The second is the private AppKit surface it rides on. `setAllowsFullSwipe:` and
/// `_editActionsForRow:actionEdge:` are both unpublished, so an OS that renames or reshapes either
/// one should fail here — loudly, in a test — rather than in the app as a silently missing
/// behavior.
@MainActor
@Suite("Sidebar full-swipe consumer")
struct SidebarFullSwipeConsumerTests {
    private func action(
        _ title: String, _ style: NSTableViewRowAction.Style
    ) -> NSTableViewRowAction {
        NSTableViewRowAction(style: style, title: title) { _, _ in }
    }

    private func flag(_ action: NSTableViewRowAction) throws -> Bool {
        try #require(SidebarFullSwipeConsumer.allowsFullSwipe(of: action))
    }

    // MARK: - The promotion rule

    @Test("The sidebar's trailing set promotes Archive and disarms Delete")
    func trailingSetPromotesTheNonDestructiveAction() throws {
        let archive = action("Archive", .regular)
        let delete = action("Delete", .destructive)

        let consumer = SidebarFullSwipeConsumer.designateConsumer(in: [archive, delete])

        #expect(consumer === archive)
        #expect(try flag(archive))
        #expect(try flag(delete) == false)
    }

    /// The property the design exists for: SwiftUI reverses the set on its way to AppKit, and which
    /// end AppKit draws edge-most is undocumented, so the rule must not depend on either.
    @Test("Reversing the set promotes the same action")
    func promotionIsIndependentOfOrder() throws {
        let archive = action("Archive", .regular)
        let delete = action("Delete", .destructive)

        let consumer = SidebarFullSwipeConsumer.designateConsumer(in: [delete, archive])

        #expect(consumer === archive)
        #expect(try flag(archive))
        #expect(try flag(delete) == false)
    }

    /// The leading edge is Favorite alone. Nothing destructive to protect against, so SwiftUI's own
    /// default stands and the action keeps the flag it arrived with.
    @Test("A set with nothing destructive is left as SwiftUI built it")
    func nonDestructiveSetIsUntouched() throws {
        let favorite = action("Favorite", .regular)

        let consumer = SidebarFullSwipeConsumer.designateConsumer(in: [favorite])

        #expect(consumer == nil)
        #expect(try flag(favorite))
    }

    @Test("An all-destructive set gets no full-swipe default at all")
    func allDestructiveSetIsDisarmed() throws {
        let delete = action("Delete", .destructive)
        let erase = action("Erase", .destructive)

        let consumer = SidebarFullSwipeConsumer.designateConsumer(in: [delete, erase])

        #expect(consumer == nil)
        #expect(try flag(delete) == false)
        #expect(try flag(erase) == false)
    }

    /// Two plausible defaults is not a tie to break silently — committing the wrong one on a drag
    /// the user did not aim is worse than making them hit a button.
    @Test("An ambiguous set gets no full-swipe default at all")
    func ambiguousSetIsDisarmed() throws {
        let archive = action("Archive", .regular)
        let pin = action("Pin", .regular)
        let delete = action("Delete", .destructive)

        let consumer = SidebarFullSwipeConsumer.designateConsumer(in: [archive, pin, delete])

        #expect(consumer == nil)
        #expect(try flag(archive) == false)
        #expect(try flag(pin) == false)
        #expect(try flag(delete) == false)
    }

    // MARK: - The AppKit surface it rides on

    /// Also pins the premise of the whole file: AppKit arms *every* action by default, which is why
    /// SwiftUI's set arrives with no single consumer and nothing expands.
    @Test("AppKit still arms every row action by default, and still lets us disarm one")
    func appKitStillExposesTheFullSwipeFlag() throws {
        let subject = action("Delete", .destructive)

        #expect(try flag(subject), "AppKit's default changed — the premise of this file is stale")
        #expect(SidebarFullSwipeConsumer.setAllowsFullSwipe(false, on: subject))
        #expect(try flag(subject) == false)
    }

    @Test("AppKit still exposes the row-action hook in the shape we call it in")
    func appKitStillExposesTheEditActionsHook() throws {
        let selector = NSSelectorFromString(SidebarFullSwipeConsumer.guardedSelector)
        let method = try #require(
            class_getInstanceMethod(NSTableView.self, selector),
            "NSTableView no longer has \(SidebarFullSwipeConsumer.guardedSelector)")
        let encoding = try #require(method_getTypeEncoding(method).map { String(cString: $0) })

        #expect(
            SidebarFullSwipeConsumer.hasExpectedShape(encoding),
            "unexpected encoding \(encoding) — the swizzle would be ABI-unsafe")
    }

    @Test("Installing arms the normalization, and does so once")
    func installIsEffectiveAndIdempotent() {
        SidebarFullSwipeConsumer.install()
        #expect(SidebarFullSwipeConsumer.isInstalled)

        SidebarFullSwipeConsumer.install()
        #expect(SidebarFullSwipeConsumer.isInstalled)
    }

    // MARK: - Shape checking

    nonisolated static let hookEncodings: [(String, Bool)] = [
        ("@32@0:8q16q24", true),  // the real one
        ("@@:qq", true),  // offsets stripped
        ("@32@0:8q16@24", false),  // edge became an object
        ("@24@0:8q16", false),  // lost the edge argument
        ("v32@0:8q16q24", false),  // returns void
    ]

    @Test("Only the id-row-edge shape is accepted", arguments: hookEncodings)
    func onlyTheHookShapeIsAccepted(encoding: String, accepted: Bool) {
        #expect(SidebarFullSwipeConsumer.hasExpectedShape(encoding) == accepted)
    }

    nonisolated static let setterEncodings: [(String, Bool)] = [
        ("v20@0:8B16", true),  // the real one
        ("v@:B", true),  // offsets stripped
        ("v24@0:8@16", false),  // takes an object
        ("v16@0:8", false),  // lost the argument
        ("B20@0:8B16", false),  // returns a bool
    ]

    @Test("Only the void-bool shape is accepted for the setter", arguments: setterEncodings)
    func onlyTheSetterShapeIsAccepted(encoding: String, accepted: Bool) {
        #expect(SidebarFullSwipeConsumer.hasSetterShape(encoding) == accepted)
    }
}
