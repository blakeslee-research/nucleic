import Foundation
import Testing

@testable import NucleicApp

/// The sidebar mode switcher's width split. The case that matters is the Version segment once its
/// attention badge appears: it needs more than a third of the bar, and an even three-way split
/// truncated its label to "Versi…" while the segments beside it sat on width they weren't using.
@Suite("Sidebar switcher segment widths")
struct SegmentWidthsTests {
    private let tolerance: CGFloat = 0.001

    /// The bar the real switcher gets: a 306pt sidebar column, less its 8pt header inset on each
    /// side, the switcher's own 3pt inset, and the two 2pt gaps between three segments.
    private let barWidth: CGFloat = 306 - 16 - 6 - 4

    @Test func equalSharesWhenEverySegmentFits() {
        let widths = SegmentWidths.widths(ideals: [82, 74, 73], available: 279)
        #expect(widths.allSatisfy { abs($0 - 93) < tolerance })
    }

    @Test func badgedSegmentIsToppedUpFromItsNeighbours() {
        // Version carrying a badge is the widest of the three and the only one over its share.
        let widths = SegmentWidths.widths(ideals: [82, 96, 73], available: barWidth)
        #expect(widths[1].isApproximately(96, within: tolerance))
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
    }
}

private extension CGFloat {
    func isApproximately(_ other: CGFloat, within tolerance: CGFloat) -> Bool {
        abs(self - other) < tolerance
    }
}
