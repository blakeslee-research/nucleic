import Foundation

// The pure functions that turn a `HydrangeaHostCondition` into a decision (AGENT_EVACUATION R4,
// R8). Hysteresis lives here, not in the sources, so a test pins it as a truth table and every
// platform behaves the same way. B3's trigger function (`HydrangeaEvacuationTrigger`, R4's truth
// table) belongs in this file too.

/// R8's coarse battery level. Presence carries the bucket and never a percentage (R17).
///
/// | Bucket | Battery |
/// |---|---|
/// | `high` | > 50 % |
/// | `medium` | 20–50 % |
/// | `low` | 10–20 % |
/// | `critical` | < 10 % |
public struct HydrangeaBatteryBucket: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let high = Self(rawValue: "high")
    public static let medium = Self(rawValue: "medium")
    public static let low = Self(rawValue: "low")
    public static let critical = Self(rawValue: "critical")

    /// R4's re-arm margin, in percentage points: a bucket rises only once the battery is this far
    /// above the boundary it fell through, so presence and B3's triggers agree.
    public static let riseMargin = 5.0

    /// At or under this many minutes left on battery the bucket is `critical`, whatever the
    /// percentage says (R4's critical row).
    public static let criticalMinutes = 10.0

    /// 0 for `high` up to 3 for `critical`; nil for a value from a newer build, which no consumer
    /// may read as better or worse than another.
    public var severity: Int? {
        switch self {
        case .high: 0
        case .medium: 1
        case .low: 2
        case .critical: 3
        default: nil
        }
    }

    /// `low` or `critical`.
    public var isLow: Bool { self == .low || self == .critical }

    /// The bucket a percentage falls in, with no hysteresis.
    public static func bucket(percent: Double) -> Self {
        if percent > 50 { return .high }
        if percent >= 20 { return .medium }
        if percent >= 10 { return .low }
        return .critical
    }

    /// The bucket to publish after `previous`, given a new reading. Nil when the host has no
    /// battery (or reports no percentage).
    ///
    /// - **Falling:** the bucket drops as soon as the percentage passes a boundary.
    /// - **Rising:** it rises only at the boundary plus ``riseMargin``: a battery that reads 21,
    ///   20, 19, 20, 21 is `medium` until 19, then `low` until it climbs back to 25.
    /// - **AC power returns:** `low` and `critical` lift at once to whatever the percentage says.
    /// - **``criticalMinutes`` or fewer left on battery:** `critical`.
    public static func next(
        after previous: Self?, condition: HydrangeaHostCondition
    ) -> Self? {
        guard let percent = condition.batteryPercent else { return nil }
        if condition.power == .battery, let minutes = condition.minutesRemaining,
           minutes <= criticalMinutes {
            return .critical
        }
        let raw = bucket(percent: percent)
        guard let previous, let before = previous.severity, let now = raw.severity,
              now < before
        else { return raw }
        // Rising. AC power lifts a low battery at once; otherwise the margin applies.
        if condition.power == .ac, previous.isLow { return raw }
        let margined = bucket(percent: percent - riseMargin)
        guard let rose = margined.severity, rose < before else { return previous }
        return margined
    }
}

/// A strain the host shows that makes it a poor place for new work (R4's advisory rows, R6's hard
/// filters). Carried on presence as `hostStrain` (an extension of R8, 2026-10-09).
public struct HydrangeaHostStrain: RawRepresentable, Sendable, Codable, Hashable, Comparable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public static let lowPowerMode = Self(rawValue: "lowPowerMode")
    public static let thermalSerious = Self(rawValue: "thermalSerious")
    public static let thermalCritical = Self(rawValue: "thermalCritical")
    public static let diskCriticallyLow = Self(rawValue: "diskCriticallyLow")

    /// The strains this build knows. A value from a newer build is no information: it never
    /// counts against a host.
    public static let known: Set<Self> = [
        .lowPowerMode, .thermalSerious, .thermalCritical, .diskCriticallyLow,
    ]

    /// The strains `condition` shows, sorted. No hysteresis of its own: the OS already applies it
    /// to thermal state, and the rest are booleans.
    public static func strains(of condition: HydrangeaHostCondition) -> [Self] {
        var strains: [Self] = []
        if condition.lowPowerMode { strains.append(.lowPowerMode) }
        if condition.thermal == .serious { strains.append(.thermalSerious) }
        if condition.thermal == .critical { strains.append(.thermalCritical) }
        if condition.diskCriticallyLow { strains.append(.diskCriticallyLow) }
        return strains.sorted()
    }
}

public extension HydrangeaHostCondition {
    /// On battery, in `bucket` `low` or `critical`. A laptop charging at 15 % is not on low
    /// battery.
    func isLowBattery(bucket: HydrangeaBatteryBucket?) -> Bool {
        power == .battery && (bucket?.isLow ?? false)
    }

    /// ``HydrangeaHostStrain/strains(of:)`` for this condition.
    var strains: [HydrangeaHostStrain] { HydrangeaHostStrain.strains(of: self) }
}
