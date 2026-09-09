import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import NucleicProtocol
import Testing

/// The fold is the one whole-mesh pass the app runs per publish, so its cost has a ceiling here.
/// The 0.8.1 (996) stall was never the fold — it was comparing two of its results — but the
/// budget is what keeps the next merge from moving that cost back onto the main thread.
@Suite("Nucleic projection budget")
struct NucleicProjectionBudgetTests {
    @Test("Folding a 500-session mesh stays well inside a frame budget")
    func largeFoldBudget() {
        let sessions = (0..<500).map {
            ProjectionFixture.session("s\($0)", project: "p\($0 % 20)", createdAt: TimeInterval($0))
        }
        let snapshot = ProjectionFixture.snapshot([
            ProjectionFixture.host("host", sessions: sessions)
        ])

        let started = ContinuousClock.now
        let projection = NucleicProjectionFold.fold(rows: snapshot, localHostID: "host")
        let elapsed = ContinuousClock.now - started

        #expect(projection.sessionRows.count == 500)
        #expect(projection.openSessions.count == 500)
        let underBudget = elapsed < .seconds(2)
        #expect(underBudget, "fold took \(elapsed)")
    }
}
