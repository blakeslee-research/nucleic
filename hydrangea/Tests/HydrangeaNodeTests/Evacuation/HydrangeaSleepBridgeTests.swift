import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// The R10 bridge (docs/AGENT_EVACUATION.md R10, R19.2): it holds the assertion for the budget,
/// ends on a thermal or critical-battery abort, and releases on completion. Every timer is the
/// node's clock, so a drill runs this code on virtual time; the lease is simulated and nothing
/// here can reach `pmset`.
@Suite struct HydrangeaSleepBridgeTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let id = HydrangeaEvacuationID(rawValue: "evac-bridge")

    private final class Aborts: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [HydrangeaSleepBridgeReport.Outcome] = []
        func note(_ outcome: HydrangeaSleepBridgeReport.Outcome) { lock.withLock { seen.append(outcome) } }
        var all: [HydrangeaSleepBridgeReport.Outcome] { lock.withLock { seen } }
    }

    private func bridge(
        _ port: HydrangeaSimulatedPowerAssertion, clock: HydrangeaDrillVirtualClock,
        aborts: Aborts, policy: HydrangeaEvacuationPolicy = HydrangeaEvacuationPolicy(auto: true)
    ) -> HydrangeaSleepBridge {
        HydrangeaSleepBridge(
            port: port, clock: clock.nodeClock, policy: policy, simulated: true,
            evacuationID: Self.id, onAbort: { aborts.note($0) })
    }

    private static func lidClosed(
        thermal: HydrangeaThermalState = .nominal, percent: Double = 60, minutes: Double? = nil
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(
            power: .battery, batteryPercent: percent, minutesRemaining: minutes, lid: .closed,
            thermal: thermal)
    }

    @Test func itTakesTheAssertionAndReleasesItWhenTheRunEnds() {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        let aborts = Aborts()
        let bridge = bridge(port, clock: clock, aborts: aborts)
        bridge.begin(condition: Self.lidClosed())
        #expect(port.isHeld && bridge.isHeld)
        clock.advance(by: .seconds(30))
        let report = bridge.end()
        #expect(report?.outcome == .completed)
        #expect(report?.takenAt == Self.start)
        #expect(report?.releasedAt == Self.start.addingTimeInterval(30))
        #expect(report?.simulated == true)
        #expect(report?.budgetSeconds == 90)
        #expect(!port.isHeld)
        #expect(port.takeCount == 1 && port.releaseCount == 1)
        #expect(aborts.all.isEmpty)
        // Ending twice changes nothing, and the budget timer is gone.
        #expect(bridge.end() == report)
        #expect(port.releaseCount == 1)
        #expect(clock.pendingSleepers == 0)
    }

    /// The budget timer wakes on another thread when the virtual clock passes it.
    private func wait(until done: () -> Bool) async {
        var spins = 0
        while !done(), spins < 1_000_000 {
            await Task.yield()
            spins += 1
        }
    }

    @Test func theBudgetIsNeverExtended() async {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        let aborts = Aborts()
        var policy = HydrangeaEvacuationPolicy(auto: true)
        policy.bridgeSeconds = 90
        let bridge = bridge(port, clock: clock, aborts: aborts, policy: policy)
        bridge.begin(condition: Self.lidClosed())
        await wait { clock.pendingSleepers == 1 }
        clock.advance(by: .seconds(89))
        #expect(port.isHeld)
        // A new reading changes nothing about the budget.
        bridge.observe(Self.lidClosed(percent: 55))
        clock.advance(by: .seconds(1))
        await wait { !port.isHeld }
        #expect(!port.isHeld)
        let report = bridge.finished
        #expect(report?.outcome == .expired)
        #expect(report?.releasedAt == Self.start.addingTimeInterval(90))
        #expect(aborts.all == [.expired])
        // The run ending afterwards reports the expiry, not completion.
        #expect(bridge.end()?.outcome == .expired)
        #expect(port.releaseCount == 1)
    }

    @Test func theBudgetIsASetting() async {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        var policy = HydrangeaEvacuationPolicy(auto: true)
        policy.bridgeSeconds = 20
        let bridge = bridge(port, clock: clock, aborts: Aborts(), policy: policy)
        bridge.begin(condition: Self.lidClosed())
        await wait { clock.pendingSleepers == 1 }
        clock.advance(by: .seconds(20))
        await wait { bridge.finished != nil }
        #expect(bridge.finished?.outcome == .expired)
        #expect(bridge.finished?.budgetSeconds == 20)
    }

    @Test(arguments: [HydrangeaThermalState.serious, .critical])
    func aThermalRiseAbortsTheBridgeAtOnce(thermal: HydrangeaThermalState) {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        let aborts = Aborts()
        let bridge = bridge(port, clock: clock, aborts: aborts)
        bridge.begin(condition: Self.lidClosed())
        bridge.observe(Self.lidClosed(thermal: .fair))
        #expect(port.isHeld)
        bridge.observe(Self.lidClosed(thermal: thermal))
        #expect(!port.isHeld)
        #expect(bridge.finished?.outcome == .thermal)
        #expect(aborts.all == [.thermal])
        // Further readings and a second abort do nothing.
        bridge.observe(Self.lidClosed(thermal: .critical))
        #expect(aborts.all == [.thermal])
        #expect(port.releaseCount == 1)
    }

    @Test func aCriticalBatteryAbortsTheBridgeByPercentOrMinutes() {
        for condition in [Self.lidClosed(percent: 10), Self.lidClosed(percent: 40, minutes: 10)] {
            let clock = HydrangeaDrillVirtualClock(start: Self.start)
            let port = HydrangeaSimulatedPowerAssertion()
            let aborts = Aborts()
            let bridge = bridge(port, clock: clock, aborts: aborts)
            bridge.begin(condition: Self.lidClosed())
            bridge.observe(condition)
            #expect(bridge.finished?.outcome == .batteryCritical)
            #expect(!port.isHeld)
            #expect(aborts.all == [.batteryCritical])
        }
    }

    @Test func aConditionThatAlreadyCallsForAnAbortTakesNothing() {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        let aborts = Aborts()
        let bridge = bridge(port, clock: clock, aborts: aborts)
        bridge.begin(condition: Self.lidClosed(thermal: .serious))
        #expect(port.takeCount == 0)
        #expect(bridge.finished?.outcome == .thermal)
        #expect(aborts.all == [.thermal])
        #expect(clock.pendingSleepers == 0)
    }

    @Test func aRefusedAssertionIsReportedAndTheRunGoesOnBestEffort() {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion(refuse: true)
        let aborts = Aborts()
        let bridge = bridge(port, clock: clock, aborts: aborts)
        bridge.begin(condition: Self.lidClosed())
        #expect(bridge.finished?.outcome == .unavailable)
        // Nothing to hold, nothing to stop: no abort is raised.
        #expect(aborts.all.isEmpty)
        #expect(!bridge.isHeld)
        #expect(clock.pendingSleepers == 0)
    }

    @Test func theBudgetTimerReadsTheNodeClockNotWallTime() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let port = HydrangeaSimulatedPowerAssertion()
        let bridge = bridge(port, clock: clock, aborts: Aborts())
        bridge.begin(condition: Self.lidClosed())
        while clock.pendingSleepers == 0 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(port.isHeld)
        clock.advance(by: .seconds(90))
        await wait { !port.isHeld }
        #expect(!port.isHeld)
    }

    /// I2: a drill never changes the machine's power settings. The bridge only ever talks to its
    /// port, and the code that holds the real assertion never runs `pmset`.
    @Test func noBridgeCodeEverRunsPmset() throws {
        let hydrangea = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let directories = [
            hydrangea.appendingPathComponent("Sources/HydrangeaNode/Evacuation"),
            hydrangea.appendingPathComponent("Sources/HydrangeaHostSensing"),
        ]
        var scanned = 0
        for directory in directories {
            let files = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for file in files where file.pathExtension == "swift" {
                scanned += 1
                let code = try String(contentsOf: file, encoding: .utf8)
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                #expect(!code.contains("pmset"), "\(file.lastPathComponent) mentions pmset in code")
                #expect(!code.contains("Process()"), "\(file.lastPathComponent) spawns a process")
            }
        }
        #expect(scanned > 5)
    }
}
