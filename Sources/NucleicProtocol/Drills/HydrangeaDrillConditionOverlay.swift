import Foundation

/// Simulated host-condition fields over time (AGENT_EVACUATION R19.2): an overlay, not a
/// replacement. A field the drill has not set has no value here, and the host's real value passes
/// through.
///
/// TODO(B1 HydrangeaHostCondition): `HydrangeaHostCondition` (R2) does not exist yet. When it
/// lands, add `apply(to condition:at:)` here, overriding the condition field by field from
/// `values(at:)` and folding `transition` into its `pendingTransition`. Until then the overlay is
/// observable only through `values(at:)`, and no node behaviour reads it.
public struct HydrangeaDrillConditionOverlay: Sendable, Equatable {
    public struct PendingTransition: Sendable, Equatable {
        public var kind: HydrangeaDrillTransition
        public var announcedAt: Date
        public var deadline: Date
    }

    private enum Entry: Sendable, Equatable {
        case fixed(HydrangeaDrillConditionValue)
        case ramp(from: Double, to: Double, start: Date, end: Date)
    }

    private var entries: [HydrangeaDrillConditionField: Entry] = [:]
    public private(set) var transition: PendingTransition?

    public init() {}

    public var isEmpty: Bool { entries.isEmpty && transition == nil }

    /// Whether anything is simulated. Peers must never plan a resuscitation from a departure that
    /// is only simulated (§6 question 11); until the R4 trigger function exists, any override
    /// counts.
    public var simulatesDeparture: Bool { !isEmpty }

    public var fields: Set<HydrangeaDrillConditionField> { Set(entries.keys) }

    public mutating func set(
        _ field: HydrangeaDrillConditionField, _ value: HydrangeaDrillConditionValue
    ) {
        entries[field] = .fixed(value)
    }

    public mutating func clear(_ field: HydrangeaDrillConditionField) {
        entries[field] = nil
    }

    public mutating func ramp(
        _ field: HydrangeaDrillConditionField, from: Double, to: Double, starting start: Date,
        over seconds: TimeInterval
    ) {
        entries[field] = .ramp(from: from, to: to, start: start, end: start + seconds)
    }

    public mutating func announce(_ kind: HydrangeaDrillTransition, at now: Date, deadline: Date) {
        transition = PendingTransition(kind: kind, announcedAt: now, deadline: deadline)
    }

    /// Drops every override and the announced transition (I4).
    public mutating func removeAll() {
        entries.removeAll()
        transition = nil
    }

    /// The simulated value of `field` at `date`, or nil when the real value passes through.
    public func value(
        of field: HydrangeaDrillConditionField, at date: Date
    ) -> HydrangeaDrillConditionValue? {
        switch entries[field] {
        case nil:
            return nil
        case .fixed(let value):
            return value
        case .ramp(let from, let to, let start, let end):
            let span = end.timeIntervalSince(start)
            let progress = min(max(date.timeIntervalSince(start) / span, 0), 1)
            return .number(from + (to - from) * progress)
        }
    }

    public func values(
        at date: Date
    ) -> [HydrangeaDrillConditionField: HydrangeaDrillConditionValue] {
        var values: [HydrangeaDrillConditionField: HydrangeaDrillConditionValue] = [:]
        for field in entries.keys {
            values[field] = value(of: field, at: date)
        }
        if values[.minutesRemaining] == nil, let derived = derivedMinutesRemaining(at: date) {
            values[.minutesRemaining] = .number(derived)
        }
        return values
    }

    /// Minutes remaining derived from a falling battery ramp's slope (R19.2), when the drill has
    /// not set them itself.
    public func derivedMinutesRemaining(at date: Date) -> Double? {
        guard case .ramp(let from, let to, let start, let end)? = entries[.batteryPercent],
              to < from, case .number(let percent)? = value(of: .batteryPercent, at: date)
        else { return nil }
        let percentPerMinute = (from - to) / (end.timeIntervalSince(start) / 60)
        return percent / percentPerMinute
    }

    /// The announced transition once its deadline has passed. A runner records it as having
    /// happened, and performs nothing (I2).
    public func transitionDue(at date: Date) -> PendingTransition? {
        guard let transition, date >= transition.deadline else { return nil }
        return transition
    }
}
