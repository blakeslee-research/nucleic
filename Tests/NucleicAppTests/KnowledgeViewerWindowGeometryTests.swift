import AppKit
import Testing

@testable import NucleicApp

@Suite("Knowledge viewer window geometry")
struct KnowledgeViewerWindowGeometryTests {
    @Test("A cascaded window is moved wholly inside the visible frame")
    func clampsCascadedWindow() {
        let visible = NSRect(x: 0, y: 25, width: 1_512, height: 900)
        let window = NSRect(x: 500, y: -20, width: 1_120, height: 760)

        let fitted = KnowledgeViewerWindowGeometry.fitting(window, in: visible)

        #expect(fitted == NSRect(x: 392, y: 25, width: 1_120, height: 760))
        #expect(visible.contains(fitted))
    }

    @Test("A window larger than the usable display is reduced to fit")
    func shrinksOversizedWindow() {
        let visible = NSRect(x: -1_024, y: 30, width: 1_024, height: 700)
        let window = NSRect(x: -900, y: 100, width: 1_120, height: 760)

        let fitted = KnowledgeViewerWindowGeometry.fitting(window, in: visible)

        #expect(fitted == visible)
    }

    @Test("An already visible window keeps its size and position")
    func preservesVisibleWindow() {
        let visible = NSRect(x: 100, y: 50, width: 1_800, height: 1_000)
        let window = NSRect(x: 300, y: 170, width: 1_120, height: 760)

        #expect(KnowledgeViewerWindowGeometry.fitting(window, in: visible) == window)
    }
}
