import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// The node consumes the host's condition and overlays presence (docs/AGENT_EVACUATION.md R2,
/// R8), and the drill wraps the real source (R19.2).
@Suite struct HydrangeaNodeHostConditionTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private static func battery(_ percent: Double) -> HydrangeaHostCondition {
        HydrangeaHostCondition(power: .battery, batteryPercent: percent, lid: .open)
    }

    private static let card = RunnerPresence(
        hostName: "Laptop", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
        activeSessionCount: 0, maxConcurrent: nil, backends: [], projects: [],
        canCreateProjects: true, updatedAt: Date(timeIntervalSince1970: 0))

    // MARK: The overlay

    @Test func theOverlayOverridesOnlyWhatTheDrillSets() {
        var overlay = HydrangeaDrillConditionOverlay()
        let real = HydrangeaHostCondition(
            power: .ac, batteryPercent: 80, lid: .open, thermal: .fair, observedAt: Self.start)
        #expect(overlay.apply(to: real, at: Self.start) == real)

        overlay.set(.power, .text("battery"))
        overlay.set(.lowPowerMode, .bool(true))
        overlay.ramp(.batteryPercent, from: 40, to: 10, starting: Self.start, over: 600)
        overlay.announce(.sleep, at: Self.start, deadline: Self.start + 30)
        let applied = overlay.apply(to: real, at: Self.start + 300)
        #expect(applied.power == .battery)
        #expect(applied.lowPowerMode)
        #expect(applied.batteryPercent == 25)
        // Derived from the falling ramp's slope (R19.2): 25 % at 3 % a minute.
        #expect(applied.minutesRemaining.map { abs($0 - 25 / 3) < 1e-9 } == true)
        #expect(applied.pendingTransition == HydrangeaHostTransition(
            kind: .sleep, deadline: Self.start + 30))
        // Everything else is the real value.
        #expect(applied.lid == .open)
        #expect(applied.thermal == .fair)
    }

    @Test func aValueOfTheWrongShapeIsIgnoredNotTrapped() {
        var overlay = HydrangeaDrillConditionOverlay()
        overlay.set(.power, .text("nuclear"))
        overlay.set(.batteryPercent, .number(140))
        overlay.set(.lid, .bool(true))
        let real = Self.battery(50)
        #expect(overlay.apply(to: real, at: Self.start) == real)
    }

    // MARK: The simulated source

    @Test func withNoDrillRunningTheRealStreamPassesThroughUntouched() async {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let controller = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), clock: clock.nodeClock)
        let real = HydrangeaPushedHostConditionSource(Self.battery(50))
        let simulated = HydrangeaSimulatedConditionSource(
            wrapping: real, controller: controller, clock: clock.nodeClock)
        var iterator = simulated.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.battery(50))
        real.update(Self.battery(49))
        #expect(await iterator.next() == Self.battery(49))
        #expect(await simulated.currentCondition() == Self.battery(49))
        #expect(simulated.drillMarker == nil)
    }

    @Test func aDrillOverlaysTheRealSourceAndStoppingRestoresIt() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let controller = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), clock: clock.nodeClock)
        let real = HydrangeaPushedHostConditionSource(
            HydrangeaHostCondition(power: .ac, lid: .none))
        let simulated = HydrangeaSimulatedConditionSource(
            wrapping: real, controller: controller, clock: clock.nodeClock)
        var iterator = simulated.conditions().makeAsyncIterator()
        #expect(await iterator.next()?.power == .ac)

        let drill = try controller.start(id: HydrangeaDrillID(rawValue: "drill-x"))
        try controller.set(.power, .text("battery"))
        let overlaid = await iterator.next()
        #expect(overlaid?.power == .battery)
        #expect(overlaid?.lid == HydrangeaLidState.none)
        #expect(simulated.drillMarker == drill.id)

        // A real change is still seen, under the overlay.
        real.update(HydrangeaHostCondition(power: .ac, lid: .none, lowPowerMode: true))
        let both = await iterator.next()
        #expect(both?.power == .battery)
        #expect(both?.lowPowerMode == true)

        // I4: stopping leaves the real value.
        controller.stop()
        let restored = await iterator.next()
        #expect(restored == HydrangeaHostCondition(power: .ac, lid: .none, lowPowerMode: true))
        #expect(simulated.drillMarker == nil)
    }

    @Test func aRampMovesOnTheDrillClock() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let controller = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), clock: clock.nodeClock)
        let simulated = HydrangeaSimulatedConditionSource(
            wrapping: HydrangeaPushedHostConditionSource(Self.battery(90)),
            controller: controller, clock: clock.nodeClock)
        var iterator = simulated.conditions().makeAsyncIterator()
        #expect(await iterator.next()?.batteryPercent == 90)
        try controller.start()
        try controller.ramp(.batteryPercent, from: 30, to: 20, over: 10)
        #expect(await iterator.next()?.batteryPercent == 30)
        while clock.pendingSleepers == 0 { await Task.yield() }
        clock.advance(by: .seconds(1))
        #expect(await iterator.next()?.batteryPercent == 29)
    }

    @Test func theControllerSignalsConditionChanges() throws {
        let controller = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), now: { Self.start })
        let counter = DrillSignalCounter()
        let stop = controller.observeConditions { counter.bump() }
        try controller.start()
        try controller.set(.lowPowerMode, .bool(true))
        try controller.clear(.lowPowerMode)
        try controller.ramp(.batteryPercent, from: 50, to: 40, over: 60)
        try controller.announce(.sleep, deadlineIn: 30)
        try controller.arm(.refugeDeparts)
        controller.stop()
        #expect(counter.value == 6)
        stop()
        try controller.start()
        #expect(counter.value == 6)
    }

    // MARK: The node

    @Test func aNodeWithoutASourceOverlaysNothing() async {
        let node = NodeTestRuntime().makeNode(enabled: [])
        #expect(await node.presenceConditionFields() == nil)
        #expect(node.effectiveHostConditionSource == nil)
    }

    @Test func aBatteryBucketChangeAloneRepublishesWithinTheDebounce() async {
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort()
        let source = HydrangeaPushedHostConditionSource(Self.battery(40))
        let runtime = NodeTestRuntime(
            timeoutClock: clock, castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(card: Self.card), hostConditions: source)
        let node = runtime.makeNode(enabled: [])
        runtime.ownerDeviceIDProvider.install("self-device")

        await node.publishPresenceNow()
        let first = await port.published()
        #expect(first.count == 1)
        #expect(first.first?.powerSource == .battery)
        #expect(first.first?.batteryBucket == .medium)
        #expect(first.first?.hostName == Self.card.hostName)

        await node.startHostConditionSubscription()
        while await node.hostCondition == nil { await Task.yield() }
        // The first value matches what was published, so nothing is scheduled.
        #expect(await clock.snapshot().started == 0)

        // 30 % is still medium: a new reading, but no new card.
        source.update(Self.battery(30))
        while await node.hostCondition?.batteryPercent != 30 { await Task.yield() }
        #expect(await clock.snapshot().started == 0)

        // 19 % falls to low: that alone republishes, after the two-second debounce.
        source.update(Self.battery(19))
        await clock.waitUntilSleeping(1)
        await clock.releaseOne(duration: .seconds(2))
        while await port.published().count < 2 { await Task.yield() }
        let second = await port.published()[1]
        #expect(second.batteryBucket == .low)
        #expect(second.isOnLowBattery)

        // Hysteresis starts from the published bucket: 22 % stays low.
        source.update(Self.battery(22))
        while await node.hostCondition?.batteryPercent != 22 { await Task.yield() }
        #expect(await clock.snapshot().started == 1)
        await node.stopHostConditionSubscription()
        #expect(await node.hostConditionTask == nil)
    }
}

private final class DrillSignalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
