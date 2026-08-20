import Foundation
import Testing

@testable import HydrangeaCore

@Suite("Hydrangea cadence")
struct HydrangeaCadenceTests {
    @Test func backsOffExponentiallyToTheCap() {
        var cadence = HydrangeaCadence()
        #expect(cadence.interval == 20)
        cadence.recordNoOp()
        #expect(cadence.interval == 40)
        cadence.recordNoOp()
        #expect(cadence.interval == 80)
        cadence.recordNoOp()
        #expect(cadence.interval == 120)  // capped, not 160
        cadence.recordNoOp()
        #expect(cadence.interval == 120)
    }

    @Test func snapshotAndActivityResetTheInterval() {
        var cadence = HydrangeaCadence()
        cadence.recordNoOp()
        cadence.recordNoOp()
        cadence.recordSnapshot()
        #expect(cadence.interval == 20)

        cadence.recordNoOp()
        cadence.recordActivity()
        #expect(cadence.interval == 20)
    }

    @Test func configuredBaseFeedsResetsWithoutShrinkingAboveTheHistoricalCap() {
        var cadence = HydrangeaCadence(configuredBaseInterval: 45)
        #expect(cadence.interval == 45)
        cadence.recordNoOp()
        #expect(cadence.interval == 90)
        cadence.recordNoOp()
        #expect(cadence.interval == 120)
        cadence.recordSnapshot()
        #expect(cadence.interval == 45)

        cadence.reconfigure(baseInterval: 300)
        cadence.recordNoOp()
        #expect(cadence.interval == 300)
        cadence.recordActivity()
        #expect(cadence.interval == 300)
    }
}
