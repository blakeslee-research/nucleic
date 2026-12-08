import Foundation
import Testing
@testable import HydrangeaCore
@testable import HydrangeaNode

/// Canary 1036, octopus, four hours: 681 s of hourly GC over two big projects freeing under 1 MB
/// (one pass decoded 284,800 manifests for 164 s and 1.09 GB), and two projects that were
/// `skippedKeyMissing` every hour. A project whose passes keep finding nothing now backs its own
/// interval off, a project with no key waits six hours, and growth or a real yield brings the hour
/// back. The rules are pure, so they run here against an injected clock rather than a node.
@Suite("HydrangeaNode GC adaptive schedule")
struct HydrangeaGCScheduleTests {
    private static let hour: TimeInterval = 3600
    private static let mebibyte: UInt64 = 1 << 20
    private let project = UUID(uuidString: "39E59D6F-1111-4222-8333-444455556666")!

    private func observation(
        _ outcome: HydrangeaGCOutcome = .completed,
        freed: UInt64 = 0,
        manifests: Int? = 1_000,
        peak: UInt64? = 100 * (1 << 20)
    ) -> HydrangeaGCProjectSchedule.Observation {
        .init(
            outcome: outcome, bytesFreed: freed, manifestCount: manifests,
            peakFootprintDeltaBytes: peak)
    }

    /// One project's schedule state, fed observations the way the producer feeds it.
    private final class Fixture {
        var value = HydrangeaGarbageCollectionScheduleState()
        let project: UUID
        init(_ project: UUID) { self.project = project }

        /// The same observation `passes` times, returning the changes it logged.
        @discardableResult
        func feed(
            _ observation: HydrangeaGCProjectSchedule.Observation, passes: Int = 1
        ) -> [HydrangeaGCProjectSchedule.Change] {
            var changes: [HydrangeaGCProjectSchedule.Change] = []
            for _ in 0..<passes {
                if let change = value.observeSchedule(project: project, observation) {
                    changes.append(change)
                }
            }
            return changes
        }

        var interval: TimeInterval { value.retryDelay(for: project) }
    }

    @Test("Three consecutive low-yield passes double the interval: 1 h, 2 h, 4 h, then the 24 h cap")
    func lowYieldPassesBackOffGeometricallyToTheCap() {
        let state = Fixture(project)
        // Two passes are not enough.
        #expect(state.feed(observation(freed: 105_000), passes: 2).isEmpty)
        #expect(state.interval == Self.hour)

        let first = state.feed(observation(freed: 105_000))
        #expect(first == [.init(intervalSeconds: 2 * Self.hour, reason: .lowYield)])
        #expect(state.interval == 2 * Self.hour)
        // The streak restarts after each backoff.
        #expect(state.feed(observation(freed: 0), passes: 2).isEmpty)
        #expect(state.interval == 2 * Self.hour)
        #expect(state.feed(observation(freed: 0)).map(\.intervalSeconds) == [4 * Self.hour])

        // 4 h -> 8 h -> 16 h -> 24 h (capped), then nothing further to log.
        let rest = state.feed(observation(freed: 0), passes: 3 * 4)
        #expect(rest.map(\.intervalSeconds) == [8 * Self.hour, 16 * Self.hour, 24 * Self.hour])
        #expect(state.interval == 24 * Self.hour)
        #expect(state.value.lowYieldBackoffs == 5)
    }

    @Test("A pass freeing less than 1 MiB is low-yield; one freeing 1 MiB resets to the hour")
    func aRealYieldResetsToTheHour() {
        let state = Fixture(project)
        state.feed(observation(freed: Self.mebibyte - 1), passes: 6)
        #expect(state.interval == 4 * Self.hour)

        let reset = state.feed(observation(freed: Self.mebibyte))
        #expect(reset == [.init(intervalSeconds: Self.hour, reason: .resetFreed)])
        #expect(state.interval == Self.hour)
        #expect(state.value.freedResets == 1)
        // Already at the hour: a yielding pass changes nothing and logs nothing.
        #expect(state.feed(observation(freed: 5 * Self.mebibyte)).isEmpty)
        #expect(state.value.freedResets == 1)
    }

    // MARK: - skippedUnchanged is neutral (1038)

}
