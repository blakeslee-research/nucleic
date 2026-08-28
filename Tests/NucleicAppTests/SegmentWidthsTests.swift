import Foundation
import Testing

@testable import NucleicApp

/// The sidebar mode switcher's width split. The case that matters is the Version segment once its
/// attention badge appears: it needs more than a third of the bar, and an even three-way split
/// truncated its label to "Versi…" while the segments beside it sat on width they weren't using.
@Suite("Sidebar switcher segment widths")
struct SegmentWidthsTests {
    private let tolerance: CGFloat = 0.001

    /// The bar the real switcher gets: a 321pt sidebar column, less its 8pt header inset on each
    /// side, the switcher's own 3pt inset, and the two 2pt gaps between three segments.
    private let barWidth: CGFloat = 321 - 16 - 6 - 4

    @Test func equalSharesWhenEverySegmentFits() {
        let widths = SegmentWidths.widths(ideals: [82, 74, 73], available: 279)
        #expect(widths.allSatisfy { abs($0 - 93) < tolerance })
    }

    @Test func badgeThatFitsInsideItsShareMovesNothing() {
        // At today's 321pt column a badged "Version" (~96pt) still fits inside its 98pt third, so
        // the count arriving after launch — which is when the GitHub poll resolves — must leave the
        // split exactly where it was. This is what keeps the three icons still while the sidebar
        // hydrates: an equal split before the badge, the same equal split after it.
        let bare = SegmentWidths.widths(ideals: [82, 74, 73], available: barWidth)
        let badged = SegmentWidths.widths(ideals: [82, 96, 73], available: barWidth)
        #expect(zip(bare, badged).allSatisfy { $0.isApproximately($1, within: tolerance) })
        #expect(badged.allSatisfy { $0.isApproximately(barWidth / 3, within: tolerance) })
    }

    @Test func badgedSegmentIsToppedUpFromItsNeighbours() {
        // The top-up is the safety net for a narrower column (or longer labels) than we ship:
        // a Version segment that genuinely wants more than its third — which is what truncated its
        // label to "Versi…" back when the column was 306pt — is topped up rather than squeezed.
        let widths = SegmentWidths.widths(ideals: [82, 110, 73], available: barWidth)
        #expect(widths[1].isApproximately(110, within: tolerance))
        #expect(widths.reduce(0, +).isApproximately(barWidth, within: tolerance))
        // The top-up comes out of the two segments with room to spare, and neither is pushed
        // below the width it actually needs.
        #expect(widths[0] >= 82)
        #expect(widths[2] >= 73)
    }

    @Test func topUpIsSharedBetweenTwoOverflowingSegments() {
        // Both overflowing segments are short by the same amount, so they split the third's spare
        // evenly and land on their ideals; the donor keeps whatever wasn't wanted.
        let widths = SegmentWidths.widths(ideals: [120, 120, 40], available: 300)
        #expect(widths[0].isApproximately(120, within: tolerance))
        #expect(widths[1].isApproximately(120, within: tolerance))
        #expect(widths[2].isApproximately(60, within: tolerance))
        #expect(widths.reduce(0, +).isApproximately(300, within: tolerance))
    }

    @Test func spendsOnlyTheSurplusThatExists() {
        // Nothing fits: the one segment under its share gives up all of it, everyone still adds up
        // to the bar, and the labels truncate from there rather than overflowing the column.
        let widths = SegmentWidths.widths(ideals: [200, 200, 50], available: 180)
        #expect(widths.reduce(0, +).isApproximately(180, within: tolerance))
        #expect(widths.allSatisfy { $0 >= 0 })
        #expect(widths[2].isApproximately(50, within: tolerance))
    }

    @Test func emptyBarPlacesNothing() {
        #expect(SegmentWidths.widths(ideals: [], available: 279).isEmpty)
        #expect(SegmentWidths.slots(widths: [], from: 0, spacing: 2).isEmpty)
    }

    /// The placement half: segments land on whole points, so the icons hold still.
    @Suite("Segment placement")
    struct SlotTests {
        /// Every bar width inside a one-point band places the segments identically. This is the
        /// property that keeps the icons from creeping during a window resize — the column is
        /// pinned to a fixed width, but a fractional one arriving mid-resize must not move
        /// anything, and each segment centres its icon and label inside the slot it is given.
        @Test func aFractionalBarPlacesTheSameSlotsAsAWholeOne() {
            let whole = SegmentWidths.slots(
                widths: SegmentWidths.widths(ideals: [82, 74, 73], available: 295),
                from: 0, spacing: 2)
            for nudge in [CGFloat(0.1), 0.25, 0.4] {
                let nudged = SegmentWidths.slots(
                    widths: SegmentWidths.widths(ideals: [82, 74, 73], available: 295 + nudge),
                    from: 0, spacing: 2)
                #expect(nudged == whole)
            }
            #expect(whole.allSatisfy { $0.x == $0.x.rounded() && $0.width == $0.width.rounded() })
        }

        /// Rounding the edges rather than the widths keeps the row flush: each segment starts
        /// exactly one gap after the one before it ends, with nothing lost or double-counted.
        @Test func slotsStayFlushAcrossTheBar() {
            let widths: [CGFloat] = [98.5, 98.5, 98]
            let slots = SegmentWidths.slots(widths: widths, from: 10, spacing: 2)
            #expect(slots.first?.x == 10)
            for (earlier, later) in zip(slots, slots.dropFirst()) {
                #expect(later.x == earlier.x + earlier.width + 2)
            }
            // The last segment still ends where the unrounded bar ended, so the row spans it.
            let end = (slots.last?.x ?? 0) + (slots.last?.width ?? 0)
            #expect(end == (10 + widths.reduce(0, +) + 4).rounded())
        }
    }
}

private extension CGFloat {
    func isApproximately(_ other: CGFloat, within tolerance: CGFloat) -> Bool {
        abs(self - other) < tolerance
    }
}
