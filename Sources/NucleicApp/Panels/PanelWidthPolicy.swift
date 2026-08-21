import CoreGraphics

/// The width rules that keep the chat legible when panels are docked beside it.
///
/// The paneling root lays the chat and its side columns out in one `HStack`, and an `HStack`
/// has no notion of "squeeze the middle first": once the columns claim more than the row can
/// give, the chat doesn't shrink — it lays out at its own width inside a smaller slot. Nothing
/// in SwiftUI prevents that, so the columns are bounded here instead.
///
/// Everything that decides a column's width goes through this one type — the width the layout
/// renders, the range a divider drag can reach, and the window's own minimum — so the three can
/// never disagree. That is what makes the guarantee hold from both ends: a window narrow enough
/// to crowd the chat can't be made, and in the narrowest window that can, the dividers have
/// nowhere left to go.
///
/// This is the arithmetic half of the guarantee, and on its own it is only as good as its
/// constants — one of them being 76pt short is what put a panel over the transcript in the first
/// place. The other half is structural and lives in `PaneledChatView`: the chat and each side
/// region are clipped to their own slots, so a chat that does overflow is cut off at the divider
/// rather than drawn over its neighbour. The numbers here are what keep that clip from ever
/// having anything to cut.
enum PanelWidthPolicy {
    /// The narrowest the chat column may become.
    ///
    /// Set by the composer's control row, which holds the widest run of things in the chat that
    /// cannot reflow or truncate. Written out as the sum it actually is, because the number is
    /// only correct while every term in it is: an earlier "about 490pt" estimate left this at
    /// 500, some 76pt under the row's real width, and the composer card was drawn straight out of
    /// its slot and under the panel beside it.
    ///
    /// Measured end to end, from the chat's edge inward, with the row's `Spacer` already at zero:
    static let chatMinimumWidth: CGFloat =
        28          // `SessionDetailView.transcriptInset` — the reading column's leading inset
        + 14        // the composer card's own leading inset
        + 208       // Auto / Merge / attach: fixed-size controls, 8pt apart
        + 8         // the gap the `Spacer` collapses to
        + 240       // `IntelligenceSlider.preferredWidth`
        + 8
        + 28        // `SessionDetailView.sendButtonWidth` — the stash column
        + 14        // the card's trailing inset
        + 28        // and the reading column's

    /// The empty-region rail: the 12pt strip a side with no panels in it shows in place of a
    /// column, so there is somewhere to drop one. It sits in the same `HStack` as the chat and
    /// costs the chat width exactly as a column does, which is why it is budgeted here.
    ///
    /// The rail leans a few points wider while a pane drag is in flight. That transient is
    /// deliberately *not* budgeted: it eats into the reading column's 28pt inset and nothing
    /// drawn in the chat reaches that far, so paying for it permanently would only make every
    /// window 20pt wider than it needs to be.
    static let edgeRailThickness: CGFloat = 12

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

    /// What the two side regions take out of the pane before the chat gets any: a floor-width
    /// column and its divider on a side that holds panels, the empty-region rail on a side that
    /// doesn't. Every side always costs something, which is why this is not a count of columns.
    static func sideCost(hasLeftColumn: Bool, hasRightColumn: Bool) -> CGFloat {
        (hasLeftColumn ? columnCost : edgeRailThickness)
            + (hasRightColumn ? columnCost : edgeRailThickness)
    }

    /// What the paneling area needs in order to show the widest page it can draw plus the columns
    /// docked around it.
    static func detailMinimumWidth(hasLeftColumn: Bool, hasRightColumn: Bool) -> CGFloat {
        max(chatMinimumWidth, detailSurfaceMinimumWidth)
            + sideCost(hasLeftColumn: hasLeftColumn, hasRightColumn: hasRightColumn)
    }

    /// The window's minimum content width: the fixed sidebar, the widest floor any page drawn in
    /// the pane has, and then the side regions on top of that.
    ///
    /// The columns are *added* to the page's floor rather than compared against it. They were a
    /// maximum once, on the reasoning that ``detailSurfaceMinimumWidth`` belongs to the home
    /// dashboard and the columns dock around a chat, so the two are never on screen together. The
    /// arithmetic that came out of it was worse than the reasoning: the dashboard's 768pt floor is
    /// wider than the chat's floor and one column put together, so docking a panel raised the
    /// window's minimum by *nothing*. The window never grew, the panel's width came out of the
    /// chat's share instead, and the chat — already at a floor set too low (see
    /// ``chatMinimumWidth``) — was drawn out from under itself and beneath the panel. Summing is
    /// what makes docking a panel widen the window, which is the whole point of a minimum that
    /// knows about panels.
    ///
    /// The sidebar is added on top of all of it rather than sharing in the squeeze: it holds a
    /// pinned width, and the deficit being taken out of it instead is what once clipped its search
    /// field and tab bar.
    ///
    /// The cost of summing is that a window with a panel docked keeps that panel's width in its
    /// minimum while the pane is showing the dashboard instead of a chat — the layout is a global
    /// working arrangement, not a per-chat one, so the columns outlive the chat they were opened
    /// beside. That leaves such a window up to one column wider than the dashboard alone needs,
    /// which costs nothing but a little room; the alternative was the overlap.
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
        sidebarWidth
            + detailMinimumWidth(hasLeftColumn: hasLeftColumn, hasRightColumn: hasRightColumn)
    }

    /// The room left for the side columns once the chat, the dividers and any empty-side rails
    /// have taken their share. Never negative: a container too small for the chat alone leaves the
    /// columns nothing, and they fall back to their floors below.
    static func columnBudget(container: CGFloat, hasLeftColumn: Bool, hasRightColumn: Bool) -> CGFloat {
        let sides = (hasLeftColumn ? handleThickness : edgeRailThickness)
            + (hasRightColumn ? handleThickness : edgeRailThickness)
        return max(0, container - sides - chatMinimumWidth)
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
