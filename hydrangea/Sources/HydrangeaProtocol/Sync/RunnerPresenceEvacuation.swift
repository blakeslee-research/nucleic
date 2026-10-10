import Foundation

// The evacuation fields on `RunnerPresence` (docs/AGENT_EVACUATION.md R8, plus the pulled-forward
// `failureDomain` of platform plan E-a), and the pure overlay that puts them on a card. Every field
// is optional and encoded only when non-default, so a card without them is byte-identical to its
// pre-B1 encoding.

/// Identifies one evacuation run.
public struct HydrangeaEvacuationID: RawRepresentable, Sendable, Codable, Hashable,
    CustomStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static func generate() -> Self {
        Self(rawValue: "evac-" + UUID().uuidString.lowercased())
    }
}

/// Why a host is leaving. Raw-string-backed: a reason from a newer build decodes as itself.
public struct HydrangeaDepartureReason: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The user asked ("Evacuate this Mac", R11).
    public static let userRequested = Self(rawValue: "userRequested")
    public static let lowBattery = Self(rawValue: "lowBattery")
    public static let thermal = Self(rawValue: "thermal")
    public static let sleep = Self(rawValue: "sleep")
    public static let shutdown = Self(rawValue: "shutdown")
    public static let restart = Self(rawValue: "restart")
    public static let logout = Self(rawValue: "logout")
    public static let terminate = Self(rawValue: "terminate")
}

/// R8's departure notice: this host is leaving, and peers should stop sending it work. Nothing
/// publishes it until B3; scorers honour it from B1, and only from the publishing host's own card.
public struct HydrangeaDeparture: Sendable, Codable, Hashable {
    public var reason: HydrangeaDepartureReason
    /// When the host expects to be gone, on its own clock.
    public var deadline: Date
    public var evacuationID: HydrangeaEvacuationID
    /// Sessions the evacuation will not move, so peers can plan for them (R13; full use is E7).
    public var strandedSessionIDs: [SessionID]?

    public init(
        reason: HydrangeaDepartureReason, deadline: Date, evacuationID: HydrangeaEvacuationID,
        strandedSessionIDs: [SessionID]? = nil
    ) {
        self.reason = reason
        self.deadline = deadline
        self.evacuationID = evacuationID
        self.strandedSessionIDs = strandedSessionIDs
    }
}

/// The opaque location group a host belongs to (platform plan E-a): `home`, `office-sf`,
/// `aws/us-east-1`. Set by the user, or hinted by a host that knows its own region. Never derived
/// from a network name or a location (R17).
public enum HydrangeaFailureDomain {
    public static let maxBytes = 64

    /// Trimmed and lowercased, then accepted only if it is 1–64 bytes of `[a-z0-9._/-]`. Nil for
    /// anything else, which reads as "no domain declared".
    public static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty, value.utf8.count <= maxBytes,
              value.utf8.allSatisfy(isAllowed)
        else { return nil }
        return value
    }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "/"), UInt8(ascii: "-"):
            true
        default:
            false
        }
    }
}

/// The evacuation fields a node overlays on the card its dispatch delegate composed (R8), so a host
/// cannot forget them.
public struct HydrangeaPresenceConditionFields: Sendable, Equatable {
    public var powerSource: HydrangeaPowerSource?
    public var batteryBucket: HydrangeaBatteryBucket?
    public var alwaysOn: Bool
    public var hostStrain: [HydrangeaHostStrain]
    public var failureDomain: String?
    public var drill: HydrangeaDrillID?
    public var departing: HydrangeaDeparture?

    public init(
        powerSource: HydrangeaPowerSource? = nil, batteryBucket: HydrangeaBatteryBucket? = nil,
        alwaysOn: Bool = false, hostStrain: [HydrangeaHostStrain] = [],
        failureDomain: String? = nil, drill: HydrangeaDrillID? = nil,
        departing: HydrangeaDeparture? = nil
    ) {
        self.powerSource = powerSource?.isKnown == true ? powerSource : nil
        self.batteryBucket = batteryBucket
        self.alwaysOn = alwaysOn
        self.hostStrain = Array(Set(hostStrain)).sorted()
        self.failureDomain = HydrangeaFailureDomain.normalized(failureDomain)
        self.drill = drill
        self.departing = departing
    }

    /// The fields a condition yields. `previousBucket` is the bucket last published, which the
    /// battery hysteresis starts from (``HydrangeaBatteryBucket/next(after:condition:)``).
    public init(
        condition: HydrangeaHostCondition, previousBucket: HydrangeaBatteryBucket?,
        alwaysOn: Bool, failureDomain: String?, drill: HydrangeaDrillID? = nil,
        departing: HydrangeaDeparture? = nil
    ) {
        self.init(
            powerSource: condition.power,
            batteryBucket: HydrangeaBatteryBucket.next(after: previousBucket, condition: condition),
            alwaysOn: alwaysOn, hostStrain: condition.strains, failureDomain: failureDomain,
            drill: drill, departing: departing)
    }
}

public extension RunnerPresence {
    /// This card with the evacuation fields replaced by `fields`, every other field unchanged.
    func overlaying(_ fields: HydrangeaPresenceConditionFields) -> RunnerPresence {
        RunnerPresence(
            hostName: hostName, kind: kind, canRunAgents: canRunAgents,
            acceptsMeshDispatch: acceptsMeshDispatch, activeSessionCount: activeSessionCount,
            maxConcurrent: maxConcurrent, backends: backends, projects: projects,
            canCreateProjects: canCreateProjects, updatedAt: updatedAt,
            canMaterializeProjects: canMaterializeProjects,
            decryptableProjectKeyGenerations: decryptableProjectKeyGenerations,
            environmentProfile: environmentProfile,
            powerSource: fields.powerSource, batteryBucket: fields.batteryBucket,
            alwaysOn: fields.alwaysOn, hostStrain: fields.hostStrain,
            failureDomain: fields.failureDomain, drill: fields.drill,
            departing: fields.departing)
    }

    /// The evacuation fields this card carries.
    var conditionFields: HydrangeaPresenceConditionFields {
        HydrangeaPresenceConditionFields(
            powerSource: powerSource, batteryBucket: batteryBucket, alwaysOn: alwaysOn,
            hostStrain: hostStrain, failureDomain: failureDomain, drill: drill,
            departing: departing)
    }

    /// On battery, and in bucket `low` or `critical`. A card without these fields (a peer older
    /// than B1) is never on low battery: missing information fails no gate.
    var isOnLowBattery: Bool {
        powerSource == .battery && (batteryBucket?.isLow ?? false)
    }

    /// Shows a strain this build knows: Low Power Mode, serious or critical heat, or a critically
    /// low disk. An unknown strain value is no information.
    var isStrained: Bool {
        hostStrain.contains { HydrangeaHostStrain.known.contains($0) }
    }

    /// On AC power or always on (R6's second preference).
    var isOnSteadyPower: Bool { alwaysOn || powerSource == .ac }
}
