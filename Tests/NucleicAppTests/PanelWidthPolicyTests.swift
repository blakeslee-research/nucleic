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
    private let rail = PanelWidthPolicy.edgeRailThickness

    /// What the sides take out of the pane before the chat sees any of it: a floor-width column
    /// and its divider where panels are docked, the empty-region rail where they aren't.
    private func sides(_ left: Bool, _ right: Bool) -> CGFloat {
        (left ? floor + handle : rail) + (right ? floor + handle : rail)
    }

    // MARK: - Window minimum

    // MARK: - Resolved widths

    // MARK: - Divider range

    @Test("At the window's minimum a divider still can't be dragged over the chat")
    func dividerCannotReachTheChatAtTheWindowMinimum() {
        // The paneling area gets the window minus the fixed sidebar.
        let sidebar = CGFloat(306)
        for (left, right) in [(true, false), (false, true), (true, true)] {
            let window = PanelWidthPolicy.windowMinimumWidth(
                sidebarWidth: sidebar, leftFloor: left ? floor : nil, rightFloor: right ? floor : nil)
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

    // MARK: - The two together

    @Test("Above the window minimum, the chat always keeps its floor")
    func chatKeepsItsFloorAtEveryLegalWidth() {
        let sidebar = CGFloat(306)
        let stored: [CGFloat] = [160, 280, 640]
        for extra in stride(from: CGFloat(0), through: 800, by: 40) {
            for left in [nil, stored[0], stored[1], stored[2]] as [CGFloat?] {
                for right in [nil, stored[0], stored[1], stored[2]] as [CGFloat?] {
                    let container = PanelWidthPolicy.windowMinimumWidth(
                        sidebarWidth: sidebar,
                        leftFloor: left == nil ? nil : floor,
                        rightFloor: right == nil ? nil : floor) - sidebar + extra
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

    // MARK: - Per-pane floors

    // MARK: - VM Monitor over a Shell Viewer

}
