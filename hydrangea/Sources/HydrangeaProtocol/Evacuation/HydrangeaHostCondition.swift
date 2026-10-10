import Foundation

// The host's physical condition (docs/AGENT_EVACUATION.md R2): what the OS says about power,
// battery, lid, heat, network cost and disk, as raw state. Hysteresis and every decision built on
// the condition live in `HydrangeaHostConditionAssessment.swift`, so each platform's source only
// reports and every platform decides the same way.
//
// Each enumeration is a raw-string struct, like `PeerKind`: a value from a newer build decodes as
// itself instead of throwing, and every consumer treats a value it does not know as unknown.

/// Where the host's power comes from right now.
public struct HydrangeaPowerSource: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let ac = Self(rawValue: "ac")
    public static let battery = Self(rawValue: "battery")
    public static let ups = Self(rawValue: "ups")
    public static let unknown = Self(rawValue: "unknown")

    /// One of the three values a source can actually observe; `unknown` and any value from a newer
    /// build are not.
    public var isKnown: Bool { self == .ac || self == .battery || self == .ups }
}

/// The laptop lid. `none` is a desktop or a server, which has no lid.
public struct HydrangeaLidState: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let open = Self(rawValue: "open")
    public static let closed = Self(rawValue: "closed")
    public static let none = Self(rawValue: "none")
}

/// The OS's own thermal scale (`ProcessInfo.ThermalState` on Apple platforms).
public struct HydrangeaThermalState: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let nominal = Self(rawValue: "nominal")
    public static let fair = Self(rawValue: "fair")
    public static let serious = Self(rawValue: "serious")
    public static let critical = Self(rawValue: "critical")
}

/// A sleep, shutdown, restart, logout or process exit the OS has announced, with the absolute
/// deadline, on the node's clock, by which it happens.
public struct HydrangeaHostTransition: Sendable, Codable, Hashable {
    public struct Kind: RawRepresentable, Sendable, Codable, Hashable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public static let sleep = Self(rawValue: "sleep")
        public static let shutdown = Self(rawValue: "shutdown")
        public static let restart = Self(rawValue: "restart")
        public static let logout = Self(rawValue: "logout")
        public static let terminate = Self(rawValue: "terminate")
    }

    public var kind: Kind
    public var deadline: Date

    public init(kind: Kind, deadline: Date) {
        self.kind = kind
        self.deadline = deadline
    }
}

/// One reading of the host's condition (R2). Every field has an "unknown" default, which is what a
/// missing key decodes to, so a reading from an older or partial source is always usable.
///
/// Equality ignores `observedAt`: equality drives deduplication, and re-reading an unchanged
/// condition must not count as a change.
public struct HydrangeaHostCondition: Sendable, Codable {
    public var power: HydrangeaPowerSource
    /// Percent, 0–100. Real sources round to whole points. Nil: no battery, or unreadable.
    public var batteryPercent: Double?
    /// The OS's estimate in minutes, set only while discharging. Nil: on AC, still estimating, or
    /// unknown.
    public var minutesRemaining: Double?
    public var lid: HydrangeaLidState
    public var thermal: HydrangeaThermalState
    public var lowPowerMode: Bool
    public var networkExpensive: Bool
    public var networkConstrained: Bool
    /// The node's data volume has less than `max(2 GiB, 1 %)` free.
    public var diskCriticallyLow: Bool
    public var pendingTransition: HydrangeaHostTransition?
    /// When the source read it, from the injected clock.
    public var observedAt: Date

    public init(
        power: HydrangeaPowerSource = .unknown, batteryPercent: Double? = nil,
        minutesRemaining: Double? = nil, lid: HydrangeaLidState = .none,
        thermal: HydrangeaThermalState = .nominal, lowPowerMode: Bool = false,
        networkExpensive: Bool = false, networkConstrained: Bool = false,
        diskCriticallyLow: Bool = false, pendingTransition: HydrangeaHostTransition? = nil,
        observedAt: Date = .distantPast
    ) {
        self.power = power
        self.batteryPercent = batteryPercent
        self.minutesRemaining = minutesRemaining
        self.lid = lid
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
        self.networkExpensive = networkExpensive
        self.networkConstrained = networkConstrained
        self.diskCriticallyLow = diskCriticallyLow
        self.pendingTransition = pendingTransition
        self.observedAt = observedAt
    }

    /// Every field at its unknown default: what a host without a source publishes, and what a
    /// drill wraps when the host supplied no real source.
    public static let unknown = HydrangeaHostCondition()

    private enum CodingKeys: String, CodingKey {
        case power, batteryPercent, minutesRemaining, lid, thermal, lowPowerMode
        case networkExpensive, networkConstrained, diskCriticallyLow, pendingTransition
        case observedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        power = try c.decodeIfPresent(HydrangeaPowerSource.self, forKey: .power) ?? .unknown
        batteryPercent = try c.decodeIfPresent(Double.self, forKey: .batteryPercent)
        minutesRemaining = try c.decodeIfPresent(Double.self, forKey: .minutesRemaining)
        lid = try c.decodeIfPresent(HydrangeaLidState.self, forKey: .lid) ?? .none
        thermal = try c.decodeIfPresent(HydrangeaThermalState.self, forKey: .thermal) ?? .nominal
        lowPowerMode = try c.decodeIfPresent(Bool.self, forKey: .lowPowerMode) ?? false
        networkExpensive = try c.decodeIfPresent(Bool.self, forKey: .networkExpensive) ?? false
        networkConstrained =
            try c.decodeIfPresent(Bool.self, forKey: .networkConstrained) ?? false
        diskCriticallyLow = try c.decodeIfPresent(Bool.self, forKey: .diskCriticallyLow) ?? false
        pendingTransition =
            try c.decodeIfPresent(HydrangeaHostTransition.self, forKey: .pendingTransition)
        observedAt = try c.decodeIfPresent(Date.self, forKey: .observedAt) ?? .distantPast
    }
}

extension HydrangeaHostCondition: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.power == rhs.power
            && lhs.batteryPercent == rhs.batteryPercent
            && lhs.minutesRemaining == rhs.minutesRemaining
            && lhs.lid == rhs.lid
            && lhs.thermal == rhs.thermal
            && lhs.lowPowerMode == rhs.lowPowerMode
            && lhs.networkExpensive == rhs.networkExpensive
            && lhs.networkConstrained == rhs.networkConstrained
            && lhs.diskCriticallyLow == rhs.diskCriticallyLow
            && lhs.pendingTransition == rhs.pendingTransition
    }
}

// MARK: - Sources

/// Where a node reads its host's condition (R2, R3). The host builds the source and hands it to the
/// node, so the node never polls the OS itself. A source reports raw state and filters nothing; it
/// only drops a reading equal to the one before it.
public protocol HydrangeaHostConditionSource: Sendable {
    /// The latest condition, read without waiting.
    func currentCondition() async -> HydrangeaHostCondition
    /// Yields the current value at once, then each change (deduplicated). Each call returns an
    /// independent stream; cancelling it stops that subscription only.
    func conditions() -> AsyncStream<HydrangeaHostCondition>
}

/// A source fed through `update(_:)`. Tests use it, a host that senses its condition some other way
/// (the Windows broker, an app-level shutdown notice) feeds it, and a drill harness wraps it.
public final class HydrangeaPushedHostConditionSource: HydrangeaHostConditionSource,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var latest: HydrangeaHostCondition
    private var subscribers: [UUID: AsyncStream<HydrangeaHostCondition>.Continuation] = [:]

    public init(_ initial: HydrangeaHostCondition = .unknown) {
        latest = initial
    }

    /// Records `condition` and yields it to every subscriber, unless it equals the latest reading.
    /// Returns whether it was a change.
    @discardableResult
    public func update(_ condition: HydrangeaHostCondition) -> Bool {
        let targets: [AsyncStream<HydrangeaHostCondition>.Continuation]? = lock.withLock {
            guard condition != latest else { return nil }
            latest = condition
            return Array(subscribers.values)
        }
        guard let targets else { return false }
        for continuation in targets { continuation.yield(condition) }
        return true
    }

    public func currentCondition() async -> HydrangeaHostCondition {
        lock.withLock { latest }
    }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: HydrangeaHostCondition.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        // Registration and the first yield happen under the lock, so no update can slip between
        // them and be lost.
        lock.withLock {
            subscribers[id] = continuation
            continuation.yield(latest)
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            lock.withLock { _ = subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Ends every subscription.
    public func finish() {
        let targets = lock.withLock {
            let targets = Array(subscribers.values)
            subscribers.removeAll()
            return targets
        }
        for continuation in targets { continuation.finish() }
    }
}

/// A source that never changes: it yields its one condition and finishes. What a drill wraps when
/// the host supplied no source, and what a phone, which never evacuates (R18), reports.
public struct HydrangeaStaticHostConditionSource: HydrangeaHostConditionSource {
    public let condition: HydrangeaHostCondition

    public init(_ condition: HydrangeaHostCondition = .unknown) {
        self.condition = condition
    }

    public func currentCondition() async -> HydrangeaHostCondition { condition }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> {
        AsyncStream { continuation in
            continuation.yield(condition)
            continuation.finish()
        }
    }
}
