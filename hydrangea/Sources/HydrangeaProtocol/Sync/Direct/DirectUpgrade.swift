import Foundation

/// Temporary opt-in tracing for the direct-upgrade handshake (set NUCLEIC_DIRECT_DEBUG=1).
enum DirectDebug {
    static let on = ProcessInfo.processInfo.environment["NUCLEIC_DIRECT_DEBUG"] == "1"
    static func log(_ s: String) {
        if on { FileHandle.standardError.write(Data("DIRECT: \(s)\n".utf8)) }
    }
}

/// The Hydrangea direct-path kill switch (SYNC_PROTOCOL §3.3): on by default; `NUCLEIC_DIRECT
/// =off` (env) or `nucleic.sync.direct = "off"` (defaults) forces relay-only — for debugging,
/// or networks where UDP probing is unwelcome. Mirrors `SyncTransportSetting`'s
/// env-then-defaults precedence.
public enum DirectPathSetting {
    public static let envKey = "NUCLEIC_DIRECT"
    public static let defaultsKey = "nucleic.sync.direct"

    public static func enabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let raw = environment[envKey] ?? defaults.string(forKey: defaultsKey)
        switch raw?.lowercased() {
        case "off", "0", "false", "no": return false
        default: return true
        }
    }

    /// Whether this build can carry the direct data path. The RUDP transport is pure POSIX
    /// UDP, so — unlike the earlier QUIC cut — every platform qualifies (Mac, iOS, and Linux
    /// `nucleicd` alike).
    public static var platformSupported: Bool { true }
}

/// One side's live punch attempt: the sockets, the gathered candidates, and the token we
/// advertised (which the peer echoes in punches and stamps on RUDP datagrams).
public struct DirectAttemptState: Sendable {
    public let sockets: DirectCandidateGatherer.Sockets
    public let candidates: [DirectCandidate]
    public let natClass: NATClass
    public let localToken: Data

    /// Open sockets, run STUN, gather everything one `directOffer`/`directAnswer` needs.
    public static func gather(stunServers: [String]? = nil) async -> DirectAttemptState? {
        guard let sockets = try? DirectCandidateGatherer.openSockets() else { return nil }
        let (candidates, natClass) = await DirectCandidateGatherer.gather(
            sockets: sockets, stunServers: stunServers)
        guard !candidates.isEmpty else {
            sockets.close()
            return nil
        }
        return DirectAttemptState(
            sockets: sockets, candidates: candidates, natClass: natClass,
            localToken: PunchWire.makeToken())
    }

    public var offer: DirectPunchOffer {
        DirectPunchOffer(candidates: candidates, natClass: natClass, token: localToken)
    }

    /// The socket for a given validated remote's family (its RUDP send socket).
    public func socket(for remote: UDPEndpoint) -> UDPSocket {
        remote.isIPv6 ? (sockets.v6 ?? sockets.v4) : sockets.v4
    }
}

extension Duration {
    /// Seconds as a `Double`, for outcome reports.
    var directSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Host side of one direct upgrade (SYNC_PROTOCOL §3.3), owned per relay connection. Replies
/// route back through the connection's sealed sender (the closures). Lifecycle:
/// `start(remoteOffer:)` → punch → `select(_:)` → RUDP over the live punched socket → `directGo`
/// → attach + verify + switch on the mux. No TLS, no port handoff: the punched socket keeps
/// carrying bytes, now as RUDP, and Noise stays the end-to-end security boundary above it.
///
/// Every attempt that gets past the token check ends in exactly one `onOutcome` report: a
/// decline, a verified (or failed) switch, a punch budget that lapsed with no `select`, or
/// `supersede()`. `cancel()` (connection teardown) ends it silently.
public actor DirectHostUpgrader {
    private let mux: MultipathFrameChannel
    private let sendAnswer: @Sendable (DirectPunchOffer) async -> Void
    private let sendGo: @Sendable () async -> Void
    private let sendDecline: @Sendable (String) async -> Void
    private let onOutcome: (@Sendable (DirectAttemptOutcome) -> Void)?
    private let attempt: Int
    private let punchBudget: Duration

    private var state: DirectAttemptState?
    private var clientToken: Data?
    private var remoteOffer: DirectPunchOffer?
    /// The client source we validated, keyed by address family (v6 → true). The client's
    /// `select` names which of *our* candidates it chose, so we must reply on the same family
    /// — a machine can validate both a v4 and a v6 pair, and the two ends must agree on one.
    private var validatedByFamily: [Bool: UDPEndpoint] = [:]
    private var engine: PunchEngine?
    private var engineTask: Task<Void, Never>?
    /// Set when `select` begins: from then on the punched socket belongs to the switch.
    private var selecting = false
    private var finished = false
    private let clock = ContinuousClock()
    private var startedAt: ContinuousClock.Instant?

    public init(
        mux: MultipathFrameChannel,
        attempt: Int = 1,
        punchBudget: Duration = .seconds(20),
        sendAnswer: @escaping @Sendable (DirectPunchOffer) async -> Void,
        sendGo: @escaping @Sendable () async -> Void,
        sendDecline: @escaping @Sendable (String) async -> Void,
        onOutcome: (@Sendable (DirectAttemptOutcome) -> Void)? = nil
    ) {
        self.mux = mux
        self.attempt = attempt
        self.punchBudget = punchBudget
        self.sendAnswer = sendAnswer
        self.sendGo = sendGo
        self.sendDecline = sendDecline
        self.onOutcome = onOutcome
    }

    /// Whether this attempt has ended (reported, cancelled, or switched).
    public var isFinished: Bool { finished }

    public func start(remoteOffer: DirectPunchOffer) async {
        // The client's token is stamped on every probe and RUDP datagram; one that is not `PunchWire.tokenLength` bytes
        // is a malformed offer, declined before any socket is opened.
        guard remoteOffer.token.count == PunchWire.tokenLength else {
            await sendDecline("malformed direct offer")
            return
        }
        guard !finished, state == nil, startedAt == nil else {
            await sendDecline("direct attempt already in flight")
            return
        }
        startedAt = clock.now
        self.remoteOffer = remoteOffer
        guard let gathered = await DirectAttemptState.gather() else {
            await end(.noLocalCandidates, decline: "no direct candidates on this host", local: nil)
            return
        }
        guard !finished else {
            // Superseded or cancelled while STUN ran.
            gathered.sockets.close()
            return
        }
        guard punchWorthAttempting(local: gathered.natClass, remote: remoteOffer.natClass) else {
            gathered.sockets.close()
            await end(.bothSymmetric, decline: "both ends behind symmetric NAT", local: gathered)
            return
        }
        state = gathered
        clientToken = remoteOffer.token
        await sendAnswer(gathered.offer)

        // Punch toward the client's candidates. The first working remote (round-trip OR just
        // inbound — either proves a reachable return address) becomes our RUDP peer.
        let engine = PunchEngine(
            sockets: gathered.sockets, localToken: gathered.localToken,
            remoteToken: remoteOffer.token, remoteCandidates: remoteOffer.candidates)
        self.engine = engine
        let budget = punchBudget
        engineTask = Task { [weak self] in
            for await update in await engine.run(budget: budget) {
                await self?.noteValidated(update.endpoint)
            }
            await self?.punchEnded()
        }
    }

    private func noteValidated(_ endpoint: UDPEndpoint) {
        if validatedByFamily[endpoint.isIPv6] == nil { validatedByFamily[endpoint.isIPv6] = endpoint }
    }

    /// The punch budget lapsed. Unless the client selected meanwhile, nothing more is coming:
    /// release the sockets and report whether any of its probes reached us. No decline is
    /// sent; the client has already given up on its own, shorter budget.
    private func punchEnded() async {
        guard !finished, !selecting else { return }
        await end(.noSelect(heardPeer: !validatedByFamily.isEmpty), decline: nil, local: state)
    }

    public func select(_ selected: DirectSelect) async {
        guard !finished, !selecting, let state, let clientToken else {
            await sendDecline("no direct attempt to select")
            return
        }
        selecting = true
        // Reply on the family the client selected: it validated one of our candidates, and its
        // RUDP will run on that family's socket, so ours must too.
        let selectedIsV6 = selected.ip.contains(":")
        let fallback: UDPEndpoint = selectedIsV6
            ? .v6(ip: selected.ip, port: selected.port) : .v4(ip: selected.ip, port: selected.port)
        let remote = validatedByFamily[selectedIsV6]
            ?? validatedByFamily[!selectedIsV6] ?? fallback
        DirectDebug.log("host.select selectedIsV6=\(selectedIsV6) validated=\(validatedByFamily.values.map(\.description)) using=\(remote.description)")
        // Stop punching before RUDP adopts the socket — one reader per socket. `stop()` is
        // what actually halts the engine's receive loop (cancelling `engineTask` alone
        // wouldn't; see `PunchEngine.stop`).
        await engine?.stop()
        engineTask?.cancel()
        engine = nil
        engineTask = nil

        let rudp = RUDPFrameChannel(
            socket: state.socket(for: remote), remote: remote,
            sendToken: clientToken, recvToken: state.localToken)
        mux.attachDirect(rudp)
        await sendGo()
        let switched = await mux.verifyAndSwitch()
        DirectDebug.log("host.select verifyAndSwitch → \(switched)")
        if switched {
            report(
                .direct(DirectAttemptOutcome.kind(of: remote, among: remoteOffer?.candidates ?? [])),
                local: state)
            // The socket now belongs to the RUDP channel on the mux; leave it open.
            await finish(decline: nil, closeSockets: false)
        } else {
            report(.failed(.verifyFailed), local: state)
            await finish(decline: "direct path failed verification", closeSockets: true)
        }
    }

    private func end(
        _ failure: DirectAttemptOutcome.Failure, decline: String?, local: DirectAttemptState?
    ) async {
        guard !finished else { return }
        report(.failed(failure), local: local)
        await finish(decline: decline, closeSockets: true)
    }

    private func report(_ result: DirectAttemptOutcome.Result, local: DirectAttemptState?) {
        guard !finished, let onOutcome else { return }
        let elapsed = startedAt.map { clock.now - $0 } ?? .zero
        onOutcome(DirectAttemptOutcome(
            role: .host, attempt: attempt,
            elapsedSeconds: elapsed.directSeconds,
            localNAT: local?.natClass, remoteNAT: remoteOffer?.natClass,
            localCandidates: local.map { DirectCandidateCounts($0.candidates) },
            remoteCandidates: remoteOffer.map { DirectCandidateCounts($0.candidates) },
            result: result))
    }

    private func finish(decline: String?, closeSockets: Bool) async {
        guard !finished else { return }
        finished = true
        await engine?.stop()
        engineTask?.cancel()
        engine = nil
        engineTask = nil
        if closeSockets { state?.sockets.close() }
        state = nil
        if let decline { await sendDecline(decline) }
    }

    /// A newer offer on the same connection replaces this attempt (the client only re-offers
    /// after abandoning its previous one, or after a failback). Reported, then released. An
    /// attempt already switching is left alone: the caller only supersedes when the mux can
    /// take a new leg, which a switching attempt prevents.
    public func supersede() async {
        guard !finished, !selecting else { return }
        await end(.superseded, decline: nil, local: state)
    }

    /// Connection teardown: end silently. Sockets a switch handed to the mux are the mux's to
    /// close.
    public func cancel() async {
        await finish(decline: nil, closeSockets: !selecting)
    }
}

/// Client side of one direct upgrade, owned per relay session. Lifecycle: `makeOffer()`
/// (send as `directOffer`) → `answer(_:)` (host's candidates: punch until a round trip) →
/// returns the winner to send as `directSelect` → `go()` (RUDP over the punched socket,
/// attach + verify + switch).
public actor DirectClientUpgrader {
    private let mux: MultipathFrameChannel
    private var state: DirectAttemptState?
    private var hostToken: Data?
    private var engine: PunchEngine?
    private var winner: UDPEndpoint?
    private var finished = false

    /// What this attempt learned, for its `DirectAttemptOutcome` (see `report`).
    private var localNAT: NATClass?
    private var localCounts: DirectCandidateCounts?
    private var hostOffer: DirectPunchOffer?
    /// Why `answer` returned nil, when it did.
    private(set) var punchFailure: DirectAttemptOutcome.Failure?

    public init(mux: MultipathFrameChannel) {
        self.mux = mux
    }

    public func makeOffer() async -> DirectPunchOffer? {
        guard !finished, state == nil, mux.canAttachDirect else { return nil }
        guard let gathered = await DirectAttemptState.gather() else { return nil }
        state = gathered
        localNAT = gathered.natClass
        localCounts = DirectCandidateCounts(gathered.candidates)
        return gathered.offer
    }

    /// Punch the host's candidates until a round trip proves one. Returns the candidate to
    /// `directSelect` (nil ⇒ the attempt failed; caller backs off on relay).
    public func answer(_ hostOffer: DirectPunchOffer, budget: Duration = .seconds(12)) async -> DirectSelect? {
        guard !finished, let state, winner == nil else { return nil }
        self.hostOffer = hostOffer
        // The host's token, stamped on every probe and RUDP datagram: a wrong length is a malformed answer, abandoned
        // like any failed attempt (the session stays on the relay).
        guard hostOffer.token.count == PunchWire.tokenLength else {
            punchFailure = .malformedPeerOffer
            await abandon()
            return nil
        }
        guard punchWorthAttempting(local: state.natClass, remote: hostOffer.natClass) else {
            punchFailure = .bothSymmetric
            await abandon()
            return nil
        }
        hostToken = hostOffer.token

        let engine = PunchEngine(
            sockets: state.sockets, localToken: state.localToken,
            remoteToken: hostOffer.token, remoteCandidates: hostOffer.candidates)
        self.engine = engine
        var validated: UDPEndpoint?
        for await update in await engine.run(budget: budget) where update.roundTrip {
            validated = update.endpoint
            break
        }
        guard let validated else {
            punchFailure = .noRoundTrip
            await abandon()
            return nil
        }
        winner = validated
        return DirectSelect(endpoint: validated)
    }

    /// The host is ready: build RUDP over the punched socket to the winner, attach + verify +
    /// switch. Returns whether the session now rides direct.
    public func go() async -> Bool {
        guard !finished, let state, let winner, let hostToken else { return false }
        // Halt the punch engine before RUDP adopts the socket (see `PunchEngine.stop`).
        await engine?.stop()
        engine = nil
        DirectDebug.log("client.go winner=\(winner.description)")
        let rudp = RUDPFrameChannel(
            socket: state.socket(for: winner), remote: winner,
            sendToken: hostToken, recvToken: state.localToken)
        mux.attachDirect(rudp)
        let switched = await mux.verifyAndSwitch()
        DirectDebug.log("client.go verifyAndSwitch → \(switched)")
        finished = true
        if !switched { state.sockets.close() }
        self.state = nil
        return switched
    }

    public func abandon() async {
        guard !finished else { return }
        finished = true
        await engine?.stop()
        engine = nil
        state?.sockets.close()
        state = nil
    }

    /// The outcome of this attempt as the client saw it.
    func report(
        attempt: Int, elapsed: Duration, result: DirectAttemptOutcome.Result
    ) -> DirectAttemptOutcome {
        var result = result
        if case .direct = result, let winner {
            result = .direct(DirectAttemptOutcome.kind(of: winner, among: hostOffer?.candidates ?? []))
        }
        return DirectAttemptOutcome(
            role: .client, attempt: attempt, elapsedSeconds: elapsed.directSeconds,
            localNAT: localNAT, remoteNAT: hostOffer?.natClass,
            localCandidates: localCounts,
            remoteCandidates: hostOffer.map { DirectCandidateCounts($0.candidates) },
            result: result)
    }
}

/// The host's direct-path replies, decoupled from any one event-stream shape so the Mac peer
/// client and the iPhone's `HostConnection` can both feed it: the consumer awaits
/// `next(timeout:)`, the connection's event loop calls `deliver(_:)`.
public final class DirectReplyBox: @unchecked Sendable {
    public enum HostReply: Sendable {
        case answer(DirectPunchOffer)
        case go
        case decline(String)
    }

    private let lock = NSLock()
    private var buffer: [HostReply] = []
    private var waiter: CheckedContinuation<HostReply?, Never>?
    private var finished = false

    public init() {}

    public func deliver(_ reply: HostReply) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: reply)
            return
        }
        buffer.append(reply)
        lock.unlock()
    }

    public func finish() {
        lock.lock()
        finished = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    /// Drop replies nobody is waiting for. A late reply to an abandoned attempt (a decline
    /// that crossed our give-up) would otherwise be read as the next attempt's answer.
    public func discardPending() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
    }

    /// Whether `finish()` has been called (the session is tearing down).
    public var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    public func next(timeout: Duration) async -> HostReply? {
        await withCheckedContinuation { (cont: CheckedContinuation<HostReply?, Never>) in
            lock.lock()
            if !buffer.isEmpty {
                let first = buffer.removeFirst()
                lock.unlock()
                cont.resume(returning: first)
                return
            }
            if finished {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            waiter = cont
            lock.unlock()
            Task { [weak self] in
                try? await ContinuousClock().sleep(for: timeout)
                self?.timeoutWaiter()
            }
        }
    }

    private func timeoutWaiter() {
        lock.lock()
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }
}

/// A nudge for a session-long upgrade driver: the owner calls `poke()` when the network path
/// changes, so a session on the relay tries direct again soon instead of waiting out its
/// backoff (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §2.4, D2).
public final class DirectUpgradeTrigger: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var waiter: (id: UInt64, continuation: CheckedContinuation<Bool, Never>)?
    private var nextID: UInt64 = 0

    public init() {}

    public func poke() {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.continuation.resume(returning: true)
            return
        }
        pending = true
        lock.unlock()
    }

    /// Wait up to `duration`. True when poked (or a poke was already pending), false when the
    /// time ran out or the task was cancelled.
    public func wait(for duration: Duration) async -> Bool {
        let id: UInt64 = lock.withLock {
            nextID &+= 1
            return nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if pending {
                    pending = false
                    lock.unlock()
                    cont.resume(returning: true)
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    cont.resume(returning: false)
                    return
                }
                waiter = (id, cont)
                lock.unlock()
                Task { [weak self] in
                    try? await ContinuousClock().sleep(for: duration)
                    self?.expire(id)
                }
            }
        } onCancel: {
            expire(id)
        }
    }

    private func expire(_ id: UInt64) {
        lock.lock()
        guard let waiter, waiter.id == id else {
            lock.unlock()
            return
        }
        self.waiter = nil
        lock.unlock()
        waiter.continuation.resume(returning: false)
    }
}

/// When a session-long driver tries again (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §2.4, D2).
public struct DirectRetrySchedule: Sendable, Equatable {
    /// Failures in a row that retry after `quickDelay`; later failures back off from
    /// `slowDelay`, doubling up to `slowCeiling`.
    public var quickAttempts: Int
    public var quickDelay: Duration
    public var slowDelay: Duration
    public var slowCeiling: Duration
    /// After a poke, how long to let the network settle before the next attempt.
    public var settleAfterPoke: Duration
    /// While riding direct, how often to check whether the mux fell back to the relay.
    public var directPoll: Duration
    /// A direct path that lasts less than this counts as a failure for backoff, so a path
    /// that keeps dying is not re-punched on every poll.
    public var minimumHealthyDirect: Duration

    public init(
        quickAttempts: Int = 3,
        quickDelay: Duration = .seconds(60),
        slowDelay: Duration = .seconds(600),
        slowCeiling: Duration = .seconds(3600),
        settleAfterPoke: Duration = .seconds(2),
        directPoll: Duration = .seconds(30),
        minimumHealthyDirect: Duration = .seconds(120)
    ) {
        self.quickAttempts = quickAttempts
        self.quickDelay = quickDelay
        self.slowDelay = slowDelay
        self.slowCeiling = slowCeiling
        self.settleAfterPoke = settleAfterPoke
        self.directPoll = directPoll
        self.minimumHealthyDirect = minimumHealthyDirect
    }

    /// The wait after `failures` failures in a row (1-based).
    public func delay(afterFailures failures: Int) -> Duration {
        guard failures >= quickAttempts else { return quickDelay }
        var delay = slowDelay
        var step = failures - quickAttempts
        while step > 0, delay < slowCeiling {
            delay = delay * 2
            step -= 1
        }
        return min(delay, slowCeiling)
    }
}

/// The client-side upgrade session driver: offer → punch on answer → select → dial on go →
/// switch. Runs beside the session's event loop; a live session is never blocked on it, and
/// every failure just leaves the session on relay as it was.
public enum DirectUpgradeDriver {
    /// A bounded run: up to `attempts` attempts, returning at the first switch. Kept for
    /// callers and tests that want a single upgrade; sessions use `runForSession`.
    public static func run(
        mux: MultipathFrameChannel,
        attempts: Int = 3,
        retryDelay: Duration = .seconds(60),
        replyTimeout: Duration = .seconds(20),
        replies: DirectReplyBox,
        send: @escaping @Sendable (ClientMsg) async -> Void
    ) async -> Bool {
        var attempt = 0
        while attempt < attempts, !Task.isCancelled, mux.canAttachDirect {
            attempt += 1
            let outcome = await self.attempt(
                number: attempt, mux: mux, replyTimeout: replyTimeout, replies: replies, send: send)
            if outcome.succeeded { return true }
            if outcome.result == .failed(.noLocalCandidates) { return false }
            guard !Task.isCancelled else { return false }
            try? await Task.sleep(for: retryDelay)
        }
        return false
    }

    /// The session-long driver: keeps trying while the session lives and rides the relay, on
    /// `schedule`, and starts again after a failback from direct. `trigger.poke()` (a network
    /// path change) cuts a backoff short. Every attempt is reported to `onOutcome`. Returns when
    /// the task is cancelled, the reply box finishes, or the mux closes.
    ///
    /// `fallback` (bridged direct, HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.5) runs after a failed
    /// punch while the mux can still take a leg: a bridge attempt through another Mac. Nil from
    /// it means "no bridge to try"; an outcome is reported like a punch, and a success counts as
    /// the session going direct.
    public static func runForSession(
        mux: MultipathFrameChannel,
        replies: DirectReplyBox,
        trigger: DirectUpgradeTrigger,
        schedule: DirectRetrySchedule = DirectRetrySchedule(),
        replyTimeout: Duration = .seconds(20),
        send: @escaping @Sendable (ClientMsg) async -> Void,
        fallback: (@Sendable (_ attempt: Int) async -> DirectAttemptOutcome?)? = nil,
        punchEnabled: Bool = true,
        onOutcome: @escaping @Sendable (DirectAttemptOutcome) -> Void
    ) async {
        let clock = ContinuousClock()
        var attemptNumber = 0
        var failures = 0
        var directSince: ContinuousClock.Instant?
        var slowerStreak = 0
        var leftBridgeForRelay = false
        func live() -> Bool { !Task.isCancelled && !mux.isClosed && !replies.isFinished }

        while live() {
            guard mux.canAttachDirect else {
                // Riding direct (or mid-switch). Check back for a failback.
                _ = await trigger.wait(for: schedule.directPoll)
                // A bridged leg keeps earning its place by round-trip time (§3.5): fail back
                // once it reads clearly slower than the relay several polls in a row.
                if let via = mux.directLegBridgeDeviceID, mux.activePath == .direct, live() {
                    let rtt = await BridgePathChoice.measure(mux, samples: 1)
                    if BridgePathChoice.prefersRelay(
                        legMilliseconds: rtt.leg, relayMilliseconds: rtt.relay)
                    {
                        slowerStreak += 1
                    } else {
                        slowerStreak = 0
                    }
                    if slowerStreak >= BridgePathChoice.slowerStreakToFailBack {
                        slowerStreak = 0
                        leftBridgeForRelay = true
                        mux.failbackToRelay()
                        onOutcome(DirectAttemptOutcome(
                            role: .client, attempt: attemptNumber, elapsedSeconds: 0,
                            bridgeDeviceID: via, legRTTMilliseconds: rtt.leg,
                            relayRTTMilliseconds: rtt.relay, result: .failed(.slowerThanRelay)))
                    }
                }
                continue
            }
            slowerStreak = 0
            if let since = directSince {
                // Back on the relay after a direct stint: a short-lived path (or a bridge that
                // lost on round-trip time) counts against the backoff, a healthy one resets it.
                directSince = nil
                let countsAsFailure = leftBridgeForRelay
                    || clock.now - since < schedule.minimumHealthyDirect
                leftBridgeForRelay = false
                if countsAsFailure {
                    failures += 1
                    if await waitAfterFailure(failures, trigger: trigger, schedule: schedule) {
                        failures = 0
                    }
                    continue
                }
                failures = 0
            }
            attemptNumber += 1
            if punchEnabled {
                let outcome = await attempt(
                    number: attemptNumber, mux: mux, replyTimeout: replyTimeout,
                    replies: replies, send: send)
                guard live() else { return }
                onOutcome(outcome)
                if outcome.succeeded {
                    directSince = clock.now
                    continue
                }
            }
            if let fallback, mux.canAttachDirect, let bridged = await fallback(attemptNumber) {
                guard live() else { return }
                onOutcome(bridged)
                if bridged.succeeded {
                    directSince = clock.now
                    continue
                }
            }
            failures += 1
            if await waitAfterFailure(failures, trigger: trigger, schedule: schedule) {
                failures = 0
            }
        }
    }

    /// Wait out the backoff; a poke ends it early (then a short settle). True when poked.
    private static func waitAfterFailure(
        _ failures: Int, trigger: DirectUpgradeTrigger, schedule: DirectRetrySchedule
    ) async -> Bool {
        guard await trigger.wait(for: schedule.delay(afterFailures: failures)) else { return false }
        try? await Task.sleep(for: schedule.settleAfterPoke)
        return true
    }

    /// One attempt, reported as an outcome. Never throws; every failure leaves the session on
    /// the relay.
    static func attempt(
        number: Int,
        mux: MultipathFrameChannel,
        replyTimeout: Duration,
        replies: DirectReplyBox,
        send: @escaping @Sendable (ClientMsg) async -> Void
    ) async -> DirectAttemptOutcome {
        let clock = ContinuousClock()
        let start = clock.now
        replies.discardPending()
        let upgrader = DirectClientUpgrader(mux: mux)
        func outcome(_ result: DirectAttemptOutcome.Result) async -> DirectAttemptOutcome {
            await upgrader.report(attempt: number, elapsed: clock.now - start, result: result)
        }

        guard let offer = await upgrader.makeOffer() else {
            return await outcome(.failed(.noLocalCandidates))
        }
        await send(.directOffer(offer))

        let reply = await replies.next(timeout: replyTimeout)
        guard case .answer(let hostOffer) = reply else {
            await upgrader.abandon()
            if case .decline(let reason) = reply { return await outcome(.failed(.declined(reason))) }
            return await outcome(.failed(.noAnswer))
        }
        guard let selected = await upgrader.answer(hostOffer) else {
            return await outcome(.failed(await upgrader.punchFailure ?? .noRoundTrip))
        }
        await send(.directSelect(selected))
        let go = await replies.next(timeout: replyTimeout)
        guard case .go = go else {
            await upgrader.abandon()
            if case .decline(let reason) = go { return await outcome(.failed(.declined(reason))) }
            return await outcome(.failed(.noGo))
        }
        if await upgrader.go() {
            return await outcome(.direct(.reflexive)) // refined from the winner in `report`
        }
        return await outcome(.failed(.verifyFailed))
    }
}
