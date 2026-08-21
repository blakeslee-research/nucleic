import CoreGraphics

/// The width rules that keep the chat legible when panels are docked beside it.
///
/// The paneling root lays the chat and its side columns out in one `HStack`, and an `HStack`
/// has no notion of "squeeze the middle first": once the columns claim more than the row can
/// give, the chat doesn't shrink — it overflows its slot, and the columns are drawn straight
/// over the transcript. Nothing in SwiftUI prevents that, so the columns are bounded here
/// instead.
///
/// Everything that decides a column's width goes through this one type — the width the layout
/// renders, the range a divider drag can reach, and the window's own minimum — so the three can
/// never disagree. That is what makes the guarantee hold from both ends: a window narrow enough
/// to crowd the chat can't be made, and in the narrowest window that can, the dividers have
/// nowhere left to go.
enum PanelWidthPolicy {
    /// The narrowest the chat column may become.
    ///
    /// Set by the composer's control row, which holds the widest run of things in the chat that
    /// cannot reflow or truncate: the 240pt Intelligence rail and the 28pt stash column on the
    /// right, the fixed-size Auto / Merge / attach cluster on the left, and 14pt of card inset
    /// either side — about 490pt laid end to end, with the row's `Spacer` already at zero. Below
    /// that the controls start overlapping each other, which is the point where the chat stops
    /// shrinking and starts overflowing whatever slot it was given.
    static let chatMinimumWidth: CGFloat = 500

    /// The narrowest the *detail pane* may become before the surfaces drawn in it start drawing
    /// outside their own bounds.
    ///
    /// ``chatMinimumWidth`` is the floor for the chat, which is only one of the things the pane
    /// shows, and it is not the widest. The home dashboard is: its widest incompressible run is
    /// the new-chat composer's project row — Ephemeral, project, branch, worktree, destination —
    /// every one of them `.fixedSize()`, so the row has no way to give width back. Below its own
    /// width it doesn't shrink or truncate; it lays out at full size inside a smaller pane and the
    /// page is drawn over both edges, taking the whole dashboard with it (the stats/usage row
    /// measures the overflowing width, so its stacking threshold never trips either).
    ///
    /// The width that row is designed for is not a guess: the ⌘⇧N floating panel draws the same
    /// row in a 720pt card with 20pt insets, so it is laid out at 680. Home hands it the detail
    /// pane less 32pt of page margin and 12pt of card padding on each side, which is where the
    /// 88pt comes from.
    ///
    /// This is a floor for the pane, not a promise about arbitrary content: the project, branch
    /// and worktree chips are as wide as the names in them, so a long enough project name still
    /// overruns it. Fixing *that* means letting those labels truncate, which is a change to the
    /// composer rather than to the window.
    static let detailSurfaceMinimumWidth: CGFloat = 680 + 88

    /// The narrowest a side column may be dragged, or squeezed, to. Below this a pane's title
    /// and status line truncate to the point where the pane can't be told apart from its
    /// neighbours.
    static let panelMinimumWidth: CGFloat = 160

    /// The resize divider between two regions, and between two panes within one.
    static let handleThickness: CGFloat = 7

    /// The width one docked side column costs: its floor plus the divider beside it.
    static var columnCost: CGFloat { panelMinimumWidth + handleThickness }

    /// What the paneling area needs in order to show the chat plus the columns docked around it.
    static func detailMinimumWidth(hasLeftColumn: Bool, hasRightColumn: Bool) -> CGFloat {
        chatMinimumWidth
            + (hasLeftColumn ? columnCost : 0)
            + (hasRightColumn ? columnCost : 0)
    }

    /// The window's minimum content width: the fixed sidebar, plus whichever of the pane's two
    /// demands is larger — the chat's floor with one floor-width column for each side that
    /// currently holds panels, or the widest detail surface's own floor.
    ///
    /// The two are a maximum rather than a sum because they are alternatives, not neighbours:
    /// the columns dock around a chat, and ``detailSurfaceMinimumWidth`` is set by the home
    /// dashboard, which is what the pane shows when no chat is selected — so nothing ever needs
    /// the dashboard's floor and a docked column at the same time. Taking the larger is what
    /// makes both guarantees hold at once: the sidebar keeps its pinned width instead of being
    /// squeezed to make up a deficit (which is what clipped its search and tab bars), and the
    /// pane is never narrower than the page drawn in it.
    ///
    /// Each column is counted at its *minimum* rather than at its current width, deliberately.
    /// Keying the window's minimum to a width the user is in the middle of dragging would make
    /// widening a panel shove the window wider; and the Workers panel docks itself whenever the
    /// open chat has workers, so a remembered 400pt column would resize the window out from under
    /// someone who only clicked between two chats. At the floor, docking a column costs a fixed,
    /// predictable amount, and a stored width wider than the room available simply clamps down
    /// until the window is widened again.
    static func windowMinimumWidth(
        sidebarWidth: CGFloat, hasLeftColumn: Bool, hasRightColumn: Bool
    ) -> CGFloat {
        sidebarWidth + max(
            detailMinimumWidth(hasLeftColumn: hasLeftColumn, hasRightColumn: hasRightColumn),
            detailSurfaceMinimumWidth)
    }

    /// The room left for the side columns once the chat and the dividers have taken their share.
    /// Never negative: a container too small for the chat alone leaves the columns nothing, and
    /// they fall back to their floors below.
    static func columnBudget(container: CGFloat, hasLeftColumn: Bool, hasRightColumn: Bool) -> CGFloat {
        let dividers = handleThickness
            * ((hasLeftColumn ? 1 : 0) + (hasRightColumn ? 1 : 0))
        return max(0, container - dividers - chatMinimumWidth)
    }

    /// Resolve both side columns' widths against the space actually available, from the widths the
    /// layout has stored for them (`nil` for a side with no panels in it).
    ///
    /// Stored widths are honoured whenever they fit. When they don't — a window narrowed below what
    /// the layout was arranged for, or a layout saved on a larger display — both columns give up
    /// the overflow in proportion to what they hold *above* their floor, so the wider column yields
    /// first and neither is pushed under the floor to save the other.
    ///
    /// The one case that can't be honoured is a container too narrow for the chat and both floors
    /// at once. ``windowMinimumWidth(sidebarWidth:hasLeftColumn:hasRightColumn:)`` is what keeps a
    /// window out of that state; if something else puts it there anyway (a display smaller than the
    /// minimum, a frame restored from a larger one), the columns hold their floors and the chat
    /// takes the squeeze — a cramped chat being the better failure than panels ground away to
    /// slivers.
    static func columnWidths(
        container: CGFloat, left: CGFloat?, right: CGFloat?
    ) -> (left: CGFloat?, right: CGFloat?) {
        guard left != nil || right != nil else { return (nil, nil) }
        let floored = { (width: CGFloat?) in width.map { max(panelMinimumWidth, $0.isFinite ? $0 : panelMinimumWidth) } }
        let wanted = (left: floored(left), right: floored(right))
        let budget = columnBudget(
            container: container, hasLeftColumn: left != nil, hasRightColumn: right != nil)

        let total = (wanted.left ?? 0) + (wanted.right ?? 0)
        guard total > budget else { return wanted }

        let floors = (left != nil ? panelMinimumWidth : 0) + (right != nil ? panelMinimumWidth : 0)
        guard budget > floors else {
            return (left.map { _ in panelMinimumWidth }, right.map { _ in panelMinimumWidth })
        }
        // Share out what's left above the floors in proportion to what each column asked for
        // above its own — so the two together come to exactly the budget.
        let scale = (budget - floors) / (total - floors)
        let fit = { (width: CGFloat?) in
            width.map { panelMinimumWidth + ($0 - panelMinimumWidth) * scale }
        }
        return (fit(wanted.left), fit(wanted.right))
    }

    /// The range one side column's divider may be dragged through, given the width the column
    /// across from it is currently resolved to (`nil` when that side has no panels).
    ///
    /// The upper bound is everything the budget has left once the opposite column is paid for, so a
    /// drag can take the chat down to its floor and no further. In a window at its own minimum that
    /// bound equals the floor, and the divider has nowhere to go at all — which is the intended
    /// dead end, not a bug: the way to widen a panel there is to widen the window.
    static func widthRange(
        container: CGFloat, oppositeWidth: CGFloat?
    ) -> ClosedRange<CGFloat> {
        let budget = columnBudget(
            container: container, hasLeftColumn: true, hasRightColumn: oppositeWidth != nil)
        return panelMinimumWidth ... max(panelMinimumWidth, budget - (oppositeWidth ?? 0))
    }
}
