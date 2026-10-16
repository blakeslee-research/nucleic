import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// R4's truth table (docs/AGENT_EVACUATION.md R4): every row, both lid/unplug orders, hysteresis,
/// `auto`, and "a Sparkle relaunch does nothing".
@Suite struct HydrangeaEvacuationTriggerTests {
    typealias Triggers = HydrangeaEvacuationTriggers
    typealias Row = HydrangeaEvacuationTriggerRow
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

    @Test(arguments: [
        ("shutdown", Row.shutdownAnnounced, HydrangeaDepartureReason.shutdown),
        ("restart", Row.restartAnnounced, HydrangeaDepartureReason.restart),
        ("logout", Row.logoutAnnounced, HydrangeaDepartureReason.logout),
        ("terminate", Row.terminateAnnounced, HydrangeaDepartureReason.terminate),
    ])
    func anAnnouncedTransitionIsImminentWithTheOSDeadline(
        kind: String, row: Row, reason: HydrangeaDepartureReason
    ) {
        let deadline = Self.now.addingTimeInterval(20)
        let condition = HydrangeaHostCondition(
            power: .ac, batteryPercent: 100, lid: .open,
            pendingTransition: .init(kind: .init(rawValue: kind), deadline: deadline))
        let result = evaluate(condition).decision
        #expect(result.level == .imminent)
        #expect(result.action == .evacuate(.imminent))
        #expect(result.fired == [row])
        #expect(result.reason == reason)
        #expect(result.deadline == deadline)
        #expect(result.deadlineIsHard)
        #expect(!result.bridge)
    }

    @Test func lidClosedOnBatteryIsImminentUnderTheBridge() {
        let result = evaluate(Self.battery(60, lid: .closed)).decision
        #expect(result.action == .evacuate(.imminent))
        #expect(result.fired == [.lidClosedOnBattery])
        #expect(result.bridge)
        #expect(result.reason == .sleep)
        // The deadline is the bridge's budget (R10), and it is the host's own, hard.
        #expect(result.deadline == Self.now.addingTimeInterval(90))
        #expect(result.deadlineIsHard)
    }

    @Test func aClosedLidOnACPowerIsNothing() {
        let result = evaluate(HydrangeaHostCondition(power: .ac, batteryPercent: 80, lid: .closed))
            .decision
        #expect(result.level == .none)
        #expect(result.action == .none)
        #expect(result.entries.isEmpty)
    }

    @Test(arguments: ["keepWorking", "pause"])
    func theLidSettingTurnsTheRowOff(setting: String) {
        var policy = Self.auto
        policy.lidCloseOnBattery = .init(rawValue: setting)
        let result = evaluate(Self.battery(60, lid: .closed), policy: policy).decision
        // Only the lid row is switched off; AC being lost is still an advisory.
        #expect(result.action == .prepare)
        #expect(result.fired.isEmpty)
        #expect(result.entries.first?.row == .lidClosedOnBattery)
        #expect(result.entries.first?.state == .suppressed)
        #expect(result.explanation.contains(setting))
    }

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

    @Test func batteryLowIsSoon() {
        let low = evaluate(Self.battery(20)).decision
        #expect(low.level == .soon)
        #expect(low.action == .evacuate(.soon))
        #expect(low.fired == [.batteryLow])
        #expect(evaluate(Self.battery(21)).decision.fired.isEmpty)
        // Low and critical together fire together; the stronger drives the action.
        let both = evaluate(Self.battery(8)).decision
        #expect(Set(both.fired) == [.batteryLow, .batteryCritical])
        #expect(both.action == .evacuate(.imminent))
    }

    @Test func upsPowerIsImminent() {
        let result = evaluate(HydrangeaHostCondition(power: .ups, batteryPercent: 90, lid: .none))
            .decision
        #expect(result.fired == [.upsPower])
        #expect(result.action == .evacuate(.imminent))
        #expect(result.reason == .ups)
    }

    @Test func thermalCriticalIsSoonAndSeriousIsAdvisory() {
        let critical = evaluate(HydrangeaHostCondition(power: .ac, lid: .open, thermal: .critical))
            .decision
        #expect(critical.fired == [.thermalCritical])
        #expect(critical.action == .evacuate(.soon))
        #expect(critical.reason == .thermal)

        let serious = evaluate(HydrangeaHostCondition(power: .ac, lid: .open, thermal: .serious))
            .decision
        #expect(serious.level == .advisory)
        #expect(serious.action == .prepare)
        #expect(serious.fired.isEmpty)
    }

    @Test func aSleepAnnouncementIsATriggerOnlyWithIdleSleepTrigger() {
        let sleep = HydrangeaHostCondition(
            power: .ac, batteryPercent: 90, lid: .open,
            pendingTransition: .init(kind: .sleep, deadline: Self.now.addingTimeInterval(30)))
        let off = evaluate(sleep).decision
        #expect(off.action == .none)
        #expect(off.entries.map(\.state) == [.suppressed])

        var policy = Self.auto
        policy.idleSleepTrigger = true
        let on = evaluate(sleep, policy: policy).decision
        #expect(on.fired == [.sleepAnnounced])
        #expect(on.action == .evacuate(.imminent))
        #expect(on.bridge)
    }

    @Test func advisoryRowsPrepareAndNeverMove() {
        let conditions: [HydrangeaHostCondition] = [
            Self.battery(60),  // AC lost with the battery above the thresholds
            HydrangeaHostCondition(power: .ac, lid: .open, lowPowerMode: true),
            HydrangeaHostCondition(power: .ac, lid: .open, networkExpensive: true),
            HydrangeaHostCondition(power: .ac, lid: .open, networkConstrained: true),
            HydrangeaHostCondition(power: .ac, lid: .open, diskCriticallyLow: true),
        ]
        for condition in conditions {
            let result = evaluate(condition)
            #expect(result.decision.level == .advisory, "\(condition)")
            #expect(result.decision.action == .prepare)
            #expect(result.decision.fired.isEmpty)
            #expect(result.state.latched.isEmpty)
        }
    }

    @Test func aSparkleRelaunchAndAQuietHostDoNothing() {
        // An app update is a relaunch: the host announces nothing, and its condition is the
        // unchanged one. Neither a first reading nor any number of identical ones is a trigger.
        let quiet = HydrangeaHostCondition(power: .ac, batteryPercent: 100, lid: .open)
        var state = HydrangeaEvacuationTriggerState()
        for _ in 0..<5 {
            let result = evaluate(quiet, from: state)
            #expect(result.decision.level == .none)
            #expect(result.decision.action == .none)
            #expect(result.decision.explanation == "No trigger row matches.")
            state = result.state
        }
        #expect(evaluate(.unknown).decision.action == .none)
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

    @Test func unplugThenLidFiresOnceWhenTheLidCloses() {
        var state = HydrangeaEvacuationTriggerState()
        let unplugged = evaluate(Self.battery(70, lid: .open), from: state)
        #expect(unplugged.decision.level == .advisory)
        #expect(unplugged.decision.action == .prepare)
        state = unplugged.state

        let closed = evaluate(Self.battery(70, lid: .closed), from: state)
        #expect(closed.decision.fired == [.lidClosedOnBattery])
        #expect(closed.decision.action == .evacuate(.imminent))
    }

    // MARK: Hysteresis

    @Test func aBatteryHoveringAtItsThresholdFiresOnce() {
        var state = HydrangeaEvacuationTriggerState()
        var fires = 0
        for percent in [22.0, 21, 20, 19, 20, 21, 20, 19, 24] {
            let result = evaluate(Self.battery(percent), from: state)
            fires += result.decision.fired.filter { $0 == .batteryLow }.count
            state = result.state
        }
        #expect(fires == 1)
        #expect(state.latched == [.batteryLow])
    }

    @Test func batteryLowReArmsFivePointsAboveItsThreshold() {
        var state = evaluate(Self.battery(19)).state
        state = evaluate(Self.battery(24), from: state).state
        #expect(state.latched == [.batteryLow])
        state = evaluate(Self.battery(25), from: state).state
        #expect(state.latched.isEmpty)
        #expect(evaluate(Self.battery(20), from: state).decision.fired == [.batteryLow])
    }

    @Test func aTriggerReArmsWhenACReturns() {
        var state = evaluate(Self.battery(15)).state
        state = evaluate(HydrangeaHostCondition(power: .ac, batteryPercent: 15, lid: .open), from: state)
            .state
        #expect(state.latched.isEmpty)
        // Unplugged again at the same level: a new episode.
        #expect(evaluate(Self.battery(15), from: state).decision.fired == [.batteryLow])
    }

    @Test func aTriggerReArmsWhenTheLidOpensAndThenFiresAgainIfStillLow() {
        var state = evaluate(Self.battery(15, lid: .closed)).state
        #expect(state.latched == [.batteryLow, .lidClosedOnBattery])
        // The lid stays closed: nothing re-arms, nothing fires.
        let held = evaluate(Self.battery(14, lid: .closed), from: state)
        #expect(held.decision.fired.isEmpty)
        state = held.state
        // The lid opens: both re-arm; the battery is still low, so it fires again.
        let opened = evaluate(Self.battery(14, lid: .open), from: state)
        #expect(opened.decision.fired == [.batteryLow])
        #expect(opened.state.latched == [.batteryLow])
    }

    @Test func criticalReArmsOnlyWellAboveBothThresholds() {
        var state = evaluate(Self.battery(9, minutes: 9)).state
        #expect(state.latched.contains(.batteryCritical))
        // 15 % but still only 12 minutes: not clear.
        state = evaluate(Self.battery(15, minutes: 12), from: state).state
        #expect(state.latched.contains(.batteryCritical))
        state = evaluate(Self.battery(16, minutes: 16), from: state).state
        #expect(!state.latched.contains(.batteryCritical))
    }

    @Test func aLidRowReArmsOnlyWhenItsConditionEnds() {
        var state = evaluate(Self.battery(60, lid: .closed)).state
        state = evaluate(Self.battery(60, lid: .open), from: state).state
        #expect(state.latched.isEmpty)
        #expect(evaluate(Self.battery(60, lid: .closed), from: state).decision.fired
            == [.lidClosedOnBattery])
    }

    @Test func aWithdrawnAnnouncementReArmsItsRow() {
        let announced = HydrangeaHostCondition(
            power: .ac, lid: .open,
            pendingTransition: .init(kind: .logout, deadline: Self.now.addingTimeInterval(30)))
        var state = evaluate(announced).state
        // A later reading of the same announcement (a new deadline) does not fire again.
        var later = announced
        later.pendingTransition = .init(kind: .logout, deadline: Self.now.addingTimeInterval(25))
        let again = evaluate(later, from: state)
        #expect(again.decision.fired.isEmpty)
        state = again.state
        // Cancelled, then announced again: a new episode.
        state = evaluate(HydrangeaHostCondition(power: .ac, lid: .open), from: state).state
        #expect(state.latched.isEmpty)
        #expect(evaluate(announced, from: state).decision.fired == [.logoutAnnounced])
    }

    @Test func aCancelledRunDoesNotFireAgainUntilTheConditionChanges() {
        // The caller drops the action (the user cancelled): the table keeps the row latched, so an
        // unchanged condition never asks again.
        var state = evaluate(Self.battery(12)).state
        for _ in 0..<3 {
            let result = evaluate(Self.battery(12), from: state)
            #expect(result.decision.action == .none)
            state = result.state
        }
    }

    @Test func aMoreUrgentRowEscalatesPastAnEarlierOne() {
        var state = evaluate(Self.battery(19)).state
        let escalated = evaluate(Self.battery(9), from: state)
        #expect(escalated.decision.fired == [.batteryCritical])
        #expect(escalated.decision.action == .evacuate(.imminent))
        #expect(escalated.decision.level == .imminent)
        state = escalated.state
        #expect(state.latched == [.batteryLow, .batteryCritical])
    }

    // MARK: auto and the number of sessions

    @Test func withAutoOffTheTableExplainsAndNothingFires() {
        let off = evaluate(Self.battery(12), policy: HydrangeaEvacuationPolicy())
        #expect(off.decision.action == .none)
        #expect(off.decision.fired.isEmpty)
        #expect(off.decision.level == .soon)
        #expect(off.state.latched.isEmpty)
        #expect(off.decision.entries.first?.detail.contains("auto is off") == true)
        // Turning auto on while the battery is already low fires at once.
        #expect(evaluate(Self.battery(12), from: off.state).decision.action == .evacuate(.soon))
    }

    @Test func aHostWithNoSessionsRecordsTheTriggerAndStartsNothing() {
        let none = evaluate(Self.battery(12), owned: 0)
        #expect(none.decision.fired == [.batteryLow])
        #expect(none.decision.action == .none)
        #expect(none.decision.explanation.contains("owns no sessions"))
        #expect(none.state.latched == [.batteryLow])
    }

    // MARK: The explanation

    @Test func theExplanationNamesTheRowTheThresholdAndTheHysteresis() {
        let first = evaluate(Self.battery(19))
        #expect(first.decision.explanation.hasPrefix("Evacuate (soon): batteryLow"))
        #expect(first.decision.explanation.contains("battery 19 % <= 20 %"))
        let held = evaluate(Self.battery(22), from: first.state).decision
        #expect(held.entries.first?.state == .held)
        #expect(held.entries.first?.detail.contains("re-arms at 25 %") == true)
        #expect(held.explanation.hasPrefix("Standing, nothing new to do"))
    }

    @Test func thresholdsAreSettings() {
        var policy = Self.auto
        policy.batteryLowPercent = 30
        policy.batteryCriticalPercent = 5
        #expect(evaluate(Self.battery(30), policy: policy).decision.fired == [.batteryLow])
        #expect(evaluate(Self.battery(9), policy: policy).decision.fired == [.batteryLow])
        #expect(evaluate(Self.battery(5), policy: policy).decision.fired.contains(.batteryCritical))
    }

    // MARK: The policy

    @Test func theDefaultPolicyIsOffAndEncodesToNothing() throws {
        let policy = HydrangeaEvacuationPolicy()
        #expect(!policy.auto)
        #expect(policy.batteryLowPercent == 20)
        #expect(policy.batteryCriticalPercent == 10)
        #expect(policy.lidCloseOnBattery == .evacuateThenSleep)
        #expect(policy.bridgeSeconds == 90)
        #expect(!policy.idleSleepTrigger)
        #expect(String(decoding: try JSONEncoder().encode(policy), as: UTF8.self) == "{}")
        #expect(try JSONDecoder().decode(HydrangeaEvacuationPolicy.self, from: Data("{}".utf8)) == policy)
    }

    @Test func aChangedPolicyRoundTripsAndOnlyItsChangesAreWritten() throws {
        var policy = HydrangeaEvacuationPolicy(auto: true)
        policy.bridgeSeconds = 45
        policy.lidCloseOnBattery = .pause
        let data = try JSONEncoder().encode(policy)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["auto", "bridgeSeconds", "lidCloseOnBattery"])
        #expect(try JSONDecoder().decode(HydrangeaEvacuationPolicy.self, from: data) == policy)
    }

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
