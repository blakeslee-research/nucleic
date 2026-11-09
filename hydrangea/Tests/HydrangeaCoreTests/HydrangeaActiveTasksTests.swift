import Foundation
import Testing

@testable import HydrangeaCore

/// The launch-window rule of `HydrangeaActiveTasks` (1036 launch soak): the periodic
/// `durability-pass` holds the window busy for the first five minutes after launch only.
@Suite("Hydrangea active tasks launch window")
struct HydrangeaActiveTasksTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Date
        init(_ date: Date) { stored = date }
        var now: Date {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private let launch = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func theDurabilityPassIsNotAPermanentLaunchWindowPrefix() {
        #expect(!HydrangeaActiveTasks.launchWindowPrefixes.contains("durability-pass"))
        #expect(HydrangeaActiveTasks.launchPassPrefix == "durability-pass")
        #expect(HydrangeaActiveTasks.launchPassWindow == 300)
    }

    @Test func aPassHoldsTheWindowForTheFirstFiveMinutesOnly() {
        let clock = Clock(launch)
        let tasks = HydrangeaActiveTasks(clock: { clock.now })
        #expect(tasks.isLaunchWindowQuiet)
        let pass = tasks.begin("durability-pass")
        for offset in [0.0, 27, 299.9] {
            clock.now = launch.addingTimeInterval(offset)
            #expect(tasks.isWithinLaunchPassWindow)
            #expect(!tasks.isLaunchWindowQuiet, "T+\(offset) s")
        }
        for offset in [300.0, 301, 7200] {
            clock.now = launch.addingTimeInterval(offset)
            #expect(!tasks.isWithinLaunchPassWindow)
            #expect(tasks.isLaunchWindowQuiet, "T+\(offset) s")
        }
        tasks.end(pass)
    }

    @Test func aPassRegisteredAfterTheMarkNeverHoldsTheWindow() {
        let clock = Clock(launch)
        let tasks = HydrangeaActiveTasks(clock: { clock.now })
        clock.now = launch.addingTimeInterval(HydrangeaActiveTasks.launchPassWindow + 1)
        let pass = tasks.begin("durability-pass")
        #expect(tasks.isLaunchWindowQuiet)
        tasks.end(pass)
    }

    @Test func theBusySummaryNamesOnlyTheTasksHoldingTheWindow() {
        let clock = Clock(launch)
        let tasks = HydrangeaActiveTasks(clock: { clock.now })
        #expect(tasks.launchWindowBusySummary == "none")
        let hydration = tasks.begin("hydration chats=17")
        let walk = tasks.begin("usage-walk project=39E59D6F")
        #expect(tasks.launchWindowBusySummary == "none")
        let pass = tasks.begin("durability-pass")
        let gc = tasks.begin("durability-gc")
        #expect(tasks.launchWindowBusyNames == ["durability-pass", "durability-gc"])
        #expect(tasks.launchWindowBusySummary == "durability-pass, durability-gc")
        clock.now = launch.addingTimeInterval(600)
        #expect(tasks.launchWindowBusySummary == "durability-gc")
        for token in [hydration, walk, pass, gc] { tasks.end(token) }
        #expect(tasks.isLaunchWindowQuiet)
    }
}
