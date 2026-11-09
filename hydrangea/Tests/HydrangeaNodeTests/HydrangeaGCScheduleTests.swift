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

    /// An injected clock for the due check, so the tests move time instead of waiting for it.
    private final class InjectedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) { current = start }
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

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

    @Test("A project with no history is due on the hourly interval")
    func unknownProjectUsesTheBaseInterval() {
        let state = Fixture(project)
        #expect(state.interval == Self.hour)
        #expect(HydrangeaGCProjectSchedule().intervalSeconds == HydrangeaNode.garbageCollectionInterval)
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

    @Test("A yielding pass in the middle of a streak restarts it")
    func aYieldingPassRestartsTheStreak() {
        let state = Fixture(project)
        state.feed(observation(freed: 0), passes: 2)
        state.feed(observation(freed: 2 * Self.mebibyte))
        // Two more low-yield passes are only two of the new streak.
        #expect(state.feed(observation(freed: 0), passes: 2).isEmpty)
        #expect(state.interval == Self.hour)
    }

    @Test("Manifest growth over 10% resets to the hour; growth up to 10% does not")
    func growthResetsTheInterval() {
        let state = Fixture(project)
        state.feed(observation(manifests: 1_000), passes: 3)
        #expect(state.interval == 2 * Self.hour)

        // +5%: still the same project, still low yield.
        #expect(state.feed(observation(manifests: 1_050)).isEmpty)
        #expect(state.interval == 2 * Self.hour)
        // 1,050 -> 1,166 is +11.0%.
        let reset = state.feed(observation(manifests: 1_166))
        #expect(reset == [.init(intervalSeconds: Self.hour, reason: .resetGrowth)])
        #expect(state.interval == Self.hour)
        #expect(state.value.growthResets == 1)
    }

    @Test("Growth is judged against the last pass that counted, and a pass without a count leaves it")
    func growthUsesTheLastCountedPass() {
        let state = Fixture(project)
        state.feed(observation(manifests: 1_000), passes: 3)
        // A pass that listed nothing (no count) neither resets nor forgets the baseline.
        #expect(state.feed(observation(manifests: nil)).isEmpty)
        #expect(state.interval == 2 * Self.hour)
        #expect(state.feed(observation(manifests: 1_200)).map(\.reason) == [.resetGrowth])
    }

    @Test("A heavy low-yield pass counts double: two of them back off, one plus a light one too")
    func aHeavyPeakBacksOffFaster() {
        let state = Fixture(project)
        let heavy = observation(freed: 22_000, peak: 513 * Self.mebibyte)
        #expect(state.feed(heavy).isEmpty)
        #expect(state.feed(heavy).map(\.reason) == [.lowYield])
        #expect(state.interval == 2 * Self.hour)
        #expect(state.value.heavyLowYieldPasses == 2)

        let mixed = Fixture(project)
        #expect(mixed.feed(heavy).isEmpty)
        #expect(mixed.feed(observation(freed: 0)).map(\.reason) == [.lowYield])

        // Exactly 512 MiB is not heavy, and a heavy pass that yielded is not low-yield at all.
        let edge = Fixture(project)
        edge.feed(observation(peak: 512 * Self.mebibyte), passes: 2)
        #expect(edge.interval == Self.hour)
        #expect(edge.value.heavyLowYieldPasses == 0)
        edge.feed(observation(freed: 3 * Self.mebibyte, peak: 900 * Self.mebibyte))
        #expect(edge.value.heavyLowYieldPasses == 0)
    }

    @Test("A missing footprint reading is a light pass")
    func noFootprintIsNotHeavy() {
        let state = Fixture(project)
        #expect(state.feed(observation(peak: nil), passes: 2).isEmpty)
        #expect(state.value.heavyLowYieldPasses == 0)
        #expect(state.interval == Self.hour)
    }

    @Test("A project with no key waits six hours, with one notice")
    func keyMissingBacksOffToSixHoursOnce() {
        let state = Fixture(project)
        let first = state.feed(observation(.skippedKeyMissing, manifests: nil, peak: nil))
        #expect(first == [.init(intervalSeconds: 6 * Self.hour, reason: .keyMissing)])
        #expect(first.first?.line(project: project)
            == "gc schedule: project=39E59D6F interval=360 min reason=key-missing")
        #expect(state.interval == 6 * Self.hour)
        // Every later pass finds the key missing again: no further notice.
        #expect(state.feed(observation(.skippedKeyMissing, manifests: nil, peak: nil), passes: 5).isEmpty)
        #expect(state.interval == 6 * Self.hour)
        #expect(state.value.keyMissingBackoffs == 1)

        // The key is back and a pass runs: the hour returns, once.
        let back = state.feed(observation(freed: 0))
        #expect(back == [.init(intervalSeconds: Self.hour, reason: .resetKey)])
        #expect(state.interval == Self.hour)
        #expect(state.value.keyReturnedResets == 1)
    }

    @Test("A project already backed off past six hours keeps its longer interval when its key goes")
    func keyMissingNeverShortensAnInterval() {
        let state = Fixture(project)
        state.feed(observation(freed: 0), passes: 9)
        #expect(state.interval == 8 * Self.hour)
        #expect(state.feed(observation(.skippedKeyMissing, manifests: nil)).isEmpty)
        #expect(state.interval == 8 * Self.hour)
    }

    @Test("Busy skips and refusals neither count as low yield nor move the interval")
    func nonRunningOutcomesAreIgnored() {
        let state = Fixture(project)
        state.feed(observation(freed: 0), passes: 2)
        for outcome: HydrangeaGCOutcome in [
            .skippedBusy, .blockedStoreUnreadable, .blockedHeadsUnreadable,
        ] {
            #expect(state.feed(observation(outcome, manifests: nil, peak: nil), passes: 4).isEmpty)
        }
        #expect(state.interval == Self.hour)
        // The streak is intact: one more low-yield pass is the third.
        #expect(state.feed(observation(freed: 0)).map(\.reason) == [.lowYield])
    }

    @Test("A report-only pass is judged on what it found eligible")
    func reportOnlyPassesCount() {
        let state = Fixture(project)
        #expect(state.feed(observation(.reportOnly, freed: 0), passes: 3).map(\.reason) == [.lowYield])
        #expect(state.feed(observation(.reportOnly, freed: 2 * Self.mebibyte)).map(\.reason) == [.resetFreed])
    }

    @Test("The due check follows the project's interval on an injected clock; a busy backoff takes over")
    func dueCheckFollowsTheAdaptiveInterval() {
        let clock = InjectedClock(Date(timeIntervalSince1970: 1_800_000_000))
        let state = Fixture(project)
        func isDue(lastAttempt: Date) -> Bool {
            clock.now.timeIntervalSince(lastAttempt) >= state.value.retryDelay(for: project)
        }

        let attempt = clock.now
        state.feed(observation(freed: 0), passes: 3)
        clock.advance(by: 2 * Self.hour - 1)
        #expect(isDue(lastAttempt: attempt) == false)
        clock.advance(by: 1)
        #expect(isDue(lastAttempt: attempt))

        // Busy skips run the minute-scale backoff whatever the interval, and clear back to it.
        state.value.busySkipsByProject[project] = 1
        #expect(state.value.retryDelay(for: project) == HydrangeaNode.garbageCollectionRetryDelay(busySkips: 1))
        #expect(isDue(lastAttempt: attempt))
        state.value.busySkipsByProject[project] = nil
        #expect(state.value.retryDelay(for: project) == 2 * Self.hour)

        // Growth restores the hour, so the same attempt is due an hour after it, not two.
        state.feed(observation(manifests: 5_000))
        #expect(state.value.retryDelay(for: project) == Self.hour)
        let next = clock.now
        clock.advance(by: Self.hour)
        #expect(isDue(lastAttempt: next))
    }

    @Test("Schedules are per project")
    func projectsBackOffIndependently() {
        let state = Fixture(project)
        let other = UUID()
        state.feed(observation(freed: 0), passes: 3)
        #expect(state.value.retryDelay(for: project) == 2 * Self.hour)
        #expect(state.value.retryDelay(for: other) == Self.hour)
        #expect(state.value.observeSchedule(project: other, observation(freed: 0)) == nil)
    }

    @Test("The change line is `gc schedule: project=<8> interval=<n> min reason=<…>`")
    func changeLineFormat() {
        #expect(HydrangeaGCProjectSchedule.Change(intervalSeconds: 7_200, reason: .lowYield)
            .line(project: project) == "gc schedule: project=39E59D6F interval=120 min reason=low-yield")
        #expect(HydrangeaGCProjectSchedule.Change(intervalSeconds: 3_600, reason: .resetFreed)
            .line(project: project) == "gc schedule: project=39E59D6F interval=60 min reason=reset:freed")
        #expect(HydrangeaGCProjectSchedule.Change(intervalSeconds: 3_600, reason: .resetGrowth)
            .line(project: project) == "gc schedule: project=39E59D6F interval=60 min reason=reset:growth")
        #expect(HydrangeaGCProjectSchedule.Change(intervalSeconds: 86_400, reason: .lowYield)
            .line(project: project) == "gc schedule: project=39E59D6F interval=1440 min reason=low-yield")
    }

    // MARK: - skippedUnchanged is neutral (1038)

    @Test("An unchanged skip is neither a low-yield pass nor a reset: the interval does not move")
    func unchangedSkipsLeaveTheScheduleAlone() {
        let state = Fixture(project)
        // Two low-yield passes: one short of a backoff.
        #expect(state.feed(observation(freed: 0), passes: 2).isEmpty)

        // Any number of unchanged skips neither completes the streak...
        #expect(state.feed(observation(.skippedUnchanged, manifests: nil, peak: nil), passes: 10).isEmpty)
        #expect(state.interval == Self.hour)
        #expect(state.value.scheduleByProject[project]?.lowYieldScore == 2)
        #expect(state.value.lowYieldBackoffs == 0)

        // ...nor clears it: the next real low-yield pass is the third and backs off.
        #expect(state.feed(observation(freed: 0)).map(\.reason) == [.lowYield])
        #expect(state.interval == 2 * Self.hour)

        // Backed off, skips leave the widened interval where it is and log nothing.
        #expect(state.feed(observation(.skippedUnchanged, manifests: nil, peak: nil), passes: 5).isEmpty)
        #expect(state.interval == 2 * Self.hour)
        #expect(state.value.freedResets == 0 && state.value.growthResets == 0)
    }

    @Test("Unchanged skips are counted in gcUnchangedSkips and nowhere else")
    func unchangedSkipsAreCounted() {
        let state = Fixture(project)
        #expect(state.value.gcUnchangedSkips == 0)
        state.feed(observation(.skippedUnchanged, manifests: nil, peak: nil), passes: 4)
        #expect(state.value.gcUnchangedSkips == 4)
        // A project that only ever skipped has no schedule record to widen or reset.
        #expect(state.value.scheduleByProject[project] == nil)
        #expect(state.value.heavyLowYieldPasses == 0 && state.value.keyMissingBackoffs == 0)

        // Real passes do not count as skips.
        state.feed(observation(freed: 0))
        #expect(state.value.gcUnchangedSkips == 4)
    }

    @Test("An unchanged skip does not stand in for a missing-key return or a growth reset")
    func unchangedSkipsDoNotSpendTheKeyOrGrowthEvidence() {
        let state = Fixture(project)
        #expect(state.feed(observation(.skippedKeyMissing, manifests: nil)).map(\.reason) == [.keyMissing])
        #expect(state.feed(observation(.skippedUnchanged, manifests: nil, peak: nil)).isEmpty)
        #expect(state.interval == 6 * Self.hour)
        // The key is still owed its return notice by the first pass that actually runs.
        #expect(state.feed(observation(freed: 0)).map(\.reason) == [.resetKey])
        #expect(state.interval == Self.hour)
    }
}
