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

}
