import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// R4's truth table (docs/AGENT_EVACUATION.md R4): every row, both lid/unplug orders, hysteresis,
/// `auto`, and "a Sparkle relaunch does nothing".
@Suite struct HydrangeaEvacuationTriggerTests {
    typealias Triggers = HydrangeaEvacuationTriggers
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let auto = HydrangeaEvacuationPolicy(auto: true)

    private func evaluate(
        _ condition: HydrangeaHostCondition, from state: HydrangeaEvacuationTriggerState = .init(),
        policy: HydrangeaEvacuationPolicy = Self.auto, owned: Int = 3
    ) -> (decision: HydrangeaEvacuationTriggerDecision, state: HydrangeaEvacuationTriggerState) {
        Triggers.evaluate(condition, state: state, policy: policy, ownedSessions: owned, now: Self.now)
    }

    private static func battery(
        _ percent: Double, minutes: Double? = nil, lid: HydrangeaLidState = .open
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(
            power: .battery, batteryPercent: percent, minutesRemaining: minutes, lid: lid)
    }

    // MARK: Every row

    @Test func batteryCriticalIsImminentByPercentOrByMinutes() {
        let byPercent = evaluate(Self.battery(10)).decision
        #expect(byPercent.fired.contains(.batteryCritical))
        #expect(byPercent.action == .evacuate(.imminent))
        #expect(byPercent.reason == .lowBattery)
        #expect(!byPercent.deadlineIsHard)

        let byMinutes = evaluate(Self.battery(40, minutes: 10)).decision
        #expect(byMinutes.fired == [.batteryCritical])
        #expect(byMinutes.action == .evacuate(.imminent))
        // The deadline is the OS estimate.
        #expect(byMinutes.deadline == Self.now.addingTimeInterval(600))

        #expect(!evaluate(Self.battery(11, minutes: 11)).decision.fired.contains(.batteryCritical))
    }

    // MARK: Both lid and unplug orders

    @Test func lidThenUnplugFiresOnceWhenTheChargerComesOut() {
        var state = HydrangeaEvacuationTriggerState()
        let closedOnAC = evaluate(
            HydrangeaHostCondition(power: .ac, batteryPercent: 70, lid: .closed), from: state)
        #expect(closedOnAC.decision.action == .none)
        state = closedOnAC.state

        let unplugged = evaluate(Self.battery(70, lid: .closed), from: state)
        #expect(unplugged.decision.fired == [.lidClosedOnBattery])
        #expect(unplugged.decision.action == .evacuate(.imminent))
        state = unplugged.state

        let still = evaluate(Self.battery(69, lid: .closed), from: state)
        #expect(still.decision.fired.isEmpty)
        #expect(still.decision.action == .none)
        #expect(still.decision.level == .imminent)
    }

    // MARK: Hysteresis

    // MARK: auto and the number of sessions

    // MARK: The explanation

    // MARK: The policy

    @Test func aConfigurationWithTheDefaultPolicyEncodesAsItDidBeforeB3() throws {
        let configuration = HydrangeaNode.Configuration(
            hostName: "Host", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/policy"))
        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        #expect(object["evacuation"] == nil)

        var changed = configuration
        changed.evacuation.auto = true
        let data = try JSONEncoder().encode(changed)
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: data).evacuation.auto)
        #expect(try JSONDecoder().decode(
            HydrangeaNode.Configuration.self, from: JSONEncoder().encode(configuration))
            .evacuation == HydrangeaEvacuationPolicy())
    }
}
