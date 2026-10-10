import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The number the asking Mac's "Setting up this project…" bar shows is folded from the engine's
/// back-fill stages. The bar must only ever move forward, stay inside 0...1, and not flood the wire.
@Suite("Hydrangea materialization progress meter")
struct HydrangeaMaterializationProgressMeterTests {
    private typealias Meter = HydrangeaMaterializationProgressMeter

    private var stream: HydrangeaStreamKey { HydrangeaStreamKey(
        projectUUID: UUID(uuidString: "6C3F3B2A-0000-4000-8000-00000000A1B2")!, stream: .history) }

    @Test func theStagesMapOntoAnIncreasingBar() throws {
        let meter = Meter()
        let discovering = try #require(meter.fold(.discoveringHeads))
        let manifests = try #require(meter.fold(.discoveringManifests(stream: stream, discovered: 1)))
        let halfway = try #require(meter.fold(.fetching(completed: 5, total: 10)))
        let fetched = try #require(meter.fold(.fetching(completed: 10, total: 10)))
        let verifying = try #require(meter.fold(.verifying))
        let applying = try #require(meter.fold(.materializing))

        #expect(discovering == Meter.discovering)
        #expect(manifests == Meter.fetchStart)
        #expect(halfway == Meter.fetchStart + Meter.fetchSpan / 2)
        #expect(fetched == Meter.fetchStart + Meter.fetchSpan)
        #expect(verifying == Meter.verifying)
        #expect(applying == Meter.applying)
        #expect([discovering, manifests, halfway, fetched, verifying, applying]
            == [discovering, manifests, halfway, fetched, verifying, applying].sorted())
        #expect(applying < 1)
    }

    /// A pin that spans two key generations restarts the shard count; the bar must not follow it
    /// back down, and the second pass must not resume from zero.
    @Test func aRestartedCountNeverMovesTheBarBackwards() throws {
        let meter = Meter()
        let first = try #require(meter.fold(.fetching(completed: 8, total: 10)))
        #expect(meter.fold(.fetching(completed: 1, total: 4)) == nil)
        #expect(meter.fold(.discoveringHeads) == nil)
        let later = try #require(meter.fold(.fetching(completed: 10, total: 10)))
        #expect(later > first)
    }

    /// The engine reports on every shard; the wire gets a value only when the whole percent moves.
    @Test func itPublishesAtWholePercentSteps() {
        let meter = Meter()
        var published = 0
        for completed in 0...10_000 {
            if meter.fold(.fetching(completed: completed, total: 10_000)) != nil { published += 1 }
        }
        // 5% → 80% is 75 steps, plus the starting value.
        #expect(published == 76)
        #expect(meter.fold(.fetching(completed: 10_000, total: 10_000)) == nil)
    }

    @Test func nothingMissingMeansTheFetchIsAlreadyOver() throws {
        let meter = Meter()
        let value = try #require(meter.fold(.fetching(completed: 0, total: 0)))
        #expect(value == Meter.fetchStart + Meter.fetchSpan)
    }

    @Test func outOfRangeCountsAreClamped() throws {
        let meter = Meter()
        let over = try #require(meter.fold(.fetching(completed: 50, total: 10)))
        #expect(over == Meter.fetchStart + Meter.fetchSpan)
        let under = Meter()
        let low = try #require(under.fold(.fetching(completed: -5, total: 10)))
        #expect(low == Meter.fetchStart)
    }
}
