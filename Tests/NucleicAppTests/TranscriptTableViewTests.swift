import AppKit
import SwiftUI
import Testing

@testable import NucleicApp

/// Exercises the AppKit transcript table's coordinator directly — real `NSScrollView` +
/// `NSTableView` geometry, no SwiftUI hosting required — so the bottom-follow contract
/// around the fixed-height tail spacer is verified against actual tiling, not assumptions.
@MainActor
struct TranscriptTableViewTests {
    private static let rowHeight: CGFloat = 40
    private static let rowCount = 30

    private func makeRows(tailInset: CGFloat) -> [TranscriptTableRow] {
        var rows = (0..<Self.rowCount).map { index in
            TranscriptTableRow(
                id: "row-\(index)",
                contentRevision: AnyHashable(0),
                reservedHeight: Self.rowHeight
            ) { AnyView(Color.clear) }
        }
        rows.append(TranscriptTableRow(
            id: "tail-inset",
            contentRevision: AnyHashable(tailInset),
            reservedHeight: tailInset,
            isFixedHeight: true
        ) { AnyView(Color.clear) })
        return rows
    }

    private func makeCoordinator(
        following: @escaping () -> Bool, setFollowing: @escaping (Bool) -> Void
    ) -> (TranscriptTableView.Coordinator, NSScrollView) {
        let coordinator = TranscriptTableView.Coordinator(
            isScrolledToBottom: Binding(get: following, set: setFollowing))
        let scroll = coordinator.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        scroll.layoutSubtreeIfNeeded()
        return (coordinator, scroll)
    }

    private func documentHeight(_ scroll: NSScrollView) -> CGFloat {
        scroll.documentView?.bounds.height ?? 0
    }

    @Test func initialApplyPinsToBottom() {
        var following = true
        let (coordinator, scroll) = makeCoordinator(
            following: { following }, setFollowing: { following = $0 })

        coordinator.apply(rows: makeRows(tailInset: 116), contentRevision: AnyHashable("r1"))

        let document = documentHeight(scroll)
        #expect(document > scroll.contentView.bounds.height)
        #expect(abs(scroll.documentVisibleRect.maxY - document) < 1)
    }

    /// The reported bug: the composer growing (a wrapping draft) grows the fixed tail spacer.
    /// While the user is parked at the bottom, the document must grow AND the viewport must
    /// re-pin to the new bottom in the same pass — pushing the conversation up — rather than
    /// leaving the old offset in place for the composer to cover the last messages.
    @Test func tailSpacerGrowthKeepsBottomPinnedWhileFollowing() {
        var following = true
        let (coordinator, scroll) = makeCoordinator(
            following: { following }, setFollowing: { following = $0 })
        coordinator.apply(rows: makeRows(tailInset: 116), contentRevision: AnyHashable("r1"))
        let before = documentHeight(scroll)

        coordinator.apply(rows: makeRows(tailInset: 216), contentRevision: AnyHashable("r2"))

        let after = documentHeight(scroll)
        #expect(abs(after - before - 100) < 1)
        #expect(abs(scroll.documentVisibleRect.maxY - after) < 1)
        #expect(following)
    }

    /// Shrinking back (draft sent, attachments cleared) must also track the bottom exactly.
    @Test func tailSpacerShrinkKeepsBottomPinnedWhileFollowing() {
        var following = true
        let (coordinator, scroll) = makeCoordinator(
            following: { following }, setFollowing: { following = $0 })
        coordinator.apply(rows: makeRows(tailInset: 216), contentRevision: AnyHashable("r1"))

        coordinator.apply(rows: makeRows(tailInset: 116), contentRevision: AnyHashable("r2"))

        let after = documentHeight(scroll)
        #expect(abs(scroll.documentVisibleRect.maxY - after) < 1)
    }

    /// In a real window the tail change glides (animated origin, matching the composer's
    /// spring) instead of snapping — verify the glide still ends exactly pinned at the
    /// new bottom once the animation runs its course.
    @Test func tailSpacerGrowthGlideLandsPinned() {
        var following = true
        let (coordinator, scroll) = makeCoordinator(
            following: { following }, setFollowing: { following = $0 })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        coordinator.apply(rows: makeRows(tailInset: 116), contentRevision: AnyHashable("r1"))

        coordinator.apply(rows: makeRows(tailInset: 216), contentRevision: AnyHashable("r2"))

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if abs(scroll.documentVisibleRect.maxY - documentHeight(scroll)) < 1 { break }
        }
        #expect(abs(scroll.documentVisibleRect.maxY - documentHeight(scroll)) < 1)
        window.close()
    }

    /// A reader who deliberately scrolled up into history must not be yanked when the
    /// composer grows: the spacer is below the viewport, so their origin stays put.
    @Test func tailSpacerGrowthLeavesHistoryReaderStill() {
        var following = true
        let (coordinator, scroll) = makeCoordinator(
            following: { following }, setFollowing: { following = $0 })
        coordinator.apply(rows: makeRows(tailInset: 116), contentRevision: AnyHashable("r1"))

        // A live scroll (scroller-knob drag) up into history disengages following.
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 100))
        scroll.reflectScrolledClipView(scroll.contentView)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        #expect(!following)
        let origin = scroll.contentView.bounds.origin.y

        coordinator.apply(rows: makeRows(tailInset: 216), contentRevision: AnyHashable("r2"))

        #expect(scroll.contentView.bounds.origin.y == origin)
        #expect(!following)
    }
}
