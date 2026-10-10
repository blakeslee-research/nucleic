import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

/// The fold is the one whole-mesh pass the app runs per publish, and the row lookup behind it runs
/// once per visible row per sidebar pass, so both have a ceiling here. Neither was the 0.8.1 (996)
/// stall itself — that was comparing two folds, and scanning a fold's rows linearly to find one —
/// but these budgets are what keep the next merge from moving that cost back onto the main thread.
@Suite("Nucleic projection budget")
struct NucleicProjectionBudgetTests {
    /// One frame at 120 Hz. Everything measured here runs on the main actor inside a sidebar pass,
    /// so a single derivation that needs a whole frame to itself has already dropped one.
    static let frame = Duration.microseconds(8_333)

    /// How many frames a measurement is allowed. The tests build unoptimised and run on whatever
    /// core CI hands out, so these numbers are several times the shipping app's — the budgets keep
    /// real headroom over the measurement because their job is to catch a change of *complexity
    /// class*, not to certify release timing. The old ceiling was two whole seconds, which no
    /// regression this side of a hang could have exceeded.
    ///
    /// Measured 2026-09-19, debug build, best of five: the fold 15.1 ms (1.8 frames) and the 500
    /// lookups 0.33 ms (0.04 frames). So the fold keeps ~4× headroom and the lookups ~25×, and the
    /// regression each is aimed at is far larger than that: reinstating the linear `sessionRow(_:)`
    /// scan multiplies the lookup pass by the row count, which blows a one-frame ceiling by 20×.
    static let foldFrames = 8
    static let lookupFrames = 1

    /// The fastest of several runs. A budget written against the mean is a budget that fails when
    /// the machine is busy: load can only ever move a measurement up, so the minimum is the run
    /// that got a clean shot at the CPU and the least noisy estimate of the real cost.
    static func fastest(of iterations: Int, _ body: () -> Void) -> Duration {
        var best: Duration?
        for _ in 0..<iterations {
            let started = ContinuousClock.now
            body()
            let elapsed = ContinuousClock.now - started
            if best == nil || elapsed < best! { best = elapsed }
        }
        return best ?? .zero
    }

    /// 500 sessions over 20 projects on one host — a heavy but real mesh.
    static func mesh() -> HydrangeaProjectionSnapshot {
        let sessions = (0..<500).map {
            ProjectionFixture.session("s\($0)", project: "p\($0 % 20)", createdAt: TimeInterval($0))
        }
        return ProjectionFixture.snapshot([ProjectionFixture.host("host", sessions: sessions)])
    }

    @Test("Folding a 500-session mesh stays well inside a frame budget")
    func largeFoldBudget() {
        let snapshot = Self.mesh()
        var projection: NucleicProjection?
        let elapsed = Self.fastest(of: 5) {
            projection = NucleicProjectionFold.fold(rows: snapshot, localHostID: "host")
        }

        #expect(projection?.sessionRows.count == 500)
        #expect(projection?.openSessions.count == 500)
        let budget = Self.frame * Self.foldFrames
        #expect(elapsed < budget, "fold took \(elapsed), budget \(budget)")
    }

    /// Sidebar-shaped: every row resolved by key, the way a pass resolves the row behind each
    /// visible cell. This is the shape that made the sidebar quadratic — `sessionRow(_:)` used to
    /// scan `sessionRows`, so one pass over a 500-row mesh cost 250k comparisons. With
    /// `sessionRowsByID` the same pass is 500 hashes, and the budget is tight enough that losing
    /// the index fails the test rather than merely slowing it down.
    @Test("Resolving every row of a 500-session mesh by key costs a fraction of a frame")
    func rowLookupBudget() {
        let projection = NucleicProjectionFold.fold(rows: Self.mesh(), localHostID: "host")
        let keys = projection.sessionRows.map {
            NucleicProjectionSessionKey(hostID: $0.hostID, sessionID: $0.sessionID)
        }

        var found = 0
        let elapsed = Self.fastest(of: 5) {
            found = 0
            for key in keys where projection.sessionRow(key) != nil { found += 1 }
        }

        #expect(found == 500)
        let budget = Self.frame * Self.lookupFrames
        #expect(elapsed < budget, "\(keys.count) lookups took \(elapsed), budget \(budget)")
    }
}
