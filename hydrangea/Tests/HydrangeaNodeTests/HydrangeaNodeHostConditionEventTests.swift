import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode

/// The node's `.hostConditionChanged` event (docs/AGENT_EVACUATION.md R2; B1 plan N1) and the
/// run-time failure-domain setting.
@Suite struct HydrangeaNodeHostConditionEventTests {
    private static func battery(
        _ percent: Double, lid: HydrangeaLidState = .open,
        transition: HydrangeaHostTransition? = nil, minutes: Double? = nil
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(
            power: .battery, batteryPercent: percent, minutesRemaining: minutes, lid: lid,
            pendingTransition: transition)
    }

    private static let card = RunnerPresence(
        hostName: "Laptop", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
        activeSessionCount: 0, maxConcurrent: nil, backends: [], projects: [],
        canCreateProjects: true, updatedAt: Date(timeIntervalSince1970: 0))

    private func makeNode(
        source: HydrangeaPushedHostConditionSource
    ) -> (HydrangeaNode, NodeTestClockProbe, NodeTestCastMigrationPort) {
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort()
        let runtime = NodeTestRuntime(
            timeoutClock: clock, castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(card: Self.card), hostConditions: source)
        let node = runtime.makeNode(enabled: [])
        runtime.ownerDeviceIDProvider.install("self-device")
        return (node, clock, port)
    }

    private func nextCondition(
        _ events: inout AsyncStream<HydrangeaNode.Event>.AsyncIterator
    ) async -> HydrangeaHostCondition? {
        while let event = await events.next() {
            if case .hostConditionChanged(let condition) = event { return condition }
        }
        return nil
    }

    @Test func onlyChangesAReaderActsOnAreEmitted() async {
        let source = HydrangeaPushedHostConditionSource(Self.battery(40))
        let (node, _, _) = makeNode(source: source)
        var events = node.events.makeAsyncIterator()
        await node.startHostConditionSubscription()

        // The first reading is always news.
        #expect(await nextCondition(&events)?.batteryPercent == 40)

        // A move inside the bucket, and the OS refining its estimate, are not news.
        source.update(Self.battery(35))
        source.update(Self.battery(35, minutes: 120))
        // The lid closing is. It is also the next event: nothing above was emitted.
        source.update(Self.battery(35, lid: .closed, minutes: 120))
        let lid = await nextCondition(&events)
        #expect(lid?.lid == .closed)
        #expect(lid?.batteryPercent == 35)

        // Falling into the next bucket is news.
        source.update(Self.battery(19, lid: .closed))
        #expect(await nextCondition(&events)?.batteryPercent == 19)

        // So is an announced sleep.
        let transition = HydrangeaHostTransition(
            kind: .sleep, deadline: Date(timeIntervalSince1970: 1_800_000_030))
        source.update(Self.battery(19, lid: .closed, transition: transition))
        #expect(await nextCondition(&events)?.pendingTransition == transition)

        // And a strain, which presence carries as `hostStrain`.
        var strained = Self.battery(19, lid: .closed, transition: transition)
        strained.lowPowerMode = true
        source.update(strained)
        #expect(await nextCondition(&events)?.lowPowerMode == true)

        await node.stopHostConditionSubscription()
    }

    @Test func thePowerSourceChangingIsNews() async {
        let source = HydrangeaPushedHostConditionSource(
            HydrangeaHostCondition(power: .battery, batteryPercent: 80))
        let (node, _, _) = makeNode(source: source)
        var events = node.events.makeAsyncIterator()
        await node.startHostConditionSubscription()
        #expect(await nextCondition(&events)?.power == .battery)
        source.update(HydrangeaHostCondition(power: .ac, batteryPercent: 80))
        #expect(await nextCondition(&events)?.power == .ac)
        await node.stopHostConditionSubscription()
    }

    @Test func theNodeExposesTheCurrentCondition() async {
        let source = HydrangeaPushedHostConditionSource(Self.battery(40))
        let (node, _, _) = makeNode(source: source)
        #expect(await node.hostCondition == nil)
        await node.startHostConditionSubscription()
        while await node.hostCondition == nil { await Task.yield() }
        #expect(await node.hostCondition?.batteryPercent == 40)
        await node.stopHostConditionSubscription()
    }

    @Test func theEventRoundTripsThroughCodable() throws {
        let event = HydrangeaNode.Event.hostConditionChanged(Self.battery(19))
        let data = try ProtocolJSON.encode(event)
        #expect(try ProtocolJSON.decode(HydrangeaNode.Event.self, from: data) == event)
    }

    @Test func settingTheFailureDomainRepublishesPresenceAfterTheDebounce() async {
        let source = HydrangeaPushedHostConditionSource(Self.battery(60))
        let (node, clock, port) = makeNode(source: source)
        await node.publishPresenceNow()
        #expect(await port.published().first?.failureDomain == nil)

        await node.setFailureDomain("  Office-SF ")
        await clock.waitUntilSleeping(1)
        await clock.releaseOne(duration: .seconds(2))
        while await port.published().count < 2 { await Task.yield() }
        #expect(await port.published()[1].failureDomain == "office-sf")

        // The same value again changes nothing, and nil clears it.
        await node.setFailureDomain("office-sf")
        #expect(await clock.snapshot().started == 1)
        await node.setFailureDomain(nil)
        // The count is cumulative: the first debounce was the first sleeper, this is the second.
        await clock.waitUntilSleeping(2)
        await clock.releaseOne(duration: .seconds(2))
        while await port.published().count < 3 { await Task.yield() }
        #expect(await port.published()[2].failureDomain == nil)
    }
}
