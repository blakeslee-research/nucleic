import Foundation
import HydrangeaProtocol

// R4's trigger table (docs/AGENT_EVACUATION.md R4, R10, R16) as a pure function: the condition
// history (carried in `HydrangeaEvacuationTriggerState`), the settings (`HydrangeaEvacuationPolicy`)
// and the number of owned sessions go in; a decision with its explanation comes out. Nothing here
// reads a clock, starts a task or touches the node, so the whole table is pinned as a truth table
// and the drill's pure runner can play it.
//
// | Level      | Row                                                           |
// |------------|---------------------------------------------------------------|
// | Imminent   | shutdown / restart / logout / terminate announced             |
// |            | lid closed on battery (either order), when lidCloseOnBattery  |
// |            | is `evacuateThenSleep`                                        |
// |            | battery critical: <= 10 % or <= 10 min left, on battery       |
// |            | running on UPS                                                |
// |            | sleep announced, when `idleSleepTrigger` is on                |
// | Soon       | battery low: <= 20 % on battery                               |
// |            | thermal critical                                              |
// | Advisory   | AC lost (on battery above the thresholds), thermal serious,   |
// |            | Low Power Mode, expensive or constrained network, disk low    |
//
// Advisory never moves a session. A row that fires latches; it re-arms only on the spec's
// margins (see `rearms`), so a battery that hovers at a threshold fires once.

/// What a closed lid on battery power does (R10, R16 `lidCloseOnBattery`).
public struct HydrangeaLidClosePolicy: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Evacuate under the bridge, then let the Mac sleep (the default).
    public static let evacuateThenSleep = Self(rawValue: "evacuateThenSleep")
    /// Today's Smart Sleep behaviour: no evacuation.
    public static let keepWorking = Self(rawValue: "keepWorking")
    /// Sleep without evacuating; sessions wait.
    public static let pause = Self(rawValue: "pause")
}

/// R16's evacuation settings that the trigger table reads, plus the bridge. `auto` is off in the
/// first release; every threshold is a setting. Encoded only where it differs from the default, so
/// a configuration that never touched it encodes as it did before B3.
public struct HydrangeaEvacuationPolicy: Sendable, Codable, Equatable {
    /// Whether Soon and Imminent triggers start a run. Off by default (R16, §6): the table is
    /// still evaluated and explained, nothing moves.
    public var auto: Bool
    /// `nucleic.evacuation.batteryLowPercent`: Soon at or under this while on battery.
    public var batteryLowPercent: Double
    /// `nucleic.evacuation.batteryCriticalPercent`: Imminent at or under this while on battery.
    public var batteryCriticalPercent: Double
    /// Minutes left that also count as critical (R4: 10).
    public var criticalMinutesRemaining: Double
    /// The re-arm margin in points (R4: 5), shared with `HydrangeaBatteryBucket.riseMargin`.
    public var reArmMarginPercent: Double
    public var lidCloseOnBattery: HydrangeaLidClosePolicy
    /// `nucleic.evacuation.bridgeSeconds`: the longest the sleep bridge holds the Mac awake (R10).
    public var bridgeSeconds: Double
    /// `nucleic.evacuation.idleSleepTrigger`: evacuate on an announced sleep with the lid open.
    public var idleSleepTrigger: Bool
    /// Time kept back at an OS deadline for the commit of a move already under way (R14): no
    /// move starts inside the last `commitReserveSeconds`.
    public var commitReserveSeconds: Double

    public static let `default` = HydrangeaEvacuationPolicy()

    public init(
        auto: Bool = false, batteryLowPercent: Double = 20, batteryCriticalPercent: Double = 10,
        criticalMinutesRemaining: Double = 10,
        reArmMarginPercent: Double = HydrangeaBatteryBucket.riseMargin,
        lidCloseOnBattery: HydrangeaLidClosePolicy = .evacuateThenSleep,
        bridgeSeconds: Double = 90, idleSleepTrigger: Bool = false,
        commitReserveSeconds: Double = 3
    ) {
        self.auto = auto
        self.batteryLowPercent = batteryLowPercent
        self.batteryCriticalPercent = batteryCriticalPercent
        self.criticalMinutesRemaining = criticalMinutesRemaining
        self.reArmMarginPercent = reArmMarginPercent
        self.lidCloseOnBattery = lidCloseOnBattery
        self.bridgeSeconds = bridgeSeconds
        self.idleSleepTrigger = idleSleepTrigger
        self.commitReserveSeconds = commitReserveSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case auto, batteryLowPercent, batteryCriticalPercent, criticalMinutesRemaining
        case reArmMarginPercent, lidCloseOnBattery, bridgeSeconds, idleSleepTrigger
        case commitReserveSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HydrangeaEvacuationPolicy()
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? d.auto
        batteryLowPercent =
            try c.decodeIfPresent(Double.self, forKey: .batteryLowPercent) ?? d.batteryLowPercent
        batteryCriticalPercent =
            try c.decodeIfPresent(Double.self, forKey: .batteryCriticalPercent)
            ?? d.batteryCriticalPercent
        criticalMinutesRemaining =
            try c.decodeIfPresent(Double.self, forKey: .criticalMinutesRemaining)
            ?? d.criticalMinutesRemaining
        reArmMarginPercent =
            try c.decodeIfPresent(Double.self, forKey: .reArmMarginPercent) ?? d.reArmMarginPercent
        lidCloseOnBattery =
            try c.decodeIfPresent(HydrangeaLidClosePolicy.self, forKey: .lidCloseOnBattery)
            ?? d.lidCloseOnBattery
        bridgeSeconds = try c.decodeIfPresent(Double.self, forKey: .bridgeSeconds) ?? d.bridgeSeconds
        idleSleepTrigger =
            try c.decodeIfPresent(Bool.self, forKey: .idleSleepTrigger) ?? d.idleSleepTrigger
        commitReserveSeconds =
            try c.decodeIfPresent(Double.self, forKey: .commitReserveSeconds)
            ?? d.commitReserveSeconds
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let d = HydrangeaEvacuationPolicy()
        if auto != d.auto { try c.encode(auto, forKey: .auto) }
        if batteryLowPercent != d.batteryLowPercent {
            try c.encode(batteryLowPercent, forKey: .batteryLowPercent)
        }
        if batteryCriticalPercent != d.batteryCriticalPercent {
            try c.encode(batteryCriticalPercent, forKey: .batteryCriticalPercent)
        }
        if criticalMinutesRemaining != d.criticalMinutesRemaining {
            try c.encode(criticalMinutesRemaining, forKey: .criticalMinutesRemaining)
        }
        if reArmMarginPercent != d.reArmMarginPercent {
            try c.encode(reArmMarginPercent, forKey: .reArmMarginPercent)
        }
        if lidCloseOnBattery != d.lidCloseOnBattery {
            try c.encode(lidCloseOnBattery, forKey: .lidCloseOnBattery)
        }
        if bridgeSeconds != d.bridgeSeconds { try c.encode(bridgeSeconds, forKey: .bridgeSeconds) }
        if idleSleepTrigger != d.idleSleepTrigger {
            try c.encode(idleSleepTrigger, forKey: .idleSleepTrigger)
        }
        if commitReserveSeconds != d.commitReserveSeconds {
            try c.encode(commitReserveSeconds, forKey: .commitReserveSeconds)
        }
    }
}

/// How hard the trigger table presses (R4's Urgency column). Ordered, `none` lowest.
public enum HydrangeaEvacuationTriggerLevel: Int, Sendable, Codable, Comparable, CaseIterable {
    case none = 0
    case advisory = 1
    case soon = 2
    case imminent = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The urgency a run at this level carries; nil below Soon, which never moves a session.
    public var urgency: HydrangeaEvacuationUrgency? {
        switch self {
        case .soon: .soon
        case .imminent: .imminent
        case .none, .advisory: nil
        }
    }
}

/// One row of R4's table. Raw-string-backed so a diagnostic from a newer build decodes.
public struct HydrangeaEvacuationTriggerRow: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    // Imminent.
    public static let shutdownAnnounced = Self(rawValue: "shutdownAnnounced")
    public static let restartAnnounced = Self(rawValue: "restartAnnounced")
    public static let logoutAnnounced = Self(rawValue: "logoutAnnounced")
    public static let terminateAnnounced = Self(rawValue: "terminateAnnounced")
    public static let lidClosedOnBattery = Self(rawValue: "lidClosedOnBattery")
    public static let batteryCritical = Self(rawValue: "batteryCritical")
    public static let upsPower = Self(rawValue: "upsPower")
    public static let sleepAnnounced = Self(rawValue: "sleepAnnounced")
    // Soon.
    public static let batteryLow = Self(rawValue: "batteryLow")
    public static let thermalCritical = Self(rawValue: "thermalCritical")
    // Advisory.
    public static let acPowerLost = Self(rawValue: "acPowerLost")
    public static let thermalSerious = Self(rawValue: "thermalSerious")
    public static let lowPowerMode = Self(rawValue: "lowPowerMode")
    public static let networkCostly = Self(rawValue: "networkCostly")
    public static let diskCriticallyLow = Self(rawValue: "diskCriticallyLow")

    public var level: HydrangeaEvacuationTriggerLevel {
        switch self {
        case .shutdownAnnounced, .restartAnnounced, .logoutAnnounced, .terminateAnnounced,
            .lidClosedOnBattery, .batteryCritical, .upsPower, .sleepAnnounced:
            .imminent
        case .batteryLow, .thermalCritical:
            .soon
        case .acPowerLost, .thermalSerious, .lowPowerMode, .networkCostly, .diskCriticallyLow:
            .advisory
        default:
            .none
        }
    }

    /// Whether the row latches when it fires: a Soon or Imminent row does, so it fires once per
    /// episode. Advisory rows are plain standing facts.
    var latches: Bool { level >= .soon }

    /// Why the host is leaving, for the departure notice and the run's reason (R8).
    public var departureReason: HydrangeaDepartureReason {
        switch self {
        case .shutdownAnnounced: .shutdown
        case .restartAnnounced: .restart
        case .logoutAnnounced: .logout
        case .terminateAnnounced: .terminate
        case .sleepAnnounced, .lidClosedOnBattery: .sleep
        case .batteryCritical, .batteryLow: .lowBattery
        case .thermalCritical: .thermal
        case .upsPower: .ups
        default: .lowBattery
        }
    }

    /// The OS (or the pool) gives a hard deadline for these rows; the others only estimate one.
    var hasHardDeadline: Bool {
        switch self {
        case .shutdownAnnounced, .restartAnnounced, .logoutAnnounced, .terminateAnnounced,
            .sleepAnnounced, .lidClosedOnBattery:
            true
        default:
            false
        }
    }

    /// The row holds the Mac awake under the sleep bridge while the run goes (R10).
    var needsSleepBridge: Bool { self == .lidClosedOnBattery || self == .sleepAnnounced }
}

extension HydrangeaDepartureReason {
    /// Running on UPS power (R4): a UPS buys minutes, not hours.
    public static let ups = Self(rawValue: "ups")
}

/// The history the hysteresis needs: which rows fired and have not re-armed, and the last lid.
public struct HydrangeaEvacuationTriggerState: Sendable, Equatable {
    public var latched: Set<HydrangeaEvacuationTriggerRow> = []
    public var lastLid: HydrangeaLidState?

    public init(latched: Set<HydrangeaEvacuationTriggerRow> = [], lastLid: HydrangeaLidState? = nil) {
        self.latched = latched
        self.lastLid = lastLid
    }
}

/// What the table decided for one condition, with the explanation R19.5's trigger explainer shows.
public struct HydrangeaEvacuationTriggerDecision: Sendable, Codable, Equatable {
    public enum RowState: String, Sendable, Codable {
        /// The row's condition holds right now.
        case matched
        /// The row fired earlier, its condition no longer holds (or still does), and it has not
        /// re-armed: it keeps the level up and cannot fire again.
        case held
        /// A setting keeps the row from counting (`lidCloseOnBattery`, `idleSleepTrigger`,
        /// `auto`).
        case suppressed
    }

    public struct Entry: Sendable, Codable, Equatable {
        public var row: HydrangeaEvacuationTriggerRow
        public var state: RowState
        /// Which threshold matched, and for a held row what re-arms it.
        public var detail: String
    }

    public enum Action: Sendable, Codable, Equatable {
        /// Nothing to do.
        case none
        /// Advisory: prepare and change what this host advertises (R9); never move a session.
        case prepare
        /// Start a run at this urgency.
        case evacuate(HydrangeaEvacuationUrgency)
    }

    /// The strongest row standing, matched or held.
    public var level: HydrangeaEvacuationTriggerLevel
    public var action: Action
    /// Every row that matches, is held or is suppressed, strongest first.
    public var entries: [Entry]
    /// The rows that fired in this evaluation.
    public var fired: [HydrangeaEvacuationTriggerRow]
    /// Why the host is leaving, from the strongest fired row.
    public var reason: HydrangeaDepartureReason?
    /// When the host expects to be gone, on the node's clock.
    public var deadline: Date?
    /// The deadline is the OS's or the pool's, not an estimate: no move starts in its last
    /// `commitReserveSeconds`.
    public var deadlineIsHard: Bool
    /// The run goes under the R10 sleep bridge.
    public var bridge: Bool
    /// One line for the log and the explainer.
    public var explanation: String

    public var row: HydrangeaEvacuationTriggerRow? {
        entries.first { $0.state != .suppressed }?.row
    }
}

public enum HydrangeaEvacuationTriggers {
    /// Evaluates R4's table.
    ///
    /// - `state` is the history from the previous evaluation; the returned state carries this one.
    /// - `ownedSessions` is how many sessions this host owns: with none, a fired row is recorded
    ///   (it still latches) but starts nothing.
    /// - A row latches only while `policy.auto` is on, so turning `auto` on at 8 % battery
    ///   evacuates at once, while a run the user cancelled stays cancelled (the row stays latched).
    public static func evaluate(
        _ condition: HydrangeaHostCondition, state: HydrangeaEvacuationTriggerState,
        policy: HydrangeaEvacuationPolicy, ownedSessions: Int, now: Date
    ) -> (decision: HydrangeaEvacuationTriggerDecision, state: HydrangeaEvacuationTriggerState) {
        var next = state
        let lidOpened = state.lastLid == .closed && condition.lid == .open
        next.lastLid = condition.lid

        let matches = matches(of: condition, policy: policy)
        var entries: [HydrangeaEvacuationTriggerDecision.Entry] = []
        var fired: [HydrangeaEvacuationTriggerRow] = []

        // Re-arm first, so a row whose re-arm and match coincide (the lid opened while the battery
        // is still low) fires again, as R4 says.
        for row in state.latched.sorted(by: { $0.rawValue < $1.rawValue })
        where rearms(row, condition: condition, policy: policy, lidOpened: lidOpened) {
            next.latched.remove(row)
        }

        for (row, match) in matches.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            switch match {
            case .suppressed(let why):
                entries.append(.init(row: row, state: .suppressed, detail: why))
            case .holds(let detail):
                if next.latched.contains(row) {
                    entries.append(.init(
                        row: row, state: .matched,
                        detail: detail + "; already fired, " + rearmText(row, policy: policy)))
                } else if row.latches && !policy.auto {
                    // Counted, never fired: the table still explains itself with auto off.
                    entries.append(.init(
                        row: row, state: .matched, detail: detail + "; auto is off, not fired"))
                } else {
                    if row.latches {
                        next.latched.insert(row)
                        fired.append(row)
                    }
                    entries.append(.init(row: row, state: .matched, detail: detail))
                }
            }
        }
        // A latched row whose condition has cleared stays held until it re-arms.
        for row in next.latched where matches[row] == nil || matches[row]?.isSuppressed == true {
            entries.append(.init(
                row: row, state: .held, detail: "cleared; " + rearmText(row, policy: policy)))
        }

        entries.sort {
            if $0.row.level != $1.row.level { return $0.row.level > $1.row.level }
            return $0.row.rawValue < $1.row.rawValue
        }
        let standing = entries.filter { $0.state != .suppressed }.map(\.row.level).max() ?? .none

        // The strongest fired row drives the action; a fired row below Soon cannot exist.
        let strongest = fired.max { a, b in
            a.level != b.level ? a.level < b.level : a.rawValue > b.rawValue
        }
        var action = HydrangeaEvacuationTriggerDecision.Action.none
        if let strongest, let urgency = strongest.level.urgency, ownedSessions > 0 {
            action = .evacuate(urgency)
        } else if standing == .advisory {
            action = .prepare
        }

        let deadline = strongest.map {
            self.deadline(for: $0, condition: condition, policy: policy, now: now)
        }
        let decision = HydrangeaEvacuationTriggerDecision(
            level: standing, action: action, entries: entries, fired: fired.sorted {
                $0.rawValue < $1.rawValue
            },
            reason: strongest?.departureReason, deadline: deadline,
            deadlineIsHard: strongest?.hasHardDeadline ?? false,
            bridge: fired.contains { $0.needsSleepBridge },
            explanation: explanation(
                standing: standing, entries: entries, fired: fired, action: action,
                ownedSessions: ownedSessions))
        return (decision, next)
    }

    // MARK: Rows

    private enum Match {
        case holds(String)
        case suppressed(String)

        var isSuppressed: Bool {
            if case .suppressed = self { true } else { false }
        }
    }

    private static func matches(
        of condition: HydrangeaHostCondition, policy: HydrangeaEvacuationPolicy
    ) -> [HydrangeaEvacuationTriggerRow: Match] {
        var out: [HydrangeaEvacuationTriggerRow: Match] = [:]
        let onBattery = condition.power == .battery

        if let transition = condition.pendingTransition {
            switch transition.kind {
            case .shutdown: out[.shutdownAnnounced] = .holds("shutdown announced")
            case .restart: out[.restartAnnounced] = .holds("restart announced")
            case .logout: out[.logoutAnnounced] = .holds("logout announced")
            case .terminate: out[.terminateAnnounced] = .holds("runner termination announced")
            case .sleep:
                out[.sleepAnnounced] =
                    policy.idleSleepTrigger
                    ? .holds("sleep announced")
                    : .suppressed("idle sleep is not a trigger (idleSleepTrigger is off)")
            default: break
            }
        }

        if onBattery && condition.lid == .closed {
            out[.lidClosedOnBattery] =
                policy.lidCloseOnBattery == .evacuateThenSleep
                ? .holds("lid closed on battery")
                : .suppressed("lid closed on battery, lidCloseOnBattery is \(policy.lidCloseOnBattery.rawValue)")
        }

        if condition.power == .ups { out[.upsPower] = .holds("running on UPS power") }

        if onBattery {
            if let percent = condition.batteryPercent, percent <= policy.batteryCriticalPercent {
                out[.batteryCritical] = .holds(
                    "battery \(Self.format(percent)) % <= \(Self.format(policy.batteryCriticalPercent)) %")
            } else if let minutes = condition.minutesRemaining,
                minutes <= policy.criticalMinutesRemaining
            {
                out[.batteryCritical] = .holds(
                    "\(Self.format(minutes)) min left <= \(Self.format(policy.criticalMinutesRemaining)) min")
            }
            if let percent = condition.batteryPercent, percent <= policy.batteryLowPercent {
                out[.batteryLow] = .holds(
                    "battery \(Self.format(percent)) % <= \(Self.format(policy.batteryLowPercent)) %")
            }
            // AC lost, with the battery above both thresholds: the pre-staging row.
            if out[.batteryLow] == nil && out[.batteryCritical] == nil {
                out[.acPowerLost] = .holds("on battery power")
            }
        }

        if condition.thermal == .critical { out[.thermalCritical] = .holds("thermal critical") }
        if condition.thermal == .serious { out[.thermalSerious] = .holds("thermal serious") }
        if condition.lowPowerMode { out[.lowPowerMode] = .holds("Low Power Mode on") }
        if condition.networkExpensive || condition.networkConstrained {
            out[.networkCostly] = .holds("expensive or constrained network")
        }
        if condition.diskCriticallyLow { out[.diskCriticallyLow] = .holds("disk critically low") }
        return out
    }

    /// R4's re-arm rules: a battery trigger re-arms when the battery rises `reArmMarginPercent`
    /// above its threshold, AC returns, or the lid opens; the lid and UPS rows when their
    /// condition ends; an announcement when it is withdrawn; heat one step below.
    static func rearms(
        _ row: HydrangeaEvacuationTriggerRow, condition: HydrangeaHostCondition,
        policy: HydrangeaEvacuationPolicy, lidOpened: Bool
    ) -> Bool {
        let margin = policy.reArmMarginPercent
        let acReturned = condition.power != .battery
        switch row {
        case .batteryLow:
            let risen = condition.batteryPercent.map { $0 >= policy.batteryLowPercent + margin } ?? false
            return risen || acReturned || lidOpened
        case .batteryCritical:
            let percentClear =
                condition.batteryPercent.map { $0 >= policy.batteryCriticalPercent + margin } ?? false
            let minutesClear =
                condition.minutesRemaining.map { $0 >= policy.criticalMinutesRemaining + margin } ?? true
            return (percentClear && minutesClear) || acReturned || lidOpened
        case .lidClosedOnBattery:
            return condition.lid != .closed || acReturned
        case .upsPower:
            return condition.power != .ups
        case .thermalCritical:
            return condition.thermal != .critical && condition.thermal != .serious
        case .shutdownAnnounced:
            return condition.pendingTransition?.kind != .shutdown
        case .restartAnnounced:
            return condition.pendingTransition?.kind != .restart
        case .logoutAnnounced:
            return condition.pendingTransition?.kind != .logout
        case .terminateAnnounced:
            return condition.pendingTransition?.kind != .terminate
        case .sleepAnnounced:
            return condition.pendingTransition?.kind != .sleep
        default:
            return true
        }
    }

    private static func rearmText(
        _ row: HydrangeaEvacuationTriggerRow, policy: HydrangeaEvacuationPolicy
    ) -> String {
        let margin = policy.reArmMarginPercent
        switch row {
        case .batteryLow:
            return "re-arms at \(format(policy.batteryLowPercent + margin)) %, on AC, or when the lid opens"
        case .batteryCritical:
            return "re-arms at \(format(policy.batteryCriticalPercent + margin)) %, on AC, or when the lid opens"
        case .lidClosedOnBattery: return "re-arms when the lid opens or AC returns"
        case .upsPower: return "re-arms when UPS power ends"
        case .thermalCritical: return "re-arms when the heat drops below serious"
        default: return "re-arms when the announcement is withdrawn"
        }
    }

    // MARK: Deadlines and explanation

    /// When the host expects to be gone. Announced transitions carry the OS's own deadline; the
    /// rest estimate it from the battery's minutes, or from what a Soon or Imminent row implies.
    static func deadline(
        for row: HydrangeaEvacuationTriggerRow, condition: HydrangeaHostCondition,
        policy: HydrangeaEvacuationPolicy, now: Date
    ) -> Date {
        switch row {
        case .shutdownAnnounced, .restartAnnounced, .logoutAnnounced, .terminateAnnounced,
            .sleepAnnounced:
            return condition.pendingTransition?.deadline ?? now.addingTimeInterval(30)
        case .lidClosedOnBattery:
            return now.addingTimeInterval(policy.bridgeSeconds)
        case .upsPower:
            return now.addingTimeInterval((condition.minutesRemaining ?? 15) * 60)
        case .batteryCritical:
            return now.addingTimeInterval(max((condition.minutesRemaining ?? 5) * 60, 60))
        case .batteryLow:
            return now.addingTimeInterval((condition.minutesRemaining ?? 20) * 60)
        default:
            return now.addingTimeInterval(5 * 60)
        }
    }

    private static func explanation(
        standing: HydrangeaEvacuationTriggerLevel,
        entries: [HydrangeaEvacuationTriggerDecision.Entry],
        fired: [HydrangeaEvacuationTriggerRow],
        action: HydrangeaEvacuationTriggerDecision.Action, ownedSessions: Int
    ) -> String {
        guard !entries.isEmpty else { return "No trigger row matches." }
        let rows = entries.map { "\($0.row.rawValue) (\($0.state.rawValue): \($0.detail))" }
        let head: String
        switch action {
        case .evacuate(let urgency): head = "Evacuate (\(urgency.rawValue))"
        case .prepare: head = "Advisory: prepare only"
        case .none:
            if !fired.isEmpty && ownedSessions == 0 {
                head = "Fired, but the host owns no sessions"
            } else {
                head = standing == .none ? "Nothing to do" : "Standing, nothing new to do"
            }
        }
        return head + ": " + rows.joined(separator: "; ")
    }

    private static func format(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}
