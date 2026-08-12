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
}
