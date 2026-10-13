import Foundation
import HydrangeaProtocol

// The R10 bridge (docs/AGENT_EVACUATION.md R10, R19.2): while a run goes on behalf of a closed lid
// or an announced sleep, the host keeps the Mac awake with a power assertion for at most
// `bridgeSeconds`, then lets it sleep. The assertion is a port the host supplies; on macOS it is
// `DarwinPowerAssertion` (IOPMAssertionCreateWithName, never pmset). A drill takes a simulated
// lease from the same code, so the timing, the aborts and the release are the real ones.
//
// Aborts, each releasing the assertion at once so the closed laptop sleeps:
// - thermal `serious` or worse (a closed laptop in a bag must not overheat);
// - critical battery (the same thresholds as R4's critical row);
// - the budget running out. A bridge is never extended.

/// What holds the Mac awake. The host adapts its platform's assertion to this; the node never
/// calls the OS itself.
public protocol HydrangeaPowerAssertionPort: Sendable {
    /// Takes the assertion. False when the OS refused: the bridge reports `unavailable` and the
    /// run goes on best effort inside whatever sleep window the OS gives.
    func take(reason: String) -> Bool
    /// Releases it. Idempotent.
    func release()
}

/// A lease that holds nothing: what a drill takes by default (R19.2), and what a test inspects.
public final class HydrangeaSimulatedPowerAssertion: HydrangeaPowerAssertionPort,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var held = false
    private var taken = 0
    private var released = 0
    private let refuse: Bool

    /// - Parameter refuse: Make `take` fail, as an OS that refuses the assertion would.
    public init(refuse: Bool = false) { self.refuse = refuse }

    public func take(reason: String) -> Bool {
        lock.withLock {
            guard !refuse else { return false }
            held = true
            taken += 1
            return true
        }
    }

    public func release() {
        lock.withLock {
            guard held else { return }
            held = false
            released += 1
        }
    }

    public var isHeld: Bool { lock.withLock { held } }
    public var takeCount: Int { lock.withLock { taken } }
    public var releaseCount: Int { lock.withLock { released } }
}

/// How a bridge ended.
public struct HydrangeaSleepBridgeReport: Sendable, Codable, Equatable {
    public struct Outcome: RawRepresentable, Sendable, Codable, Hashable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        /// The run finished inside the budget and the assertion was released.
        public static let completed = Self(rawValue: "completed")
        /// The budget ran out first.
        public static let expired = Self(rawValue: "expired")
        /// Thermal `serious` or worse.
        public static let thermal = Self(rawValue: "thermal")
        public static let batteryCritical = Self(rawValue: "batteryCritical")
        /// The port refused the assertion; nothing was held.
        public static let unavailable = Self(rawValue: "unavailable")

        /// The bridge gave up before the run finished, so the run stops starting moves.
        var isAbort: Bool { self != .completed }
    }

    public var evacuationID: HydrangeaEvacuationID
    public var takenAt: Date
    public var releasedAt: Date
    public var budgetSeconds: Double
    public var outcome: Outcome
    /// The lease was simulated: nothing real was held (R19.2).
    public var simulated: Bool
}

/// One bridge, for one run. Owned by the node's actor, which calls `begin`, `observe` and `end`;
/// the expiry timer reads the node's clock (R19.4).
final class HydrangeaSleepBridge: @unchecked Sendable {
    private let port: any HydrangeaPowerAssertionPort
    private let clock: HydrangeaNodeClock
    private let policy: HydrangeaEvacuationPolicy
    private let simulated: Bool
    private let evacuationID: HydrangeaEvacuationID
    private let onAbort: @Sendable (HydrangeaSleepBridgeReport.Outcome) -> Void

    private let lock = NSLock()
    private var held = false
    private var report: HydrangeaSleepBridgeReport?
    private var takenAt: Date?
    private var timer: Task<Void, Never>?

    init(
        port: any HydrangeaPowerAssertionPort, clock: HydrangeaNodeClock,
        policy: HydrangeaEvacuationPolicy, simulated: Bool, evacuationID: HydrangeaEvacuationID,
        onAbort: @escaping @Sendable (HydrangeaSleepBridgeReport.Outcome) -> Void
    ) {
        self.port = port
        self.clock = clock
        self.policy = policy
        self.simulated = simulated
        self.evacuationID = evacuationID
        self.onAbort = onAbort
    }

    var isHeld: Bool { lock.withLock { held } }
    var finished: HydrangeaSleepBridgeReport? { lock.withLock { report } }

    /// Takes the assertion and starts the budget. A condition that already calls for an abort
    /// takes nothing.
    func begin(condition: HydrangeaHostCondition?) {
        let start = clock.now()
        if let condition, let abort = abortReason(for: condition) {
            finish(abort, at: start, taken: false)
            onAbort(abort)
            return
        }
        guard port.take(reason: "Evacuating before sleep (\(evacuationID.rawValue))") else {
            finish(.unavailable, at: start, taken: false)
            return
        }
        lock.withLock {
            held = true
            takenAt = start
        }
        let budget = policy.bridgeSeconds
        let expiry = Task { [weak self, clock] in
            do { try await clock.sleep(.milliseconds(Int64((budget * 1000).rounded()))) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.abort(.expired)
        }
        lock.withLock { timer = expiry }
    }

    /// Cancels the budget timer. The timer's own abort and the node's calls race here.
    private func cancelTimer() {
        let pending = lock.withLock { () -> Task<Void, Never>? in
            defer { timer = nil }
            return timer
        }
        pending?.cancel()
    }

    /// Feeds a new reading: thermal serious or critical battery ends the bridge.
    func observe(_ condition: HydrangeaHostCondition) {
        guard isHeld, let abort = abortReason(for: condition) else { return }
        self.abort(abort)
    }

    /// The run is over: release and report `completed`, unless the bridge already ended.
    @discardableResult
    func end() -> HydrangeaSleepBridgeReport? {
        cancelTimer()
        if isHeld { finish(.completed, at: clock.now(), taken: true) }
        return finished
    }

    private func abort(_ outcome: HydrangeaSleepBridgeReport.Outcome) {
        guard isHeld, finish(outcome, at: clock.now(), taken: true) else { return }
        onAbort(outcome)
    }

    @discardableResult
    private func finish(
        _ outcome: HydrangeaSleepBridgeReport.Outcome, at instant: Date, taken: Bool
    ) -> Bool {
        cancelTimer()
        // Recorded once; a second call (the timer racing a thermal abort) changes nothing.
        let recorded = lock.withLock { () -> Bool in
            held = false
            guard report == nil else { return false }
            report = HydrangeaSleepBridgeReport(
                evacuationID: evacuationID, takenAt: takenAt ?? instant, releasedAt: instant,
                budgetSeconds: policy.bridgeSeconds, outcome: outcome, simulated: simulated)
            return true
        }
        if recorded && taken { port.release() }
        return recorded
    }

    private func abortReason(
        for condition: HydrangeaHostCondition
    ) -> HydrangeaSleepBridgeReport.Outcome? {
        if condition.thermal == .serious || condition.thermal == .critical { return .thermal }
        if condition.power == .battery {
            if let percent = condition.batteryPercent, percent <= policy.batteryCriticalPercent {
                return .batteryCritical
            }
            if let minutes = condition.minutesRemaining,
                minutes <= policy.criticalMinutesRemaining
            {
                return .batteryCritical
            }
        }
        return nil
    }
}
