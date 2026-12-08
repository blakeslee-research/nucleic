import Foundation
import Testing

@testable import NucleicApp

@Suite("Hang reporter sample budget")
struct HangReporterBudgetTests {
    private let t0 = ContinuousClock.now

    @Test("three samples within an hour, then no more")
    func capsWithinWindow() {
        var budget = HangSampleBudget(limit: 3, window: .seconds(3600))
        let first = budget.admit(now: t0)
        #expect(first)
        let second = budget.admit(now: t0 + .seconds(60))
        #expect(second)
        let third = budget.admit(now: t0 + .seconds(120))
        #expect(third)
        let fourth = budget.admit(now: t0 + .seconds(180))
        #expect(!fourth)
        let withinHour = budget.admit(now: t0 + .seconds(3599))
        #expect(!withinHour)
    }

}
