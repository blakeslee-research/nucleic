import AppKit
import SwiftUI
import Testing

@testable import NucleicApp

@Suite("Composer reveal sizing")
@MainActor
struct ComposerRevealLayoutTests {
    private final class Probe {
        var height: CGFloat = -1
    }

    private func measuredHeight<V: View>(of root: V) async throws -> CGFloat {
        let probe = Probe()
        let measured = root.onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            probe.height = $0
        }
        let hostingView = NSHostingView(rootView: measured)
        hostingView.frame = NSRect(x: 0, y: 0, width: 600, height: 592)

        // Preferences and their state writes settle asynchronously across layout passes.
        for _ in 0..<4 {
            hostingView.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        return probe.height
    }

    @Test func emptyRevealSlotStaysCollapsed() {
        #expect(ComposerRevealLayout.height(contentHeight: 0, maxHeight: 592) == 0)
    }

    @Test func ordinaryPopupFitsItsContent() {
        #expect(ComposerRevealLayout.height(contentHeight: 180, maxHeight: 592) == 180)
    }

    @Test func oversizedPopupIsCapped() {
        #expect(ComposerRevealLayout.height(contentHeight: 900, maxHeight: 592) == 592)
    }

    @Test func cardParkedAtItsTopKeepsACrispEdge() {
        #expect(ComposerRevealLayout.topFadeDepth(scrollOffset: 0) == 0)
        #expect(ComposerRevealLayout.topFadeDepth(scrollOffset: -40) == 0)
    }

    @Test func topFadeRampsInWithTheFirstPointsOfScroll() {
        let partial = ComposerRevealLayout.topFadeDepth(scrollOffset: 8)
        #expect(partial == 8)
        #expect(partial < ComposerRevealLayout.maxTopFadeDepth)
    }

    @Test func topFadeStopsAtItsFullDepth() {
        #expect(
            ComposerRevealLayout.topFadeDepth(scrollOffset: 900)
                == ComposerRevealLayout.maxTopFadeDepth)
    }

    /// The viewport starts at zero, so the popup must still be measured from inside that collapsed
    /// scroll view and expand on the following SwiftUI layout pass.
    @Test func collapsedViewportStillMeasuresNewPopup() async throws {
        let root = Color.red
            .frame(height: 180)
            .modifier(BoundedComposerReveal(maxHeight: 592))
        let height = try await measuredHeight(of: root)
        #expect(abs(height - 180) < 0.5)
    }

    /// The pane proposes its full available height. The combined cluster must retain its ideal
    /// height instead of volunteering to fill that proposal at rest.
    @Test func intrinsicClusterDoesNotAdoptPaneProposal() async throws {
        let root = Color.red
            .frame(height: 128)
            .fixedSize(horizontal: false, vertical: true)
        let height = try await measuredHeight(of: root)
        #expect(abs(height - 128) < 0.5, "Expected a 128pt idle cluster, got \(height)pt")
    }

    @Test func clusterCeilingStillCapsOversizedContent() async throws {
        let root = VStack(spacing: 0) {
            Color.red
                .frame(height: 900)
                .modifier(BoundedComposerReveal(maxHeight: 464))
            Color.blue.frame(height: 128)
        }
        .fixedSize(horizontal: false, vertical: true)
        let height = try await measuredHeight(of: root)
        #expect(abs(height - 592) < 0.5, "Expected a 592pt capped cluster, got \(height)pt")
    }
}
