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

    @Test("a sample is available again once the hour rolls")
    func refillsAfterWindow() {
        var budget = HangSampleBudget(limit: 3, window: .seconds(3600))
        for i in 0..<3 {
            let admitted = budget.admit(now: t0 + .seconds(i * 10))
            #expect(admitted)
        }
        let beforeRoll = budget.admit(now: t0 + .seconds(3599))
        #expect(!beforeRoll)
        // The first admission (t0) ages out at t0+3600; the other two have not.
        let afterRoll = budget.admit(now: t0 + .seconds(3600))
        #expect(afterRoll)
        let justAfterRoll = budget.admit(now: t0 + .seconds(3601))
        #expect(!justAfterRoll)
        // t0+10 and t0+20 age out next.
        let nextRoll = budget.admit(now: t0 + .seconds(3610))
        #expect(nextRoll)
    }
}
