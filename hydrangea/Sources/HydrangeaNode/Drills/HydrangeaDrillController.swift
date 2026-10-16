import Foundation
import HydrangeaProtocol

/// A fault point in the node (docs/AGENT_EVACUATION.md R19.3). Armed only while a drill runs, and
/// consulted by the code path it names.
public enum HydrangeaDrillFaultPoint: Sendable, Equatable {
    /// Abort a move at this 2PC step.
    case cutAt(TransferDiagnostic.Status)
    /// This host, as a refuge, refuses an offer.
    case refugeRefuses(reason: String)
    /// This host, as a refuge, disappears mid-move.
    case refugeDeparts
    /// This session's turn will not stop, so R7 should end in `windDownFailed`.
    case windDownHangs(SessionID)
    /// Every mesh connection stays down without a goodbye until `until`, then reconnects.
    case blackout(until: Date)

    public enum Kind: Sendable, Hashable {
        case cutAt, refugeRefuses, refugeDeparts, windDownHangs, blackout
    }

    public var kind: Kind {
        switch self {
        case .cutAt: .cutAt
        case .refugeRefuses: .refugeRefuses
        case .refugeDeparts: .refugeDeparts
        case .windDownHangs: .windDownHangs
        case .blackout: .blackout
        }
    }

    /// The node fault point a scenario fault arms, or nil for a harness fault, which acts outside
    /// the node.
    public init?(_ fault: HydrangeaDrillScenario.Fault, drill: HydrangeaDrillID, now: Date) {
        switch fault.kind {
        case .cutAt:
            guard let step = fault.step,
                  let status = TransferDiagnostic.Status(rawValue: step.rawValue)
            else { return nil }
            self = .cutAt(status)
        case .refugeRefuses:
            self = .refugeRefuses(reason: fault.reason ?? "drill")
        case .refugeDeparts:
            self = .refugeDeparts
        case .windDownHangs:
            guard let session = fault.session else { return nil }
            self = .windDownHangs(
                HydrangeaDrillSessionNaming.sessionID(drill: drill, workload: session))
        case .blackout:
            self = .blackout(until: now + (fault.seconds ?? 0))
        case .crash, .processCrash, .relaunch, .freeze, .thaw, .partition, .heal, .degrade,
            .sigterm:
            return nil
        }
    }
}

/// One running drill: its identity, its hard expiry, and everything it has overridden or armed.
public struct HydrangeaDrillState: Sendable, Equatable {
    public let id: HydrangeaDrillID
    public let scenarioName: String?
    public let startedAt: Date
    public let expiresAt: Date
    public internal(set) var overlay = HydrangeaDrillConditionOverlay()
    public internal(set) var faults: [HydrangeaDrillFaultPoint] = []
}

/// How a drill ended. Run records persist, so the report survives every one of these (I4).
public enum HydrangeaDrillEnding: Sendable, Equatable {
    case stopped
    case expired
}

public enum HydrangeaDrillControllerError: Error, Sendable, Equatable {
    case alreadyRunning(HydrangeaDrillID)
    case notRunning
    case invalidExpiry(Double)
}

/// The node's drill seam (R19.3, R19.7): the running drill, its expiry, the simulated condition
/// overlay and the fault points.
///
/// A node holds `HydrangeaDrillController?`, built from `Configuration.drills`, and a production
/// path consults a fault point as `drills?.faultPoint(.cutAt)`: with drills off that is one nil
/// check (I6). With drills on and no drill running, the answer is nil as well, so a fault point
/// is only ever consulted while a drill runs.
///
/// Expiry is checked on every read, against the node's clock, so a drill whose deadline passed is
/// gone the next time anything looks, even if nothing stopped it (I4). Stop and expiry both drop
/// every override and fault; a relaunch drops them too, because none of this is persisted.
public final class HydrangeaDrillController: @unchecked Sendable {
    public let options: HydrangeaNode.DrillOptions
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var state: HydrangeaDrillState?
    private var ending: (HydrangeaDrillID, HydrangeaDrillEnding)?
    private var faultObservers: [UUID: @Sendable (HydrangeaDrillFaultPoint) -> Void] = [:]
    private var conditionObservers: [UUID: @Sendable () -> Void] = [:]

    /// Nil unless the host opted in (I6).
    public convenience init?(
        configuration: HydrangeaNode.Configuration,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        guard let options = configuration.drills else { return nil }
        self.init(options: options, now: now)
    }

    public init(options: HydrangeaNode.DrillOptions, now: @escaping @Sendable () -> Date) {
        self.options = options
        self.now = now
    }

    convenience init(options: HydrangeaNode.DrillOptions, clock: HydrangeaNodeClock) {
        self.init(options: options, now: clock.now)
    }

    /// The running drill, or nil when none is, or it has expired.
    public var current: HydrangeaDrillState? {
        lock.withLock { liveState() }
    }

    /// How the most recent drill ended, once it has.
    public var lastEnding: (id: HydrangeaDrillID, ending: HydrangeaDrillEnding)? {
        lock.withLock {
            _ = liveState()
            return ending.map { (id: $0.0, ending: $0.1) }
        }
    }

    @discardableResult
    public func start(
        id: HydrangeaDrillID = .generate(), scenarioName: String? = nil,
        expirySeconds: Double? = nil
    ) throws -> HydrangeaDrillState {
        let expiry = expirySeconds ?? options.defaultExpirySeconds
        guard expiry.isFinite, expiry > 0 else {
            throw HydrangeaDrillControllerError.invalidExpiry(expiry)
        }
        let drill = try lock.withLock {
            if let running = liveState() {
                throw HydrangeaDrillControllerError.alreadyRunning(running.id)
            }
            let started = now()
            let drill = HydrangeaDrillState(
                id: id, scenarioName: scenarioName, startedAt: started,
                expiresAt: started + expiry)
            state = drill
            ending = nil
            return drill
        }
        notifyConditionObservers()
        return drill
    }

    /// Ends the running drill, dropping every override and fault. Returns what was running.
    @discardableResult
    public func stop() -> HydrangeaDrillState? {
        let stopped: HydrangeaDrillState? = lock.withLock {
            guard let running = liveState() else { return nil }
            state = nil
            ending = (running.id, .stopped)
            return running
        }
        if stopped != nil { notifyConditionObservers() }
        return stopped
    }

    public func set(
        _ field: HydrangeaDrillConditionField, _ value: HydrangeaDrillConditionValue
    ) throws {
        try mutate { $0.overlay.set(field, value) }
        notifyConditionObservers()
    }

    public func clear(_ field: HydrangeaDrillConditionField) throws {
        try mutate { $0.overlay.clear(field) }
        notifyConditionObservers()
    }

    public func ramp(
        _ field: HydrangeaDrillConditionField, from: Double, to: Double, over seconds: TimeInterval
    ) throws {
        let start = now()
        try mutate { $0.overlay.ramp(field, from: from, to: to, starting: start, over: seconds) }
        notifyConditionObservers()
    }

    public func announce(
        _ transition: HydrangeaDrillTransition, deadlineIn seconds: TimeInterval
    ) throws {
        let announced = now()
        try mutate { $0.overlay.announce(transition, at: announced, deadline: announced + seconds) }
        notifyConditionObservers()
    }

    /// Arms a fault point, replacing any armed fault of the same kind. Observers hear about it
    /// once the fault is armed, outside the controller's lock.
    public func arm(_ fault: HydrangeaDrillFaultPoint) throws {
        try mutate { drill in
            drill.faults.removeAll { $0.kind == fault.kind }
            drill.faults.append(fault)
        }
        let observers = lock.withLock { Array(faultObservers.values) }
        for observer in observers { observer(fault) }
    }

    /// Calls `observer` each time a fault point is armed, so a fault that acts on live state (a
    /// blackout dropping connections) acts when it is armed rather than the next time something
    /// looks. Returns the call that removes the observer. Nothing is persisted: a relaunch has no
    /// observers and no faults.
    public func observeFaults(
        _ observer: @escaping @Sendable (HydrangeaDrillFaultPoint) -> Void
    ) -> @Sendable () -> Void {
        let id = UUID()
        lock.withLock { faultObservers[id] = observer }
        return { [weak self] in
            guard let self else { return }
            lock.withLock { faultObservers[id] = nil }
        }
    }

    /// Calls `observer` after anything that can change the simulated condition: a drill starting
    /// or stopping, and every `set`, `clear`, `ramp` and `announce`. It says only that something
    /// changed; the caller reads `current` again. A ramp moves with time and an expiry happens on
    /// a read, so neither calls it: a consumer that needs them polls while a drill runs (the
    /// simulated condition source does, once a second). Returns the call that removes the
    /// observer.
    public func observeConditions(
        _ observer: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        let id = UUID()
        lock.withLock { conditionObservers[id] = observer }
        return { [weak self] in
            guard let self else { return }
            lock.withLock { conditionObservers[id] = nil }
        }
    }

    private func notifyConditionObservers() {
        let observers = lock.withLock { Array(conditionObservers.values) }
        for observer in observers { observer() }
    }

    /// Takes `fault` out of the armed set if it is armed while a drill runs, and says whether it
    /// was. The check and the removal are one step, so a fault point that fires once fires once
    /// even when two callers reach it together.
    public func consume(_ fault: HydrangeaDrillFaultPoint) -> Bool {
        lock.withLock {
            guard var drill = liveState(), drill.faults.contains(fault) else { return false }
            drill.faults.removeAll { $0 == fault }
            state = drill
            return true
        }
    }

    public func disarm(_ kind: HydrangeaDrillFaultPoint.Kind) {
        try? mutate { $0.faults.removeAll { $0.kind == kind } }
    }

    /// The armed fault of this kind, only while a drill runs. A blackout whose end has passed is
    /// no longer armed.
    public func faultPoint(_ kind: HydrangeaDrillFaultPoint.Kind) -> HydrangeaDrillFaultPoint? {
        lock.withLock {
            guard let drill = liveState() else { return nil }
            let instant = now()
            return drill.faults.first { fault in
                guard fault.kind == kind else { return false }
                if case .blackout(let until) = fault { return instant < until }
                return true
            }
        }
    }

    /// Whether a blackout holds every mesh connection down right now.
    public var isBlackedOut: Bool { faultPoint(.blackout) != nil }

    /// When the running blackout ends, on the node's clock, or nil when none holds.
    public var blackoutDeadline: Date? {
        if case .blackout(let until)? = faultPoint(.blackout) { return until }
        return nil
    }

    private func mutate(_ change: (inout HydrangeaDrillState) -> Void) throws {
        try lock.withLock {
            guard var drill = liveState() else { throw HydrangeaDrillControllerError.notRunning }
            change(&drill)
            state = drill
        }
    }

    /// Call with the lock held. Drops an expired drill.
    private func liveState() -> HydrangeaDrillState? {
        guard let drill = state else { return nil }
        guard now() < drill.expiresAt else {
            state = nil
            ending = (drill.id, .expired)
            return nil
        }
        return drill
    }
}
