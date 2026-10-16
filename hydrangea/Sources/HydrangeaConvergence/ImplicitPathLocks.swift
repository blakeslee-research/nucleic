import Foundation

/// What a lock authority answered a non-waiting acquire of one path (B5 phase 4).
public enum ImplicitLockOutcome: Sendable, Equatable {
    /// This device now holds the path (or already did).
    case granted
    /// Another holder has it: a session, or another device's implicit lock.
    case denied
    /// No authority answered. Treated as denied: an edit is never streamed on a lock the
    /// authority did not grant (fail closed, as every other lock path is).
    case unavailable
}

/// The lock engine as phase 4 uses it: the project's lock domain, this device's `user@<device>`
/// holder, no waiting. The node implements it over the same `HydrangeaLockManager` the sessions
/// use (this host is the authority) or the lock wire (another host is); tests over a real engine.
public protocol ImplicitLockPort: Sendable {
    /// Takes every path in `paths` that is free and reports each path's answer. A path held by
    /// someone else is `denied` and queues nothing.
    func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome]
    /// Gives `paths` back, unfenced: the "applied to checkout" gate (`ImplicitPathLocks.tick`)
    /// has already held the call until the lane's followers applied the path's last edit.
    func release(paths: [String]) async
}

/// Phase 4's implicit device-user locks (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.3).
///
/// A watcher change in a project root that is not an apply echo is a *device-user edit*. The
/// root lane streams it only while this device holds the path's lock, in the project's lock
/// domain, as `user@<device>`:
///
/// - **Take.** The first edit to a path asks the authority for it without waiting. Granted: the
///   edit streams, and every further edit refreshes the hold. Denied (or no authority): the edit
///   is *parked* — the capture leaves it out of the lane, the local version is copied aside, and
///   the path reports as parked. It is never applied to another root; the holder's own ops will
///   replace it here, the replica backing the local version up first.
/// - **Age.** A hold with no edit for `idle` (60 s) is released.
/// - **Gate.** A release carries a fence, the lane's `opSeq` when the hold ended; the lock goes
///   back to the authority only once every follower of the lane acked that op, so whoever is
///   granted the path next edits a copy that already has the last edit ("applied to checkout",
///   the lock-level form of the mesh ref lease's observed fence). `gateTimeout` bounds the wait
///   for a follower that never acks; the replica's backup-before-overwrite is what protects
///   anything it edited meanwhile.
/// - **Retry.** A parked path is asked for again each tick; once granted it is handed back to the
///   capture, which then streams the edit that was waiting.
///
/// Everything reads the clock it is given, so the node's virtual clock drives the drills.
public actor ImplicitPathLocks {
    public struct Configuration: Sendable, Equatable {
        /// No edit for this long releases a hold.
        public var idle: TimeInterval = 60
        /// The longest a release waits for followers to apply its fence.
        public var gateTimeout: TimeInterval = 30
        /// Parked paths are asked for at most this often.
        public var retryInterval: TimeInterval = 2

        public init(idle: TimeInterval = 60, gateTimeout: TimeInterval = 30, retryInterval: TimeInterval = 2) {
            self.idle = idle
            self.gateTimeout = gateTimeout
            self.retryInterval = retryInterval
        }
    }

    /// What `authorize` decided for a batch of changed paths.
    public struct Authorization: Sendable, Equatable {
        /// This device holds these: stream them.
        public var allowed: Set<String> = []
        /// Another holder has these (or no authority answered): leave them out of the lane.
        public var parked: Set<String> = []
    }

    public struct Status: Sendable, Equatable {
        public var held: Set<String>
        /// Paths with an edit waiting on someone else's lock.
        public var parked: Set<String>
        /// Holds whose idle time ran out, waiting for followers to apply their fence.
        public var releasing: Set<String>
        public var unavailable: Int
    }

    private struct Releasing {
        var fence: UInt64
        var since: Date
    }

    private let port: any ImplicitLockPort
    private let now: @Sendable () -> Date
    private let park: @Sendable (Set<String>) async -> Void
    private let configuration: Configuration
    private var held: [String: Date] = [:]
    private var parked: [String: Date] = [:]
    private var lastRetry: Date = .distantPast
    private var releasing: [String: Releasing] = [:]
    private var unavailable = 0
    private(set) var released = 0
    private(set) var gateTimeouts = 0

    /// `park` copies the local versions of newly parked paths aside; it is asked once per path
    /// per parking.
    public init(
        port: any ImplicitLockPort, now: @escaping @Sendable () -> Date,
        configuration: Configuration = .init(),
        park: @escaping @Sendable (Set<String>) async -> Void = { _ in }
    ) {
        self.port = port
        self.now = now
        self.configuration = configuration
        self.park = park
    }

    public var status: Status {
        Status(
            held: Set(held.keys), parked: Set(parked.keys), releasing: Set(releasing.keys),
            unavailable: unavailable)
    }

    /// The lane captured these changed paths: which of them may it stream.
    public func authorize(_ changed: Set<String>) async -> Authorization {
        var result = Authorization()
        let at = now()
        var wanted: [String] = []
        for path in changed.sorted() {
            if held[path] != nil {
                // A further edit: the hold continues, and an ending one is called off.
                held[path] = at
                releasing[path] = nil
                result.allowed.insert(path)
            } else {
                wanted.append(path)
            }
        }
        guard !wanted.isEmpty else { return result }
        let answers = await port.tryAcquire(paths: wanted)
        var newlyParked = Set<String>()
        for path in wanted {
            switch answers[path] ?? .unavailable {
            case .granted:
                held[path] = at
                parked[path] = nil
                result.allowed.insert(path)
            case .denied, .unavailable:
                if answers[path] != .denied { unavailable += 1 }
                if parked[path] == nil { newlyParked.insert(path) }
                parked[path] = at
                result.parked.insert(path)
            }
        }
        if !newlyParked.isEmpty { await park(newlyParked) }
        return result
    }

    /// One pass of the clock: holds idle for `idle` start releasing against `fence` (the lane's
    /// current `opSeq`), releases whose fence the followers applied (`fenceApplied`) or whose
    /// gate timed out go back to the authority, and parked paths are asked for again. Returns
    /// the parked paths this device was granted now: the capture should look at them again.
    @discardableResult
    public func tick(
        fence: UInt64, fenceApplied: @Sendable (UInt64) -> Bool
    ) async -> Set<String> {
        let at = now()
        for (path, last) in held
        where releasing[path] == nil && at.timeIntervalSince(last) >= configuration.idle {
            releasing[path] = Releasing(fence: fence, since: at)
        }
        var ready: [String] = []
        for (path, state) in releasing {
            if fenceApplied(state.fence) {
                ready.append(path)
            } else if at.timeIntervalSince(state.since) >= configuration.gateTimeout {
                gateTimeouts += 1
                ready.append(path)
            }
        }
        if !ready.isEmpty {
            ready.sort()
            for path in ready {
                held[path] = nil
                releasing[path] = nil
            }
            released += ready.count
            await port.release(paths: ready)
        }
        guard !parked.isEmpty, at.timeIntervalSince(lastRetry) >= configuration.retryInterval
        else { return [] }
        lastRetry = at
        let answers = await port.tryAcquire(paths: parked.keys.sorted())
        var granted = Set<String>()
        for path in parked.keys.sorted() where answers[path] == .granted {
            held[path] = at
            parked[path] = nil
            granted.insert(path)
        }
        return granted
    }

    /// The lane is gone (the project's root is no longer served): give everything back now.
    public func releaseAll() async {
        let paths = held.keys.sorted()
        held.removeAll()
        releasing.removeAll()
        parked.removeAll()
        guard !paths.isEmpty else { return }
        released += paths.count
        await port.release(paths: paths)
    }
}
