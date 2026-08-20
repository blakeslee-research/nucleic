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
    private let floor = PanelWidthPolicy.panelMinimumWidth
    private let handle = PanelWidthPolicy.handleThickness

    // MARK: - Window minimum

    @Test("Window minimum is the sidebar, the chat, and one floor-width column per docked side")
    func windowMinimumAddsUpPerDockedSide() {
        let sidebar: CGFloat = 306
        let bare = PanelWidthPolicy.windowMinimumWidth(
            sidebarWidth: sidebar, hasLeftColumn: false, hasRightColumn: false)
        let one = PanelWidthPolicy.windowMinimumWidth(
            sidebarWidth: sidebar, hasLeftColumn: false, hasRightColumn: true)
        let both = PanelWidthPolicy.windowMinimumWidth(
            sidebarWidth: sidebar, hasLeftColumn: true, hasRightColumn: true)

        #expect(bare == sidebar + chat)
        #expect(one == bare + floor + handle)
        #expect(both == bare + 2 * (floor + handle))
        // Which side is docked doesn't change the cost.
        #expect(PanelWidthPolicy.windowMinimumWidth(
            sidebarWidth: sidebar, hasLeftColumn: true, hasRightColumn: false) == one)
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
        let container = chat + handle + 220
        let widths = PanelWidthPolicy.columnWidths(container: container, left: nil, right: 400)
        #expect(widths.right == 220)
        #expect(widths.left == nil)
    }

    // MARK: - Divider range

    @Test("At the window's minimum a divider cannot be dragged at all")
    func dividerIsPinnedAtTheWindowMinimum() {
        // The paneling area gets the window minus the fixed sidebar.
        let sidebar = CGFloat(306)
        for (left, right) in [(true, false), (false, true), (true, true)] {
            let window = PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, hasLeftColumn: left, hasRightColumn: right)
            let container = window - sidebar
            let widths = PanelWidthPolicy.columnWidths(
                container: container, left: left ? 280 : nil, right: right ? 280 : nil)
            let range = PanelWidthPolicy.widthRange(
                container: container, oppositeWidth: left && right ? widths.right : nil)
            // Lower bound *is* the upper bound: nowhere to drag, so nothing to drag over the chat.
            #expect(range.lowerBound == floor)
            #expect(range.upperBound == floor)
        }
    }

    @Test("A divider can be dragged only up to the chat's floor")
    func dividerStopsAtTheChatsFloor() {
        let container: CGFloat = 1200
        let range = PanelWidthPolicy.widthRange(container: container, oppositeWidth: nil)
        #expect(range.upperBound == container - handle - chat)
        // Dragged to that bound, the chat is left exactly its minimum — not a point less.
        #expect(container - handle - range.upperBound == chat)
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
                    let dividers = handle
                        * CGFloat((left == nil ? 0 : 1) + (right == nil ? 0 : 1))
                    let chatWidth = container - dividers
                        - (widths.left ?? 0) - (widths.right ?? 0)
                    #expect(chatWidth >= chat - 0.001)
                }
            }
        }
    }
}
