import Foundation
import HydrangeaProtocol

// The pure half of the macOS source: turning IOKit's dictionaries and messages into a condition.
// No IOKit symbol appears here (the keys and message numbers are spelled out below), so the
// parsing compiles and is tested on every platform; `DarwinHostConditionSource.swift` is the thin
// shell that fetches the dictionaries.

/// One reading of the power sources, in the shape `IOPSCopyPowerSourcesInfo` yields.
struct DarwinPowerReading: Equatable {
    /// `IOPSGetProvidingPowerSourceType`: `AC Power`, `Battery Power` or `UPS Power`.
    var providing: String?
    /// `IOPSGetPowerSourceDescription` for each source in `IOPSCopyPowerSourcesList`.
    var sources: [[String: AnyHashable]]
    /// `IOPSGetTimeRemainingEstimate`, in seconds. The two sentinels (`kIOPSTimeRemainingUnknown`
    /// = -1, `kIOPSTimeRemainingUnlimited` = -2) are negative.
    var timeRemainingSeconds: Double?
}

enum DarwinPowerParsing {
    // IOPSKeys.h
    static let typeKey = "Type"
    static let internalBatteryType = "InternalBattery"
    static let upsType = "UPS"
    static let powerSourceStateKey = "Power Source State"
    static let acPowerValue = "AC Power"
    static let batteryPowerValue = "Battery Power"
    static let currentCapacityKey = "Current Capacity"
    static let maxCapacityKey = "Max Capacity"
    static let isPresentKey = "Is Present"
    static let timeToEmptyKey = "Time to Empty"

    // IOPSGetProvidingPowerSourceType
    static let providingUPS = "UPS Power"

    static func internalBattery(in reading: DarwinPowerReading) -> [String: AnyHashable]? {
        reading.sources.first {
            $0[typeKey] as? String == internalBatteryType
                && ($0[isPresentKey] as? Bool ?? true)
        }
    }

    static func power(of reading: DarwinPowerReading) -> HydrangeaPowerSource {
        switch reading.providing {
        case acPowerValue: return .ac
        case batteryPowerValue: return .battery
        case providingUPS: return .ups
        default: break
        }
        // No providing type: fall back to what the internal battery says about itself.
        switch internalBattery(in: reading)?[powerSourceStateKey] as? String {
        case acPowerValue: return .ac
        case batteryPowerValue: return .battery
        default: return .unknown
        }
    }

    /// `Current Capacity` over `Max Capacity`, rounded to a whole point. Apple Silicon reports a
    /// percentage with a maximum of 100; older Macs report mAh, hence the ratio. Nil with no
    /// internal battery.
    static func batteryPercent(of reading: DarwinPowerReading) -> Double? {
        guard let battery = internalBattery(in: reading),
            let current = number(battery[currentCapacityKey]),
            let maximum = number(battery[maxCapacityKey]), maximum > 0
        else { return nil }
        return min(max((current / maximum * 100).rounded(), 0), 100)
    }

    /// Whole minutes left, only while discharging on the internal battery; nil on AC, while the OS
    /// is still estimating, and for the "unlimited" sentinel.
    static func minutesRemaining(of reading: DarwinPowerReading) -> Double? {
        guard power(of: reading) == .battery else { return nil }
        if let seconds = reading.timeRemainingSeconds, seconds >= 0 { return (seconds / 60).rounded() }
        // The estimate is unknown at the moment; the source's own figure is in minutes.
        if let minutes = internalBattery(in: reading).flatMap({ number($0[timeToEmptyKey]) }),
            minutes >= 0
        {
            return minutes.rounded()
        }
        return nil
    }

    /// `AppleClamshellState` on `IOPMrootDomain`: true is closed. A missing property is a desktop.
    static func lid(clamshellClosed: Bool?) -> HydrangeaLidState {
        guard let clamshellClosed else { return .none }
        return clamshellClosed ? .closed : .open
    }

    private static func number(_ value: AnyHashable?) -> Double? {
        switch value {
        case let value as Double: return value
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue
        default: return nil
        }
    }
}

/// The messages `IORegisterForSystemPower` delivers (IOMessage.h: `iokit_common_msg(n)` is
/// `0xE0000000 | n`). Swift does not import the function-like macros, so they are spelled out.
enum DarwinSystemPowerMessage: UInt32 {
    case canSystemSleep = 0xE000_0270
    case systemWillSleep = 0xE000_0280
    case systemWillNotSleep = 0xE000_0290
    case systemHasPoweredOn = 0xE000_0300
    case systemWillPowerOn = 0xE000_0320
}

/// The one IOKit call the sleep path makes, behind a protocol so a test sees it without a machine
/// to put to sleep.
protocol DarwinPowerChangeAcknowledger: Sendable {
    /// `IOAllowPowerChange(rootPort, notificationID)`.
    func allowPowerChange(notificationID: Int)
}

/// Turns system power messages into `pendingTransition`, and acknowledges them.
///
/// In B1 the source acknowledges at once and always allows `canSystemSleep`; holding the
/// acknowledgement back so a node can evacuate first is the R10 bridge, which is B3's.
final class DarwinSystemPowerHandler: @unchecked Sendable {
    /// How long a sleep notice claims it has. UNVERIFIED: E0 measures the real figure.
    static let sleepDeadline: TimeInterval = 30

    private let acknowledger: any DarwinPowerChangeAcknowledger
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var transition: HydrangeaHostTransition?

    init(acknowledger: any DarwinPowerChangeAcknowledger, now: @escaping @Sendable () -> Date) {
        self.acknowledger = acknowledger
        self.now = now
    }

    var pendingTransition: HydrangeaHostTransition? { lock.withLock { transition } }

    /// Handles one message. Returns whether `pendingTransition` changed.
    @discardableResult
    func handle(message: UInt32, notificationID: Int) -> Bool {
        guard let message = DarwinSystemPowerMessage(rawValue: message) else { return false }
        switch message {
        case .canSystemSleep:
            acknowledger.allowPowerChange(notificationID: notificationID)
            return false
        case .systemWillSleep:
            let deadline = now().addingTimeInterval(Self.sleepDeadline)
            let changed = lock.withLock {
                let next = HydrangeaHostTransition(kind: .sleep, deadline: deadline)
                defer { transition = next }
                return transition != next
            }
            acknowledger.allowPowerChange(notificationID: notificationID)
            return changed
        case .systemHasPoweredOn, .systemWillNotSleep:
            return lock.withLock {
                defer { transition = nil }
                return transition != nil
            }
        case .systemWillPowerOn:
            return false
        }
    }
}
