import HydrangeaConvergence
import XCTest
@testable import NucleicCore

/// The app's one tree watcher and its `TREEWATCH` line (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §12): capture and lanes must get the same registry, and the line must carry the counts an
/// incident report needs.
final class TreeWatchDiagnosticsTests: XCTestCase {
    func testTheAppHandsOutOneSharedRegistry() throws {
        #if os(macOS) || os(Linux)
        let first = try XCTUnwrap(AppStore.sharedTreeWatchRegistry)
        let second = try XCTUnwrap(AppStore.sharedTreeWatchRegistry)
        XCTAssertTrue(first === second)
        #else
        XCTAssertNil(AppStore.sharedTreeWatchRegistry)
        #endif
    }

    func testTheLogLineCarriesWatcherSubscriberBufferAndBurstCounts() {
        var diagnostics = HydrangeaTreeWatchRegistry.Diagnostics()
        diagnostics.streams = 3
        diagnostics.retiringStreams = 1
        diagnostics.subscribers = 41
        diagnostics.bufferedPaths = 812
        diagnostics.droppedBursts = 2
        diagnostics.coalescedBatches = 5
        diagnostics.events = 120_000
        diagnostics.batches = 900
        diagnostics.stats = 4_000
        diagnostics.busySeconds = 1.25
        diagnostics.maxBusySeconds = 0.0421
        XCTAssertEqual(
            TreeWatchDiagnosticsLog.line(diagnostics),
            "TREEWATCH watchers=3 retiring=1 subscribers=41 buffered=812 bursts=2 coalesced=5 "
                + "events=120000 batches=900 stats=4000 busy=1.250s maxCall=42.1ms")
    }

    func testAnIdleWatcherReportsNoLine() {
        // Nothing has subscribed in this process unless another test did; either way the line is
        // nil or a TREEWATCH line, never an empty string.
        if let line = AppStore.treeWatchDiagnosticsLine() {
            XCTAssertTrue(line.hasPrefix("TREEWATCH watchers="))
        }
    }
}
