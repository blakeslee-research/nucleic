import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaHostSensing

/// The pure half of the macOS source, against dictionaries shaped like `IOPSGetPowerSourceDescription`
/// output. These run on every platform; the IOKit shell is covered by `DarwinHostConditionSourceTests`.
@Suite struct DarwinPowerParsingTests {
    /// A MacBook on battery, as captured from `IOPSCopyPowerSourcesInfo` on Apple Silicon: the
    /// capacity is already a percentage, with a maximum of 100.
    private static func laptop(
        providing: String?, state: String, current: Int = 64, maximum: Int = 100,
        timeRemaining: Double? = nil, present: Bool = true
    ) -> DarwinPowerReading {
        DarwinPowerReading(
            providing: providing,
            sources: [
                [
                    "Type": "InternalBattery", "Name": "InternalBattery-0",
                    "Power Source State": state, "Current Capacity": current,
                    "Max Capacity": maximum, "Is Charging": state == "AC Power",
                    "Is Present": present, "Transport Type": "Internal",
                ]
            ],
            timeRemainingSeconds: timeRemaining)
    }

    @Test func aLaptopOnBatteryReportsPercentAndMinutes() {
        let reading = Self.laptop(
            providing: "Battery Power", state: "Battery Power", current: 64, timeRemaining: 5430)
        #expect(DarwinPowerParsing.power(of: reading) == .battery)
        #expect(DarwinPowerParsing.batteryPercent(of: reading) == 64)
        #expect(DarwinPowerParsing.minutesRemaining(of: reading) == 91)
    }

    @Test func aLaptopOnACHasNoMinutes() {
        let reading = Self.laptop(providing: "AC Power", state: "AC Power", timeRemaining: 5430)
        #expect(DarwinPowerParsing.power(of: reading) == .ac)
        #expect(DarwinPowerParsing.minutesRemaining(of: reading) == nil)
    }

    @Test func theTimeRemainingSentinelsAreNil() {
        // kIOPSTimeRemainingUnknown (-1) while the OS is still estimating, Unlimited (-2) on AC.
        for sentinel in [-1.0, -2.0] {
            let reading = Self.laptop(
                providing: "Battery Power", state: "Battery Power", timeRemaining: sentinel)
            #expect(DarwinPowerParsing.minutesRemaining(of: reading) == nil)
        }
    }

    @Test func anOlderMacReportsMilliampHoursAndTheRatioIsThePercent() {
        let reading = Self.laptop(
            providing: "Battery Power", state: "Battery Power", current: 2_980, maximum: 5_960)
        #expect(DarwinPowerParsing.batteryPercent(of: reading) == 50)
    }

    @Test func aMissingEstimateFallsBackToTheSourcesOwnTimeToEmpty() {
        var reading = Self.laptop(
            providing: "Battery Power", state: "Battery Power", timeRemaining: -1)
        reading.sources[0]["Time to Empty"] = 42
        #expect(DarwinPowerParsing.minutesRemaining(of: reading) == 42)
        reading.sources[0]["Time to Empty"] = -1
        #expect(DarwinPowerParsing.minutesRemaining(of: reading) == nil)
    }

    @Test func aDesktopWithNoSourcesIsACWithNoBattery() {
        let reading = DarwinPowerReading(
            providing: "AC Power", sources: [], timeRemainingSeconds: -2)
        #expect(DarwinPowerParsing.power(of: reading) == .ac)
        #expect(DarwinPowerParsing.batteryPercent(of: reading) == nil)
        #expect(DarwinPowerParsing.minutesRemaining(of: reading) == nil)
    }

    @Test func aUPSProvidingPowerIsUPS() {
        let reading = DarwinPowerReading(
            providing: "UPS Power",
            sources: [["Type": "UPS", "Power Source State": "Battery Power"]],
            timeRemainingSeconds: nil)
        #expect(DarwinPowerParsing.power(of: reading) == .ups)
        // No internal battery on the UPS's account.
        #expect(DarwinPowerParsing.batteryPercent(of: reading) == nil)
    }

    @Test func withoutAProvidingTypeTheInternalBatteryDecides() {
        let onBattery = Self.laptop(providing: nil, state: "Battery Power")
        #expect(DarwinPowerParsing.power(of: onBattery) == .battery)
        let onAC = Self.laptop(providing: nil, state: "AC Power")
        #expect(DarwinPowerParsing.power(of: onAC) == .ac)
        #expect(
            DarwinPowerParsing.power(
                of: DarwinPowerReading(providing: nil, sources: [], timeRemainingSeconds: nil))
                == .unknown)
    }

    @Test func aBatteryThatIsNotPresentIsIgnored() {
        let reading = Self.laptop(providing: "AC Power", state: "AC Power", present: false)
        #expect(DarwinPowerParsing.batteryPercent(of: reading) == nil)
    }

    @Test func thePercentIsClampedAndWholeNumbered() {
        let over = Self.laptop(providing: "AC Power", state: "AC Power", current: 103)
        #expect(DarwinPowerParsing.batteryPercent(of: over) == 100)
        let fraction = Self.laptop(
            providing: "AC Power", state: "AC Power", current: 1_001, maximum: 3_000)
        // 33.37 % rounds to 33.
        #expect(DarwinPowerParsing.batteryPercent(of: fraction) == 33)
        let zeroMax = Self.laptop(
            providing: "AC Power", state: "AC Power", current: 5, maximum: 0)
        #expect(DarwinPowerParsing.batteryPercent(of: zeroMax) == nil)
    }

    @Test func theLidFollowsTheClamshellProperty() {
        #expect(DarwinPowerParsing.lid(clamshellClosed: true) == .closed)
        #expect(DarwinPowerParsing.lid(clamshellClosed: false) == .open)
        // A desktop has no AppleClamshellState.
        #expect(DarwinPowerParsing.lid(clamshellClosed: nil) == .none)
    }
}

/// The will-sleep path, through the acknowledger shim.
@Suite struct DarwinSystemPowerHandlerTests {
    private final class Recorder: DarwinPowerChangeAcknowledger, @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [Int] = []
        var acknowledged: [Int] { lock.withLock { ids } }
        func allowPowerChange(notificationID: Int) { lock.withLock { ids.append(notificationID) } }
    }

    private static let now = Date(timeIntervalSinceReferenceDate: 1_000)

    private func handler() -> (DarwinSystemPowerHandler, Recorder) {
        let recorder = Recorder()
        return (DarwinSystemPowerHandler(acknowledger: recorder, now: { Self.now }), recorder)
    }

    @Test func willSleepSetsATransitionAndAcknowledgesAtOnce() {
        let (handler, recorder) = handler()
        let changed = handler.handle(
            message: DarwinSystemPowerMessage.systemWillSleep.rawValue, notificationID: 77)
        #expect(changed)
        #expect(recorder.acknowledged == [77])
        let transition = handler.pendingTransition
        #expect(transition?.kind == .sleep)
        #expect(transition?.deadline == Self.now + DarwinSystemPowerHandler.sleepDeadline)
    }

    @Test func canSystemSleepIsAlwaysAllowed() {
        let (handler, recorder) = handler()
        let changed = handler.handle(
            message: DarwinSystemPowerMessage.canSystemSleep.rawValue, notificationID: 5)
        #expect(!changed)
        #expect(recorder.acknowledged == [5])
        #expect(handler.pendingTransition == nil)
    }

    @Test func poweringOnClearsTheTransition() {
        let (handler, recorder) = handler()
        handler.handle(
            message: DarwinSystemPowerMessage.systemWillSleep.rawValue, notificationID: 1)
        let changed = handler.handle(
            message: DarwinSystemPowerMessage.systemHasPoweredOn.rawValue, notificationID: 2)
        #expect(changed)
        #expect(handler.pendingTransition == nil)
        // Waking is not acknowledged: there is nothing to allow.
        #expect(recorder.acknowledged == [1])
    }

    @Test func aVetoedSleepClearsTheTransition() {
        let (handler, _) = handler()
        handler.handle(
            message: DarwinSystemPowerMessage.systemWillSleep.rawValue, notificationID: 1)
        handler.handle(
            message: DarwinSystemPowerMessage.systemWillNotSleep.rawValue, notificationID: 0)
        #expect(handler.pendingTransition == nil)
    }

    @Test func anUnknownMessageIsIgnoredAndNotAcknowledged() {
        let (handler, recorder) = handler()
        #expect(!handler.handle(message: 0xE000_0999, notificationID: 9))
        #expect(recorder.acknowledged.isEmpty)
        #expect(handler.pendingTransition == nil)
    }

    @Test func theMessageNumbersAreIOMessageH() {
        // iokit_common_msg(n) is 0xE0000000 | n.
        #expect(DarwinSystemPowerMessage.canSystemSleep.rawValue == 0xE000_0270)
        #expect(DarwinSystemPowerMessage.systemWillSleep.rawValue == 0xE000_0280)
        #expect(DarwinSystemPowerMessage.systemHasPoweredOn.rawValue == 0xE000_0300)
    }
}
