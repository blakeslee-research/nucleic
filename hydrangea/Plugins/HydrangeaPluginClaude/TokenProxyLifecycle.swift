import Foundation

// The ownership state machine behind a control container's shared token-proxy listener
// (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, A1). Portable and listener-agnostic so Linux runs its
// tests; the host's container registry drives it with the real ``ClaudeTokenProxy``.
//
// One slot per canonical socket path, in one of five phases:
//
//     stopped ──acquire──▶ starting ──bound──▶ listening ──last release──▶ stopping ──▶ (removed)
//        ▲                    │                    │                           │
//        │                 failed ◀────────────────┘ unhealthy (repair)        │
//        └──────────────── acquire (retry) ─────────────────────── waiter ◀────┘
//
// Every transition is installed synchronously on this actor before its first await, and carries the
// generation it was installed for; a completion that finds a different generation (or no slot)
// changes nothing. Concurrent acquisitions join the one start in flight and share its outcome. A
// stop is a task too, so an acquisition that arrives while a listener is stopping waits for the stop
// (and its cleanup) instead of binding over it. Teardown and stop-all retire the slot into a drain
// that waits for any bind still in flight, then stops whatever it bound; they also bump an epoch
// that every pending acquisition checks after each await, so a late completion never re-creates
// the entry they removed.
//
// "Has a lease" and "listener healthy" are separate questions: a slot keeps its leases across a
// failed or dead listener, and the next acquisition repairs it. The health check is the listener's
// own report (an active channel for this generation whose bound socket is still the file at the
// path), not the lease count.

/// The device and inode of a bound Unix socket, as `stat` reports them for its path, with its
/// status-change time (ns) so a reused inode number is not mistaken for the original file.
public struct TokenProxySocketIdentity: Hashable, Sendable, CustomStringConvertible {
    public var device: UInt64
    public var inode: UInt64
    public var changeTime: Int64

    public init(device: UInt64, inode: UInt64, changeTime: Int64 = 0) {
        self.device = device
        self.inode = inode
        self.changeTime = changeTime
    }

    public var description: String { "dev \(device) ino \(inode)" }
}

/// A listener's own report of whether it is serving.
public struct TokenProxyListenerProbe: Sendable, Equatable, CustomStringConvertible {
    /// Whether its listening channel is open.
    public var channelActive: Bool
    /// The socket it bound, recorded right after the bind.
    public var boundIdentity: TokenProxySocketIdentity?
    /// What is at its path now (nil: nothing, or not readable).
    public var pathIdentity: TokenProxySocketIdentity?

    public init(
        channelActive: Bool, boundIdentity: TokenProxySocketIdentity? = nil,
        pathIdentity: TokenProxySocketIdentity? = nil
    ) {
        self.channelActive = channelActive
        self.boundIdentity = boundIdentity
        self.pathIdentity = pathIdentity
    }

    /// Healthy means serving the socket this generation bound, still reachable at the path.
    public func isHealthy(for identity: TokenProxySocketIdentity) -> Bool {
        channelActive && boundIdentity == identity && pathIdentity == identity
    }

    public var description: String {
        "channel \(channelActive ? "active" : "inactive"), bound "
            + "\(boundIdentity.map(String.init(describing:)) ?? "none"), at path "
            + "\(pathIdentity.map(String.init(describing:)) ?? "none")"
    }
}

/// One physical listener the lifecycle owns. Start and stop are never called concurrently for one
/// listener: the lifecycle serializes them per path.
public protocol TokenProxyLifecycleListener: AnyObject, Sendable {
    /// Bind at `path` and return the bound socket's identity.
    func startListening(at path: String) async throws -> TokenProxySocketIdentity
    /// Close the listener and clean up its path. Returns only once the close and cleanup are done
    /// (including a bind still in flight). Idempotent.
    func stopListening() async
    /// The listener's current state.
    func probeListener() async -> TokenProxyListenerProbe
}

public enum TokenProxyListenerPhase: String, Sendable {
    case stopped, starting, listening, stopping, failed
}

public enum TokenProxyAcquireOutcome: Equatable, Sendable {
    /// Leased; the listener of `generation` was healthy when the lease was recorded.
    case leased(generation: UInt64)
    /// The start this acquisition made or joined failed.
    case failed(String)
    /// Teardown or stop-all ran while this acquisition was waiting.
    case invalidated
    /// The container already owns another path, or the path belongs to another container.
    case aliasConflict(String)

    public var isLeased: Bool {
        if case .leased = self { return true }
        return false
    }
}

public enum TokenProxyCloseReason: String, Sendable {
    case lastLease = "last lease released"
    case repair = "unhealthy listener replaced"
    case teardown
    case stopAll
}

/// How an acquisition was counted.
public enum TokenProxyLeaseKind: String, Sendable {
    /// The slot's first lease.
    case first
    /// Another lease on a listener that already had one.
    case reLease = "re-lease"
    /// A holder that was told its listener was down acquired again: its lease is reused, not added.
    case retry
}

/// What the lifecycle did, for the owner's log. Carries the listener generation throughout.
public enum TokenProxyLifecycleEvent<Route: Sendable>: Sendable {
    case leaseAcquired(
        container: String, route: Route, generation: UInt64, leases: Int, kind: TokenProxyLeaseKind)
    case leaseReleased(container: String, route: Route, generation: UInt64, leasesLeft: Int)
    case releaseUnmatched(container: String, route: Route, generation: UInt64?)
    case listenerOpen(
        container: String, path: String, generation: UInt64, identity: TokenProxySocketIdentity,
        route: Route?)
    case listenerReject(container: String, path: String, generation: UInt64, error: String)
    case listenerUnhealthy(
        container: String, path: String, generation: UInt64, probe: TokenProxyListenerProbe,
        leases: Int)
    case listenerClose(
        container: String, path: String, generation: UInt64, reason: TokenProxyCloseReason,
        phase: TokenProxyListenerPhase, leases: Int, route: Route?)
    case acquireInvalidated(container: String, path: String, route: Route)
    case aliasRejected(container: String, path: String, detail: String)
}

/// A slot's state, for diagnostics and tests.
public struct TokenProxyLifecycleSnapshot: Sendable, Equatable {
    public var container: String
    public var path: String
    public var phase: TokenProxyListenerPhase
    public var generation: UInt64
    public var identity: TokenProxySocketIdentity?
    public var leases: Int
    public var pendingAcquisitions: Int
    /// Leases whose holders were told the listener is down and are expected to acquire again.
    public var unacknowledgedLeases: Int
    public var failure: String?
}

public actor TokenProxyLifecycle<
    Listener: TokenProxyLifecycleListener, Route: Hashable & Sendable, Session: Hashable & Sendable
> {
    public typealias Event = TokenProxyLifecycleEvent<Route>

    private struct LeaseKey: Hashable {
        var route: Route
        var session: Session?
    }

    private enum Phase {
        case stopped
        case starting(Task<Result<TokenProxySocketIdentity, any Error>, Never>)
        case listening(TokenProxySocketIdentity)
        case stopping(Task<Void, Never>)
        case failed(String)

        var name: TokenProxyListenerPhase {
            switch self {
            case .stopped: .stopped
            case .starting: .starting
            case .listening: .listening
            case .stopping: .stopping
            case .failed: .failed
            }
        }
    }

    private struct Slot {
        let id: UInt64
        let owner: String
        /// The path as the first acquisition gave it; the listener binds this spelling.
        let path: String
        /// Strong for the slot's life, and captured by every transition and drain until its stop
        /// has finished: no handler of a live listener can outlive the proxy it calls.
        let listener: Listener
        var generation: UInt64 = 0
        var phase: Phase = .stopped
        var leases: [LeaseKey: Int] = [:]
        var pending: [LeaseKey: Int] = [:]
        var unacknowledged: [Route: Int] = [:]

        var leaseCount: Int { leases.values.reduce(0, +) }
        var isIdle: Bool { leases.isEmpty && pending.isEmpty }

        func leaseCount(_ route: Route) -> Int {
            leases.reduce(0) { $0 + ($1.key.route == route ? $1.value : 0) }
        }
    }

    private struct Reservation {
        let slotID: UInt64
        let key: LeaseKey
        /// Reuses a held lease the holder was told is dead, so nothing was reserved.
        let retry: Bool
    }

    private struct Ticket: Equatable {
        var global: UInt64
        var container: UInt64
    }

    private var slots: [String: Slot] = [:]
    private var ownedPaths: [String: String] = [:]
    private var drains: [String: (id: UInt64, task: Task<Void, Never>)] = [:]
    private var containerEpochs: [String: UInt64] = [:]
    private var globalEpoch: UInt64 = 0
    private var nextID: UInt64 = 0
    private var generationCounter: UInt64 = 0
    private let onEvent: @Sendable (Event) -> Void
    private let canonicalize: @Sendable (String) -> String

    public init(
        canonicalize: @escaping @Sendable (String) -> String = TokenProxyLifecycleDefaults.canonicalSocketPath,
        onEvent: @escaping @Sendable (Event) -> Void = { _ in }
    ) {
        self.canonicalize = canonicalize
        self.onEvent = onEvent
    }

    // MARK: - Leases

    /// Lease `container`'s listener at `path` for `route`, starting or repairing it as needed.
    /// `makeListener` runs at most once per slot; `onLease` runs on this actor when a new lease is
    /// counted (not for a retry that reuses one).
    public func acquire(
        container: String, path: String, route: Route, session: Session?,
        makeListener: @Sendable () -> Listener,
        onLease: @Sendable (Listener) -> Void
    ) async -> TokenProxyAcquireOutcome {
        let key = canonicalize(path)
        let ticket = ticket(for: container)
        let leaseKey = LeaseKey(route: route, session: session)
        var reservation: Reservation?
        while true {
            guard ticket == self.ticket(for: container) else {
                cancel(reservation, at: key)
                onEvent(.acquireInvalidated(container: container, path: path, route: route))
                return .invalidated
            }
            if let conflict = aliasConflict(container: container, key: key) {
                cancel(reservation, at: key)
                onEvent(.aliasRejected(container: container, path: path, detail: conflict))
                return .aliasConflict(conflict)
            }
            if let drain = drains[key] {
                await drain.task.value
                continue
            }
            if slots[key] == nil {
                nextID &+= 1
                slots[key] = Slot(id: nextID, owner: container, path: path, listener: makeListener())
                ownedPaths[container] = key
            }
            guard var slot = slots[key] else { continue }
            if reservation?.slotID != slot.id {
                let retry = (slot.unacknowledged[route] ?? 0) > 0 && (slot.leases[leaseKey] ?? 0) > 0
                if !retry { slot.pending[leaseKey, default: 0] += 1 }
                reservation = Reservation(slotID: slot.id, key: leaseKey, retry: retry)
                slots[key] = slot
            }
            switch slot.phase {
            case .starting(let task):
                if case .failure(let error) = await task.value {
                    // Every acquisition that joined this start shares its failure; a later one
                    // retries with a new generation.
                    cancel(reservation, at: key)
                    return .failed(Self.describe(error))
                }
            case .stopping(let task):
                await task.value
            case .listening(let identity):
                let generation = slot.generation
                let probe = await slot.listener.probeListener()
                guard ticket == self.ticket(for: container), let current = slots[key],
                    current.id == slot.id, current.generation == generation,
                    case .listening = current.phase
                else { continue }
                if probe.isHealthy(for: identity), let reservation {
                    return commit(reservation, at: key, onLease: onLease)
                }
                onEvent(.listenerUnhealthy(
                    container: container, path: current.path, generation: generation, probe: probe,
                    leases: current.leaseCount))
                beginStop(at: key, reason: .repair, route: nil)
            case .stopped, .failed:
                beginStart(at: key, route: route)
            }
        }
    }

    /// Release one lease. When it was the last, waits for the listener's stop and cleanup.
    public func release(
        container: String, route: Route, session: Session?,
        onRelease: @Sendable (Listener) -> Void
    ) async {
        guard let key = ownedPaths[container], var slot = slots[key] else {
            onEvent(.releaseUnmatched(container: container, route: route, generation: nil))
            return
        }
        let exact = LeaseKey(route: route, session: session)
        let matched: LeaseKey? =
            slot.leases[exact] != nil
            ? exact
            : slot.leases.keys.first { $0.route == route && $0.session == nil }
                ?? slot.leases.keys.first { $0.route == route }
        guard let matched, let count = slot.leases[matched] else {
            onEvent(.releaseUnmatched(container: container, route: route, generation: slot.generation))
            return
        }
        if count > 1 { slot.leases[matched] = count - 1 } else { slot.leases.removeValue(forKey: matched) }
        let held = slot.leaseCount(route)
        if let owed = slot.unacknowledged[route], owed > held {
            slot.unacknowledged[route] = held > 0 ? held : nil
        }
        slots[key] = slot
        onRelease(slot.listener)
        guard slot.isIdle else {
            onEvent(.leaseReleased(
                container: container, route: route, generation: slot.generation,
                leasesLeft: slot.leaseCount))
            return
        }
        await settle(at: key, route: route)?.value
    }

    /// Whether `container` holds a lease for `route` AND its listener is healthy now. A false answer
    /// for a held lease marks that lease unacknowledged: its holder forgets it and acquires again,
    /// and that acquisition reuses the lease instead of adding one.
    public func isActive(container: String, route: Route) async -> Bool {
        guard let key = ownedPaths[container], let slot = slots[key], slot.leaseCount(route) > 0 else {
            return false
        }
        if case .listening(let identity) = slot.phase {
            let generation = slot.generation
            let probe = await slot.listener.probeListener()
            if let current = slots[key], current.id == slot.id, current.generation == generation,
                case .listening = current.phase
            {
                if probe.isHealthy(for: identity) { return true }
                onEvent(.listenerUnhealthy(
                    container: container, path: current.path, generation: generation, probe: probe,
                    leases: current.leaseCount))
            }
        }
        guard var current = slots[key], current.id == slot.id else { return false }
        let held = current.leaseCount(route)
        guard held > 0 else { return false }
        current.unacknowledged[route] = min((current.unacknowledged[route] ?? 0) + 1, held)
        slots[key] = current
        return false
    }

    // MARK: - Teardown

    /// Drop `container`'s slot, invalidate its pending acquisitions, and wait until its listener
    /// (including a bind still in flight) has stopped and cleaned up.
    public func teardown(container: String) async {
        containerEpochs[container, default: 0] &+= 1
        guard let key = ownedPaths.removeValue(forKey: container) else { return }
        guard let slot = slots.removeValue(forKey: key) else {
            await drains[key]?.task.value
            return
        }
        await retire(slot, at: key, reason: .teardown).value
    }

    /// Drop every slot, invalidate every pending acquisition, and wait for every listener to stop.
    public func stopAll() async {
        globalEpoch &+= 1
        let all = slots.sorted { $0.key < $1.key }
        slots.removeAll()
        ownedPaths.removeAll()
        var retiring: [Task<Void, Never>] = []
        for (key, slot) in all { retiring.append(retire(slot, at: key, reason: .stopAll)) }
        for task in retiring { await task.value }
        for drain in drains.values { await drain.task.value }
    }

    // MARK: - Queries

    public func listener(for container: String) -> Listener? {
        ownedPaths[container].flatMap { slots[$0]?.listener }
    }

    /// The routes with a recorded lease (pending acquisitions do not count).
    public func leasedRoutes(for container: String) -> Set<Route> {
        guard let key = ownedPaths[container], let slot = slots[key] else { return [] }
        return Set(slot.leases.keys.map(\.route))
    }

    public func snapshot(for container: String) -> TokenProxyLifecycleSnapshot? {
        guard let key = ownedPaths[container], let slot = slots[key] else { return nil }
        var identity: TokenProxySocketIdentity?
        var failure: String?
        switch slot.phase {
        case .listening(let bound): identity = bound
        case .failed(let reason): failure = reason
        default: break
        }
        return TokenProxyLifecycleSnapshot(
            container: container, path: slot.path, phase: slot.phase.name,
            generation: slot.generation, identity: identity, leases: slot.leaseCount,
            pendingAcquisitions: slot.pending.values.reduce(0, +),
            unacknowledgedLeases: slot.unacknowledged.values.reduce(0, +), failure: failure)
    }

    /// Whether a retired listener is still stopping at `path`.
    public func isDraining(path: String) -> Bool { drains[canonicalize(path)] != nil }

    // MARK: - Transitions

    private func ticket(for container: String) -> Ticket {
        Ticket(global: globalEpoch, container: containerEpochs[container] ?? 0)
    }

    private func aliasConflict(container: String, key: String) -> String? {
        if let owned = ownedPaths[container], owned != key {
            return "container \(container) already owns \(owned)"
        }
        if let slot = slots[key], slot.owner != container {
            return "\(key) belongs to container \(slot.owner)"
        }
        return nil
    }

    private func beginStart(at key: String, route: Route) {
        guard var slot = slots[key] else { return }
        generationCounter &+= 1
        slot.generation = generationCounter
        let generation = slot.generation
        let slotID = slot.id
        let listener = slot.listener
        let path = slot.path
        let task = Task<Result<TokenProxySocketIdentity, any Error>, Never> {
            let result: Result<TokenProxySocketIdentity, any Error>
            do {
                result = .success(try await listener.startListening(at: path))
            } catch {
                result = .failure(error)
            }
            self.completeStart(
                at: key, slotID: slotID, generation: generation, route: route, result: result)
            return result
        }
        slot.phase = .starting(task)
        slots[key] = slot
    }

    private func completeStart(
        at key: String, slotID: UInt64, generation: UInt64, route: Route,
        result: Result<TokenProxySocketIdentity, any Error>
    ) {
        // A retired slot's drain stops whatever this start bound.
        guard var slot = slots[key], slot.id == slotID, slot.generation == generation,
            case .starting = slot.phase
        else { return }
        switch result {
        case .success(let identity):
            slot.phase = .listening(identity)
            onEvent(.listenerOpen(
                container: slot.owner, path: slot.path, generation: generation, identity: identity,
                route: route))
        case .failure(let error):
            slot.phase = .failed(Self.describe(error))
            onEvent(.listenerReject(
                container: slot.owner, path: slot.path, generation: generation,
                error: Self.describe(error)))
        }
        slots[key] = slot
        _ = settle(at: key, route: nil)
    }

    private func beginStop(at key: String, reason: TokenProxyCloseReason, route: Route?) {
        guard var slot = slots[key] else { return }
        onEvent(.listenerClose(
            container: slot.owner, path: slot.path, generation: slot.generation, reason: reason,
            phase: slot.phase.name, leases: slot.leaseCount, route: route))
        let generation = slot.generation
        let slotID = slot.id
        let listener = slot.listener
        let task = Task<Void, Never> {
            await listener.stopListening()
            self.completeStop(at: key, slotID: slotID, generation: generation)
        }
        slot.phase = .stopping(task)
        slots[key] = slot
    }

    private func completeStop(at key: String, slotID: UInt64, generation: UInt64) {
        guard var slot = slots[key], slot.id == slotID, slot.generation == generation,
            case .stopping = slot.phase
        else { return }
        if slot.isIdle {
            slots.removeValue(forKey: key)
            if ownedPaths[slot.owner] == key { ownedPaths.removeValue(forKey: slot.owner) }
        } else {
            // Leases were kept (a repair) or an acquisition waited: the next one starts afresh.
            slot.phase = .stopped
            slots[key] = slot
        }
    }

    /// Once a slot has no lease and no pending acquisition, stop or drop it. Returns what to wait for.
    private func settle(at key: String, route: Route?) -> Task<Void, Never>? {
        guard let slot = slots[key], slot.isIdle else { return nil }
        switch slot.phase {
        case .listening:
            beginStop(at: key, reason: .lastLease, route: route)
            if case .stopping(let task) = slots[key]?.phase { return task }
            return nil
        case .stopped, .failed:
            slots.removeValue(forKey: key)
            if ownedPaths[slot.owner] == key { ownedPaths.removeValue(forKey: slot.owner) }
            // A failed start may still hold a partial bind; stop it the same way as a live one.
            return retire(slot, at: key, reason: .lastLease, logged: false)
        case .starting, .stopping:
            // Their completion settles the slot.
            return nil
        }
    }

    private func cancel(_ reservation: Reservation?, at key: String) {
        guard let reservation, !reservation.retry, var slot = slots[key], slot.id == reservation.slotID
        else { return }
        if let count = slot.pending[reservation.key] {
            if count > 1 { slot.pending[reservation.key] = count - 1 } else {
                slot.pending.removeValue(forKey: reservation.key)
            }
        }
        slots[key] = slot
        _ = settle(at: key, route: nil)
    }

    private func commit(
        _ reservation: Reservation, at key: String, onLease: @Sendable (Listener) -> Void
    ) -> TokenProxyAcquireOutcome {
        guard var slot = slots[key] else { return .invalidated }
        let route = reservation.key.route
        let kind: TokenProxyLeaseKind
        if reservation.retry, let owed = slot.unacknowledged[route], owed > 0,
            (slot.leases[reservation.key] ?? 0) > 0
        {
            slot.unacknowledged[route] = owed > 1 ? owed - 1 : nil
            kind = .retry
        } else {
            if !reservation.retry, let count = slot.pending[reservation.key] {
                if count > 1 { slot.pending[reservation.key] = count - 1 } else {
                    slot.pending.removeValue(forKey: reservation.key)
                }
            }
            kind = slot.leases.isEmpty ? .first : .reLease
            slot.leases[reservation.key, default: 0] += 1
            onLease(slot.listener)
        }
        slots[key] = slot
        onEvent(.leaseAcquired(
            container: slot.owner, route: route, generation: slot.generation,
            leases: slot.leaseCount, kind: kind))
        return .leased(generation: slot.generation)
    }

    /// Move a removed slot into a drain: wait for its transition in flight (a bind or a stop), then
    /// stop its listener. A later acquisition of the same path waits for the drain.
    @discardableResult
    private func retire(
        _ slot: Slot, at key: String, reason: TokenProxyCloseReason, logged: Bool = true
    ) -> Task<Void, Never> {
        if logged {
            onEvent(.listenerClose(
                container: slot.owner, path: slot.path, generation: slot.generation, reason: reason,
                phase: slot.phase.name, leases: slot.leaseCount, route: nil))
        }
        let previous = drains[key]?.task
        var starting: Task<Result<TokenProxySocketIdentity, any Error>, Never>?
        var stopping: Task<Void, Never>?
        switch slot.phase {
        case .starting(let task): starting = task
        case .stopping(let task): stopping = task
        default: break
        }
        nextID &+= 1
        let drainID = nextID
        let listener = slot.listener
        let task = Task<Void, Never> {
            await previous?.value
            _ = await starting?.value
            await stopping?.value
            await listener.stopListening()
            self.finishDrain(at: key, id: drainID)
        }
        drains[key] = (drainID, task)
        return task
    }

    private func finishDrain(at key: String, id: UInt64) {
        if drains[key]?.id == id { drains.removeValue(forKey: key) }
    }

    private static func describe(_ error: any Error) -> String {
        String(describing: error)
    }
}

public enum TokenProxyLifecycleDefaults {
    /// One spelling per physical path: the parent directory's symlinks resolved and the path
    /// standardized, so `/tmp/x.sock` and `/private/tmp/x.sock` name one slot.
    @Sendable public static func canonicalSocketPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
    }
}
