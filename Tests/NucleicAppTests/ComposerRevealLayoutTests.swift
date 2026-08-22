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

    /// The reveal slot must contribute its popup's height to the composer cluster. The cluster's
    /// measured height is what sizes the glass background and shadow drawn behind the popup, what
    /// bounds the hit-testable rectangle its buttons live in, and what `floatingComposerHeight`
    /// reserves as the transcript's tail inset. A slot pinned to `frame(height: 0)` — briefly
    /// shipped to stop the branch row moving — left the popup painting over bare transcript,
    /// outside the glass and unclickable.
    @Test func revealSlotContributesPopupHeightToCluster() async throws {
        let idle = VStack(spacing: 0) {
            Color.clear
                .frame(height: 0)
                .modifier(BoundedComposerReveal(maxHeight: 464))
            Color.blue.frame(height: 128)
        }
        .fixedSize(horizontal: false, vertical: true)
        let idleHeight = try await measuredHeight(of: idle)
        #expect(abs(idleHeight - 128) < 0.5, "Expected a 128pt idle cluster, got \(idleHeight)pt")

        let revealed = VStack(spacing: 0) {
            Color.red
                .frame(height: 180)
                .modifier(BoundedComposerReveal(maxHeight: 464))
            Color.blue.frame(height: 128)
        }
        .fixedSize(horizontal: false, vertical: true)
        let revealedHeight = try await measuredHeight(of: revealed)
        #expect(
            abs(revealedHeight - 308) < 0.5,
            "Expected the 180pt popup to grow the cluster to 308pt, got \(revealedHeight)pt")
    }
}
