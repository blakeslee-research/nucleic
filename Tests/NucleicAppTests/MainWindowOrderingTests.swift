import AppKit
import Testing

@testable import NucleicApp

/// The main window must stay an ordinary window: anything that outranks the app's other windows
/// stops it backgrounding when another app is clicked, and a high enough level also paints it
/// over the Dock (layer 20) and over an open menu-bar menu (layer 101).
@MainActor
@Suite("Main window ordering invariant")
struct MainWindowOrderingTests {
    @Test func ordinaryWindowHasNoDrift() {
        let found = MainWindowOrdering.drift(level: .normal, collectionBehavior: [])
        #expect(found.isEmpty)
        #expect(found == WindowOrderingDrift())
    }

    /// `.fullScreenPrimary` is what a normal zoomable window carries — it must not be treated as
    /// drift, or every fullscreen-capable window would look broken.
    @Test func normalWindowBehaviorsAreLeftAlone() {
        let behavior: NSWindow.CollectionBehavior = [.fullScreenPrimary, .participatesInCycle, .managed]
        #expect(MainWindowOrdering.drift(level: .normal, collectionBehavior: behavior).isEmpty)
    }

    @Test func anyRaisedLevelIsDrift() {
        // .floating (3) is enough to stop backgrounding; popUpMenu (101) is what clears menus.
        for level: NSWindow.Level in [.floating, .modalPanel, .mainMenu, .statusBar, .popUpMenu, .screenSaver] {
            let found = MainWindowOrdering.drift(level: level, collectionBehavior: [])
            #expect(found.level == level)
            #expect(found.behavior == nil)
            #expect(!found.isEmpty)
        }
    }

    /// A window can stop behaving like an ordinary window without any level change: these are how
    /// a utility panel opts out of normal window management.
    @Test func panelCollectionBehaviorsAreDrift() {
        for behavior: NSWindow.CollectionBehavior in [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary] {
            let found = MainWindowOrdering.drift(level: .normal, collectionBehavior: behavior)
            #expect(found.level == nil)
            #expect(found.behavior == behavior)
        }
    }

    /// Only the forbidden bits are reported, so the caller subtracts exactly those and leaves the
    /// window's legitimate behaviors intact.
    @Test func driftReportsOnlyTheForbiddenBits() {
        let found = MainWindowOrdering.drift(
            level: .floating,
            collectionBehavior: [.fullScreenPrimary, .canJoinAllSpaces, .managed]
        )
        #expect(found.level == .floating)
        #expect(found.behavior == .canJoinAllSpaces)
        #expect(!(found.behavior?.contains(.fullScreenPrimary) ?? false))
    }

    @Test func summaryNamesWhatDrifted() {
        let summary = MainWindowOrdering.drift(
            level: .popUpMenu, collectionBehavior: [.canJoinAllSpaces, .stationary]
        ).summary
        #expect(summary.contains("101"))
        #expect(summary.contains("canJoinAllSpaces"))
        #expect(summary.contains("stationary"))
        #expect(!summary.contains("fullScreenAuxiliary"))
    }
}
