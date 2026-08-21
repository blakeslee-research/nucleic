import CoreGraphics
import Foundation
import Testing

@testable import NucleicApp

/// The rules that stop a docked panel from being drawn over the transcript. The layout can't be
/// asserted on directly, so the arithmetic it reads from is checked here instead: whatever the
/// columns resolve to has to leave the chat its floor, and at the window's own minimum a divider
/// has to have nowhere left to go.
@Suite("Panel width policy")
struct PanelWidthPolicyTests {
    private let chat = PanelWidthPolicy.chatMinimumWidth
    private let surface = PanelWidthPolicy.detailSurfaceMinimumWidth
    private let floor = PanelWidthPolicy.panelMinimumWidth
    private let handle = PanelWidthPolicy.handleThickness
    private let rail = PanelWidthPolicy.edgeRailThickness

    /// What the sides take out of the pane before the chat sees any of it: a floor-width column
    /// and its divider where panels are docked, the empty-region rail where they aren't.
    private func sides(_ left: Bool, _ right: Bool) -> CGFloat {
        (left ? floor + handle : rail) + (right ? floor + handle : rail)
    }

    // MARK: - Window minimum

    @Test("Window minimum is the sidebar, the widest page in the pane, and the sides on top")
    func windowMinimumAddsTheSidesToThePagesFloor() {
        let sidebar: CGFloat = 306
        let width = { (left: Bool, right: Bool) in
            PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, hasLeftColumn: left, hasRightColumn: right)
        }

        for (left, right) in [(false, false), (true, false), (false, true), (true, true)] {
            #expect(width(left, right) == sidebar + max(chat, surface) + sides(left, right))
        }
        // Which side is docked doesn't change the cost.
        #expect(width(true, false) == width(false, true))
        // Docking never *narrows* the window.
        #expect(width(true, false) >= width(false, false))
        #expect(width(true, true) >= width(true, false))
    }

    @Test("Docking a panel always widens the window by the panel's own cost")
    func dockingAColumnAlwaysCostsTheWindowWidth() {
        // The regression this whole fix is about. The columns used to be compared against the
        // widest page's floor rather than added to it, and that floor is wider than the chat's
        // floor and a column put together — so docking a panel raised the minimum by nothing, the
        // window never grew to make room, and the panel's width came out of the chat instead.
        let sidebar: CGFloat = 306
        let width = { (left: Bool, right: Bool) in
            PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, hasLeftColumn: left, hasRightColumn: right)
        }
        // A docked column costs its floor and divider, less the rail it replaces.
        let cost = floor + handle - rail
        #expect(cost > 0)
        #expect(width(true, false) - width(false, false) == cost)
        #expect(width(false, true) - width(false, false) == cost)
        #expect(width(true, true) - width(false, false) == 2 * cost)
    }

    @Test("The chat's floor covers the composer row that sets it")
    func chatFloorClearsTheComposerControlRow() {
        // The row, from the chat's edge inward: reading inset, card inset, the fixed-size
        // Auto/Merge/attach cluster, the Intelligence rail, the stash column, and back out again.
        // A floor under this is a floor the composer card is drawn straight out of — which is how
        // it ended up under the panel beside it, 500pt being some 76pt short.
        #expect(chat >= 28 + 14 + 208 + 8 + 240 + 8 + 28 + 14 + 28)
    }

    @Test("The pane is never narrower than the widest page drawn in it")
    func paneAlwaysClearsTheSurfaceFloor() {
        // Whatever is docked, the window leaves the pane at least the home dashboard's floor —
        // this is the guarantee that stops a page being laid out wider than its own bounds and
        // drawn over both edges, and it holds without the sidebar giving up any of its width.
        let sidebar: CGFloat = 306
        for (left, right) in [(false, false), (true, false), (false, true), (true, true)] {
            let window = PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, hasLeftColumn: left, hasRightColumn: right)
            // Not just the pane: what is left of it once the columns and rails beside the page
            // have been paid for. That remainder is the slot the page is actually drawn in.
            #expect(window - sidebar - sides(left, right) >= surface)
        }
    }

    // MARK: - Resolved widths

    @Test("Stored widths are left alone when they fit")
    func storedWidthsSurviveInARoomyWindow() {
        let widths = PanelWidthPolicy.columnWidths(container: 1600, left: 280, right: 320)
        #expect(widths.left == 280)
        #expect(widths.right == 320)
    }

    @Test("An empty side resolves to no column at all")
    func emptySideStaysNil() {
        let widths = PanelWidthPolicy.columnWidths(container: 1200, left: nil, right: 400)
        #expect(widths.left == nil)
        #expect(widths.right == 400)
        let none = PanelWidthPolicy.columnWidths(container: 1200, left: nil, right: nil)
        #expect(none.left == nil)
        #expect(none.right == nil)
    }

    @Test("A stored width under the floor is raised to it")
    func storedWidthBelowFloorIsRaised() {
        let widths = PanelWidthPolicy.columnWidths(container: 1600, left: 40, right: nil)
        #expect(widths.left == floor)
    }

    @Test("Columns that no longer fit give up the overflow above their floors, exactly")
    func overflowIsSharedAboveTheFloors() throws {
        // Room for 500pt of column between the two, against 700pt of stored width.
        let container = chat + 2 * handle + 500
        let widths = PanelWidthPolicy.columnWidths(container: container, left: 500, right: 200)
        let left = try #require(widths.left)
        let right = try #require(widths.right)

        #expect(abs(left + right - 500) < 0.001)   // the chat is left exactly its floor
        #expect(left >= floor && right >= floor)   // neither is pushed under to spare the other
        #expect(left > right)                      // and the wider column stays the wider one

        // Each keeps its share of what it held above the floor — 340 and 40 of 380 — scaled into
        // the 180pt the budget has above the two floors.
        let scale = (500 - 2 * floor) / (700 - 2 * floor)
        #expect(abs(left - (floor + 340 * scale)) < 0.001)
        #expect(abs(right - (floor + 40 * scale)) < 0.001)
    }

    @Test("Overflow leaves both columns at their floors rather than under them")
    func floorsHoldWhenTheresNoRoomAtAll() {
        // Narrower than the window minimum can ever be — a display smaller than the floor, or a
        // frame restored from a larger one. The panels keep their floors; the chat takes the hit.
        let widths = PanelWidthPolicy.columnWidths(container: 400, left: 280, right: 280)
        #expect(widths.left == floor)
        #expect(widths.right == floor)
    }

    @Test("One column gives back only what it has to")
    func singleColumnShrinksToFit() {
        // The empty left side still costs its rail, so the budget is what's left after that too.
        let container = chat + handle + rail + 220
        let widths = PanelWidthPolicy.columnWidths(container: container, left: nil, right: 400)
        #expect(widths.right == 220)
        #expect(widths.left == nil)
    }

    // MARK: - Divider range

    @Test("At the window's minimum a divider still can't be dragged over the chat")
    func dividerCannotReachTheChatAtTheWindowMinimum() {
        // The paneling area gets the window minus the fixed sidebar.
        let sidebar = CGFloat(306)
        for (left, right) in [(true, false), (false, true), (true, true)] {
            let window = PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, hasLeftColumn: left, hasRightColumn: right)
            let container = window - sidebar
            let widths = PanelWidthPolicy.columnWidths(
                container: container, left: left ? 280 : nil, right: right ? 280 : nil)
            let opposite: CGFloat? = left && right ? widths.right : nil
            let range = PanelWidthPolicy.widthRange(container: container, oppositeWidth: opposite)
            let gutters = (left ? handle : rail) + (right ? handle : rail)

            #expect(range.lowerBound == floor)
            // Dragged as far as it goes, the column and its opposite still leave the chat whole.
            #expect(container - gutters - range.upperBound - (opposite ?? 0) >= chat - 0.001)
        }
    }

    @Test("A pane area cut to chat plus both floors pins the dividers outright")
    func dividerIsPinnedWhenThereIsNothingButFloors() {
        // The dead end the policy intends: nowhere left to drag, so nothing to drag over the chat.
        // This is now *narrower* than any window the minimum allows — the widest page's floor is
        // wider than the chat's, so a legal window always has some slack — but it is the state the
        // arithmetic has to survive, since a frame restored from a larger display can land here.
        let container = chat + 2 * (floor + handle)
        let widths = PanelWidthPolicy.columnWidths(container: container, left: 280, right: 280)
        #expect(widths.left == floor)
        #expect(widths.right == floor)
        let range = PanelWidthPolicy.widthRange(container: container, oppositeWidth: widths.right)
        #expect(range.lowerBound == floor)
        #expect(range.upperBound == floor)
    }

    @Test("A divider can be dragged only up to the chat's floor")
    func dividerStopsAtTheChatsFloor() {
        let container: CGFloat = 1200
        let range = PanelWidthPolicy.widthRange(container: container, oppositeWidth: nil)
        // One divider on this side, the empty-region rail on the other.
        #expect(range.upperBound == container - handle - rail - chat)
        // Dragged to that bound, the chat is left exactly its minimum — not a point less.
        #expect(container - handle - rail - range.upperBound == chat)
    }

    @Test("A divider's reach accounts for the column across from it")
    func dividerRangeLeavesRoomForTheOppositeColumn() {
        let container: CGFloat = 1200
        let opposite: CGFloat = 300
        let range = PanelWidthPolicy.widthRange(container: container, oppositeWidth: opposite)
        #expect(range.upperBound == container - 2 * handle - chat - opposite)
        // Both columns at their bounds still leave the chat whole.
        #expect(container - 2 * handle - range.upperBound - opposite == chat)
    }

    @Test("The range never inverts, however cramped the window")
    func rangeStaysValidBelowTheMinimum() {
        for container in stride(from: CGFloat(0), through: 900, by: 50) {
            for opposite in [nil, CGFloat(160), CGFloat(600)] {
                let range = PanelWidthPolicy.widthRange(
                    container: container, oppositeWidth: opposite)
                #expect(range.lowerBound == floor)
                #expect(range.upperBound >= range.lowerBound)
            }
        }
    }

    // MARK: - The two together

    @Test("Resolved columns always fit inside the divider ranges offered for them")
    func resolvedWidthsAgreeWithTheDividerRanges() throws {
        let stored: [CGFloat] = [160, 280, 400, 900]
        for container in stride(from: CGFloat(600), through: 2000, by: 100) {
            for left in stored {
                for right in stored {
                    let widths = PanelWidthPolicy.columnWidths(
                        container: container, left: left, right: right)
                    let resolvedLeft = try #require(widths.left)
                    let resolvedRight = try #require(widths.right)
                    let leftRange = PanelWidthPolicy.widthRange(
                        container: container, oppositeWidth: resolvedRight)
                    let rightRange = PanelWidthPolicy.widthRange(
                        container: container, oppositeWidth: resolvedLeft)
                    // Within rounding: a resolved width is never outside the range its own
                    // divider would clamp it to, so the layout doesn't jump when a drag starts.
                    #expect(resolvedLeft <= leftRange.upperBound + 0.001)
                    #expect(resolvedRight <= rightRange.upperBound + 0.001)
                }
            }
        }
    }

    @Test("Above the window minimum, the chat always keeps its floor")
    func chatKeepsItsFloorAtEveryLegalWidth() {
        let sidebar = CGFloat(306)
        let stored: [CGFloat] = [160, 280, 640]
        for extra in stride(from: CGFloat(0), through: 800, by: 40) {
            for left in [nil, stored[0], stored[1], stored[2]] as [CGFloat?] {
                for right in [nil, stored[0], stored[1], stored[2]] as [CGFloat?] {
                    let container = PanelWidthPolicy.windowMinimumWidth(
                        sidebarWidth: sidebar,
                        hasLeftColumn: left != nil,
                        hasRightColumn: right != nil) - sidebar + extra
                    let widths = PanelWidthPolicy.columnWidths(
                        container: container, left: left, right: right)
                    let gutters = (left == nil ? rail : handle) + (right == nil ? rail : handle)
                    let chatWidth = container - gutters
                        - (widths.left ?? 0) - (widths.right ?? 0)
                    #expect(chatWidth >= chat - 0.001)
                }
            }
        }
    }
}
