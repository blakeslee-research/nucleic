import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

@Suite struct HydrangeaDrillControllerTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func configuration(
        drills: HydrangeaNode.DrillOptions? = nil
    ) -> HydrangeaNode.Configuration {
        HydrangeaNode.Configuration(
            hostName: "Drill Test",
            selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/drill-tests", isDirectory: true),
            drills: drills)
    }

    // MARK: I6

    @Test func drillsAreOffUnlessTheHostOptsIn() throws {
        #expect(configuration().drills == nil)
        #expect(HydrangeaDrillController(configuration: configuration()) == nil)
        let options = HydrangeaNode.DrillOptions(controlEndpointPath: "/tmp/drill.sock")
        let controller = try #require(
            HydrangeaDrillController(configuration: configuration(drills: options)))
        #expect(controller.options.defaultExpirySeconds == 600)
        // Opted in but idle: every fault point answers nil.
        #expect(controller.current == nil)
        #expect(controller.faultPoint(.cutAt) == nil)
        #expect(!controller.isBlackedOut)
    }

    @Test func theDrillsFieldIsOmittedWhenNilAndRoundTripsWhenSet() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let off = try String(decoding: encoder.encode(configuration()), as: UTF8.self)
        #expect(!off.contains("drills"))
        #expect(try JSONDecoder().decode(
            HydrangeaNode.Configuration.self, from: Data(off.utf8)).drills == nil)

        let on = configuration(drills: .init(defaultExpirySeconds: 120))
        let data = try encoder.encode(on)
        #expect(String(decoding: data, as: UTF8.self)
            .contains(#""drills":{"defaultExpirySeconds":120}"#))
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: data) == on)
    }

    // MARK: I4

    @Test func expiryDropsEveryOverrideAndFault() throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let controller = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        let drill = try controller.start(scenarioName: "manual")
        #expect(drill.expiresAt == start + 600)
        try controller.set(.batteryPercent, .number(8))
        try controller.arm(.cutAt(.streaming))
        try controller.arm(.blackout(until: start + 30))
        #expect(controller.faultPoint(.cutAt) == .cutAt(.streaming))
        #expect(controller.isBlackedOut)

        clock.advance(by: .seconds(31))
        #expect(!controller.isBlackedOut)
        #expect(controller.faultPoint(.cutAt) == .cutAt(.streaming))

        clock.advance(by: .seconds(569))
        #expect(controller.current == nil)
        #expect(controller.faultPoint(.cutAt) == nil)
        #expect(controller.lastEnding?.id == drill.id)
        #expect(controller.lastEnding?.ending == .expired)
        #expect(throws: HydrangeaDrillControllerError.notRunning) {
            try controller.set(.batteryPercent, .number(5))
        }
    }

    @Test func stopDropsEverythingAndAllowsANewDrill() throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let controller = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        let first = try controller.start(expirySeconds: 60)
        try controller.announce(.sleep, deadlineIn: 20)
        #expect(throws: HydrangeaDrillControllerError.alreadyRunning(first.id)) {
            try controller.start()
        }
        #expect(controller.stop()?.overlay.transition?.kind == .sleep)
        #expect(controller.current == nil)
        #expect(controller.lastEnding?.ending == .stopped)
        #expect(throws: HydrangeaDrillControllerError.invalidExpiry(0)) {
            try controller.start(expirySeconds: 0)
        }
        #expect(try controller.start().overlay.isEmpty)
    }

    @Test func theSimulatedSourcePassesRealValuesThroughWhenIdle() throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let controller = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        let source = HydrangeaSimulatedConditionSource(
            controller: controller, now: { clock.now() })
        #expect(source.simulatedFields().isEmpty)
        #expect(source.drillMarker == nil)
        let drill = try controller.start(expirySeconds: 7200)
        try controller.ramp(.batteryPercent, from: 40, to: 5, over: 7200)
        try controller.announce(.shutdown, deadlineIn: 20)
        clock.advance(by: .seconds(3600))
        #expect(source.simulatedFields()[.batteryPercent] == .number(22.5))
        #expect(source.drillMarker == drill.id)
        #expect(source.transitionDue()?.kind == .shutdown)
    }

    @Test func scenarioFaultsMapToNodeFaultPoints() {
        typealias Fault = HydrangeaDrillScenario.Fault
        let drill = HydrangeaDrillID(rawValue: "drill-test")
        #expect(HydrangeaDrillFaultPoint(Fault(.cutAt, step: .tombstoned), drill: drill, now: start)
            == .cutAt(.tombstoned))
        #expect(HydrangeaDrillFaultPoint(
            Fault(.blackout, role: "subject", seconds: 5), drill: drill, now: start)
            == .blackout(until: start + 5))
        #expect(HydrangeaDrillFaultPoint(
            Fault(.windDownHangs, session: "mid-turn-1"), drill: drill, now: start)
            == .windDownHangs(SessionID(rawValue: "drill.drill-test.mid-turn-1")))
        #expect(HydrangeaDrillFaultPoint(Fault(.crash, role: "subject"), drill: drill, now: start)
            == nil)
        // Every 2PC step a scenario can name is a status the node reports.
        for step in HydrangeaDrillTransferStep.allCases {
            #expect(TransferDiagnostic.Status(rawValue: step.rawValue) != nil)
        }
    }

    // MARK: One clock

    @Test func theVirtualClockWakesSleepersInOrderAndHonoursCancellation() async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let woke = NodeTestCounterSignal()
        let sleeper = Task {
            try await clock.nodeClock.sleep(.seconds(7200))
            await woke.record()
        }
        let cancelled = Task { try await clock.sleep(for: .seconds(10)) }
        while clock.pendingSleepers < 2 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        clock.advance(by: .seconds(7199))
        #expect(await woke.value() == 0)
        clock.advance(by: .seconds(1))
        try await sleeper.value
        #expect(await woke.value() == 1)
        #expect(clock.now() == start + 7200)
    }

    @Test func aLiveDrillsScenarioClockRunsAtTheTimeScale() async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let scaled = HydrangeaNodeClock.drillScaled(clock.nodeClock, timeScale: 60, epoch: start)
        clock.advance(by: .seconds(120))
        #expect(scaled.now() == start + 7200)
    }
}
