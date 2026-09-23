import CoreGraphics
import Foundation

/// Which entities get their name drawn, when drawing every name would be a wall of text.
///
/// A node is at most 34 points across and a few points across in a big graph; the caption under it
/// is closer to 100×40. So a graph laid out densely enough that nodes merely *approach* each other on
/// screen already has captions three deep, and past a couple of hundred entities the names stop being
/// readable at exactly the point the picture gets interesting. The canvas used to answer that by
/// dropping every caption while the layout moved, which trades one unreadable state for a blank one.
///
/// This rations them instead. Labels are handed out greedily in importance order — the selection's
/// own neighbors, then the half of the picture in front of the pivot, then an entity's degree,
/// because on a relation graph the thing everything points at is the landmark you navigate by — and
/// a label is refused if it would land within a caption's width of one already placed. What comes
/// out is one name per neighborhood, on the most connected node in front: enough to say what part of
/// the graph you are looking at, without the text collapsing into mush.
///
/// Two properties worth keeping in mind:
///
/// * It works in **screen** points, not layout units, so zooming in spreads the nodes past the
///   spacing rule and more names appear — the reader's own zoom is the level-of-detail control, and
///   no separate "show more labels" affordance is needed.
/// * It is a pure function of what it is handed, so the same frame always labels the same nodes.
///   The canvas polls the store every couple of seconds and redraws while the layout settles; a
///   placement that depended on iteration order would make the captions twitch between frames.
enum KnowledgeGraphLabels {
    /// Node count past which captions are rationed. Below it every entity keeps its name: a graph
    /// this small has room for all of them, and reading the names *is* how you read a small graph.
    static let declutterAbove = 60

    /// The most captions placed at once. The spacing rule is what actually thins the text; this is
    /// the bound on how much text a single frame can be asked to lay out, for the case where the
    /// reader has zoomed into a wide, sparse expanse of a 500-entity graph.
    static let limit = 80

    /// Minimum center-to-center distance between two captioned nodes, per axis, in screen points.
    /// Sized to the caption plate (``KnowledgeGraphCanvas.captionWidth`` plus its padding, and a
    /// two-line caption's height), since the plates are what must not collide. Measuring the real
    /// text instead would cost a resolve per *candidate* rather than per accepted label, which is the
    /// work this exists to avoid.
    static let spacing = CGSize(width: 112, height: 46)

    /// One entity in the running for a caption.
    struct Candidate: Equatable {
        var name: String
        /// Where its badge is, in canvas coordinates.
        var center: CGPoint
        /// Importance, in the order the tie-breaks apply: relations first (degree — how much of the
        /// graph reads through this node), then how much is recorded about it.
        var relationCount: Int
        var observationCount: Int
        /// Captioned no matter how crowded it is, and it displaces its neighbors rather than the
        /// other way round. The selected and hovered entities: the reader is asking about that one
        /// specifically, so it is the one label that may not be rationed away.
        var isForced: Bool
        /// Ranked ahead of everything but a forced label, while still respecting the spacing: the
        /// selected entity's neighbors, which are the context the selection is read in. Not forced
        /// outright, because a hub's twenty neighbors captioned regardless of crowding would be
        /// the wall of text this exists to prevent.
        var isContext: Bool
        /// Which depth band the node is in, lower first: 0 for the half of the picture nearer the
        /// reader than the point the camera turns around, 1 for the half behind it. Ranked ahead of
        /// importance, because a name floating over a cluster that is actually *in front of* its
        /// node is worse than no name — it captions the wrong thing.
        var depthRank: Int

        init(
            name: String, center: CGPoint, relationCount: Int = 0, observationCount: Int = 0,
            isForced: Bool = false, isContext: Bool = false, depthRank: Int = 0
        ) {
            self.name = name
            self.center = center
            self.relationCount = relationCount
            self.observationCount = observationCount
            self.isForced = isForced
            self.isContext = isContext
            self.depthRank = depthRank
        }
    }

    /// The names to caption: the most important candidate in each neighborhood, plus every forced
    /// one, capped at `limit`.
    ///
    /// `bounds` is the canvas rectangle. Candidates well outside it are dropped before ranking —
    /// off-screen text is not drawn, and letting it claim spacing would blank out labels along the
    /// edges of what the reader is actually looking at.
    ///
    /// `reserved` is text some other pass has already committed to drawing — the group captions,
    /// which are placed first and must not be printed over. Seeding the same grid with them is the
    /// whole mechanism: one placement rule, run twice, rather than two rules that have to agree.
    static func visible(
        _ candidates: [Candidate], in bounds: CGRect,
        spacing: CGSize = spacing, limit: Int = limit, reserved: [CGPoint] = []
    ) -> Set<String> {
        guard limit > 0 else { return [] }
        let cellWidth = max(spacing.width, 1)
        let cellHeight = max(spacing.height, 1)
        let visibleArea = area(bounds, spacing: spacing)

        let ranked = candidates
            .filter { visibleArea.contains($0.center) }
            .sorted { a, b in
                if a.isForced != b.isForced { return a.isForced }
                if a.isContext != b.isContext { return a.isContext }
                if a.depthRank != b.depthRank { return a.depthRank < b.depthRank }
                if a.relationCount != b.relationCount { return a.relationCount > b.relationCount }
                if a.observationCount != b.observationCount {
                    return a.observationCount > b.observationCount
                }
                // The names are unique, so this leaves no ties for the sort to break arbitrarily.
                return a.name < b.name
            }

        var accepted: Set<String> = []
        // A uniform grid at exactly the spacing, so "is anything already placed within `spacing` of
        // this?" only ever looks at nine cells — and, forced labels aside, at one entry per cell,
        // since two points sharing a cell are within the spacing by construction. Without it the
        // scan is quadratic in the node count on every frame.
        var grid: [Cell: [CGPoint]] = [:]
        for point in reserved {
            guard let cell = cell(for: point, width: cellWidth, height: cellHeight) else { continue }
            grid[cell, default: []].append(point)
        }
        for candidate in ranked {
            guard accepted.count < limit else { break }
            guard let cell = cell(for: candidate.center, width: cellWidth, height: cellHeight)
            else { continue }
            if !candidate.isForced, isCrowded(
                candidate.center, near: cell, in: grid, width: cellWidth, height: cellHeight) {
                continue
            }
            accepted.insert(candidate.name)
            grid[cell, default: []].append(candidate.center)
        }
        return accepted
    }

    /// How many of these candidates the rationing pass will even look at — the ones near enough to
    /// the canvas to be drawn. ``visible`` returns a subset of exactly these, so the share
    /// `visible(…).count / considered(…)` is what "most names are being rationed away" means, and
    /// it is the number the scene gates its group captions on. Measured here rather than at the
    /// call site so the two can't drift apart on what counts as on screen.
    static func considered(
        _ candidates: [Candidate], in bounds: CGRect, spacing: CGSize = spacing
    ) -> Int {
        let visibleArea = area(bounds, spacing: spacing)
        return candidates.reduce(into: 0) { total, candidate in
            if visibleArea.contains(candidate.center) { total += 1 }
        }
    }

    /// The canvas plus a caption's own margin: a node just past the edge still has text reaching
    /// onto it.
    private static func area(_ bounds: CGRect, spacing: CGSize) -> CGRect {
        bounds.insetBy(dx: -max(spacing.width, 1), dy: -max(spacing.height, 1))
    }

    private struct Cell: Hashable {
        var col: Int
        var row: Int
    }

    /// The candidate's grid cell, or nil if its position can't be one — a non-finite coordinate (a
    /// simulation that has not been stepped yet hands out no such point, but a caller may) or one so
    /// far out that the division overflows `Int`. Either way there is nothing to draw there.
    private static func cell(for point: CGPoint, width: CGFloat, height: CGFloat) -> Cell? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let col = (point.x / width).rounded(.down)
        let row = (point.y / height).rounded(.down)
        guard abs(col) < 1e9, abs(row) < 1e9 else { return nil }
        return Cell(col: Int(col), row: Int(row))
    }

    private static func isCrowded(
        _ point: CGPoint, near cell: Cell, in grid: [Cell: [CGPoint]],
        width: CGFloat, height: CGFloat
    ) -> Bool {
        for col in (cell.col - 1)...(cell.col + 1) {
            for row in (cell.row - 1)...(cell.row + 1) {
                for placed in grid[Cell(col: col, row: row)] ?? [] {
                    if abs(placed.x - point.x) < width, abs(placed.y - point.y) < height {
                        return true
                    }
                }
            }
        }
        return false
    }
}
