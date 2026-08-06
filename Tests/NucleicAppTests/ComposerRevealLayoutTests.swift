import AppKit
import SwiftUI
import Testing

@testable import NucleicApp

@Suite("Composer reveal sizing")
@MainActor
struct ComposerRevealLayoutTests {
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
        final class Probe {
            var height: CGFloat = -1
        }
        let probe = Probe()
        let root = Color.red
            .frame(height: 180)
            .modifier(BoundedComposerReveal(maxHeight: 592))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                probe.height = $0
            }
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = NSRect(x: 0, y: 0, width: 600, height: 592)

        // Preferences and their state write settle asynchronously across layout passes.
        for _ in 0..<4 {
            hostingView.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(abs(probe.height - 180) < 0.5)
    }
}
