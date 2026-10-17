#if canImport(IOKit)
import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaHostSensing

/// The IOKit shell against the machine it runs on: a plausible condition, a prompt shutdown, and
/// the thermal mapping. Nothing here asserts a particular power source, because a developer's Mac
/// may be on battery; it asserts that what is read is self-consistent.
@Suite struct DarwinHostConditionSourceTests {
    private func makeSource() -> DarwinHostConditionSource {
        DarwinHostConditionSource(
            dataRoot: FileManager.default.temporaryDirectory, clock: .continuous)
    }

    @Test func theFirstReadingIsARealOneAndSelfConsistent() async {
        let source = makeSource()
        var iterator = source.conditions().makeAsyncIterator()
        let condition = await iterator.next()
        #expect(condition != nil)
        guard let condition else { return }
        // A Mac always knows where its power comes from.
        #expect(condition.power.isKnown)
        if condition.batteryPercent == nil {
            // A desktop: no lid, no battery, on the wall.
            #expect(condition.lid == .none)
            #expect(condition.power == .ac)
            #expect(condition.minutesRemaining == nil)
        } else if let percent = condition.batteryPercent {
            #expect((0...100).contains(percent))
            if condition.power != .battery { #expect(condition.minutesRemaining == nil) }
        }
        #expect(condition.pendingTransition == nil)
        #expect(condition.observedAt > .distantPast)
    }

    @Test func aReadingTakenTwiceIsTheSameCondition() async {
        let source = makeSource()
        let first = await source.currentCondition()
        let second = await source.currentCondition()
        // Dedup rides on equality, which ignores observedAt.
        #expect(first == second || first.minutesRemaining != second.minutesRemaining
            || first.batteryPercent != second.batteryPercent)
    }

    @Test func aDroppedSourceStopsItsThread() async {
        // Build and drop a handful: deinit must join the run-loop thread rather than leak it or
        // hang waiting for a run loop that never started.
        for _ in 0..<5 {
            let source = makeSource()
            _ = await source.currentCondition()
        }
    }

    @Test func thermalStatesMapOneToOne() {
        #expect(DarwinHostConditionCore.thermal(.nominal) == .nominal)
        #expect(DarwinHostConditionCore.thermal(.fair) == .fair)
        #expect(DarwinHostConditionCore.thermal(.serious) == .serious)
        #expect(DarwinHostConditionCore.thermal(.critical) == .critical)
    }

    @Test func theConditionBuilderCarriesEveryField() {
        let reading = DarwinPowerReading(
            providing: "Battery Power",
            sources: [
                [
                    "Type": "InternalBattery", "Power Source State": "Battery Power",
                    "Current Capacity": 18, "Max Capacity": 100, "Is Present": true,
                ]
            ],
            timeRemainingSeconds: 1_200)
        let transition = HydrangeaHostTransition(
            kind: .sleep, deadline: Date(timeIntervalSinceReferenceDate: 50))
        let condition = DarwinHostConditionCore.condition(
            reading: reading, clamshellClosed: true, networkExpensive: true,
            networkConstrained: true, diskCriticallyLow: true, pendingTransition: transition,
            observedAt: Date(timeIntervalSinceReferenceDate: 7))
        #expect(condition.power == .battery)
        #expect(condition.batteryPercent == 18)
        #expect(condition.minutesRemaining == 20)
        #expect(condition.lid == .closed)
        #expect(condition.networkExpensive)
        #expect(condition.networkConstrained)
        #expect(condition.diskCriticallyLow)
        #expect(condition.pendingTransition == transition)
        #expect(condition.observedAt == Date(timeIntervalSinceReferenceDate: 7))
    }

    @Test func makeDefaultSourceIsTheDarwinSource() {
        let source = HydrangeaHostSensing.makeDefaultSource(
            dataRoot: FileManager.default.temporaryDirectory)
        #expect(source is DarwinHostConditionSource)
    }
}
#endif
