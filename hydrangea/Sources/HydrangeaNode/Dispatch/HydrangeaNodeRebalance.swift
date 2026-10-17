import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// One host-approved, presently quiescent session. The app owns eligibility facts; the node owns
/// cooldown, candidate scoring, transfer selection and outcome classification.
public struct HydrangeaRebalanceCandidate: Codable, Sendable, Equatable {
    public let sessionID: SessionID
    public let title: String
    public let projectID: ProjectID
    public let backend: BackendID?
    public let originDeviceID: String
    /// The device this session last arrived from by session transfer, if any. The rebalancer
    /// never moves a session back there: that transfer was a placement decision (usually the
    /// user's), and undoing it on the next sweep bounces the session between the two devices.
    public let arrivedFromDeviceID: String?
    /// When that transfer landed. Durable, unlike the in-memory cooldown, so a relaunch cannot
    /// reopen the window `HydrangeaNode.rebalanceArrivalHold` keeps closed.
    public let arrivedAt: Date?
    /// Environment classes this session is waiting for here: its last attempt to get one met a
    /// full pool. Lets the sweep move it toward a host with a free slot (HYDRANGEA_RUNNER §4.1).
    public let environmentDemand: Set<EnvironmentClass>
    /// The session has environment state here that a transfer would leave behind (a running VM,
    /// or a suspended one whose save should restore). Such a session moves only for a slot it is
    /// waiting for, never just to even out load.
    public let holdsEnvironmentState: Bool

    public init(
        sessionID: SessionID,
        title: String,
        projectID: ProjectID,
        backend: BackendID?,
        originDeviceID: String,
        arrivedFromDeviceID: String? = nil,
        arrivedAt: Date? = nil,
        environmentDemand: Set<EnvironmentClass> = [],
        holdsEnvironmentState: Bool = false
    ) {
        self.sessionID = sessionID
        self.title = title
        self.projectID = projectID
        self.backend = backend
        self.originDeviceID = originDeviceID
        self.arrivedFromDeviceID = arrivedFromDeviceID
        self.arrivedAt = arrivedAt
        self.environmentDemand = environmentDemand
        self.holdsEnvironmentState = holdsEnvironmentState
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, title, projectID, backend, originDeviceID, arrivedFromDeviceID, arrivedAt
        case environmentDemand, holdsEnvironmentState
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        title = try c.decode(String.self, forKey: .title)
        projectID = try c.decode(ProjectID.self, forKey: .projectID)
        backend = try c.decodeIfPresent(BackendID.self, forKey: .backend)
        originDeviceID = try c.decode(String.self, forKey: .originDeviceID)
        arrivedFromDeviceID = try c.decodeIfPresent(String.self, forKey: .arrivedFromDeviceID)
        arrivedAt = try c.decodeIfPresent(Date.self, forKey: .arrivedAt)
        environmentDemand = Set(
            (try c.decodeIfPresent([String].self, forKey: .environmentDemand) ?? [])
                .compactMap(EnvironmentClass.init(rawValue:)))
        holdsEnvironmentState =
            try c.decodeIfPresent(Bool.self, forKey: .holdsEnvironmentState) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(title, forKey: .title)
        try c.encode(projectID, forKey: .projectID)
        try c.encodeIfPresent(backend, forKey: .backend)
        try c.encode(originDeviceID, forKey: .originDeviceID)
        try c.encodeIfPresent(arrivedFromDeviceID, forKey: .arrivedFromDeviceID)
        try c.encodeIfPresent(arrivedAt, forKey: .arrivedAt)
        if !environmentDemand.isEmpty {
            try c.encode(environmentDemand.sorted(), forKey: .environmentDemand)
        }
        if holdsEnvironmentState { try c.encode(true, forKey: .holdsEnvironmentState) }
    }
}

/// The node's rebalance bookkeeping for one session. The node owns the in-flight guard and the
/// cooldown stamps; this is the only read of them from outside a sweep.
public struct HydrangeaRebalanceStatus: Sendable, Equatable {
    /// A rebalance transfer for this session is in flight right now.
    public let isRebalancing: Bool
    /// When this session was last evaluated for a move (nil = never this launch).
    public let lastAttempt: Date?
    /// Seconds until the per-session cooldown lapses (0 = eligible now).
    public let cooldownRemaining: TimeInterval

    public init(isRebalancing: Bool, lastAttempt: Date?, cooldownRemaining: TimeInterval) {
        self.isRebalancing = isRebalancing
        self.lastAttempt = lastAttempt
        self.cooldownRemaining = cooldownRemaining
    }
}

/// One snapshot of the rebalancer for a diagnostics reader. Sessions the node has not evaluated
/// this launch are absent rather than present-and-inert, so a caller can tell the two apart.
public struct HydrangeaRebalanceDiagnostics: Sendable, Equatable {
    public let sweepArmed: Bool
    public let sessions: [SessionID: HydrangeaRebalanceStatus]

    public init(sweepArmed: Bool, sessions: [SessionID: HydrangeaRebalanceStatus]) {
        self.sweepArmed = sweepArmed
        self.sessions = sessions
    }
}

public extension HydrangeaNode {
    static let rebalanceCooldown: TimeInterval = 120
    /// How long a session that just arrived by transfer stays where it landed. A transfer is a
    /// deliberate placement; the rebalancer must not overrule it on the next presence change.
    static let rebalanceArrivalHold: TimeInterval = 30 * 60

    /// The rebalancer's live state, for the app's mesh diagnostics. Read-only, and taken on this
    /// actor from the same clock the sweep stamps with, so a remaining interval reported here is
    /// exactly the one the next sweep will honour.
    func rebalanceDiagnostics() -> HydrangeaRebalanceDiagnostics {
        let now = serverDependencies.clock.now()
        var sessions: [SessionID: HydrangeaRebalanceStatus] = [:]
        for sessionID in Set(rebalanceLastAttempt.keys).union(rebalancingSessions) {
            let last = rebalanceLastAttempt[sessionID]
            sessions[sessionID] = HydrangeaRebalanceStatus(
                isRebalancing: rebalancingSessions.contains(sessionID),
                lastAttempt: last,
                cooldownRemaining: last.map {
                    max(0, Self.rebalanceCooldown - now.timeIntervalSince($0))
                } ?? 0)
        }
        return HydrangeaRebalanceDiagnostics(
            sweepArmed: rebalanceSweepTask != nil,
            sessions: sessions)
    }

    /// Arm one three-second debounce. Repeated triggers replace the timer; the sweep itself has a
    /// separate actor-isolated single-flight gate, so cancellation can never create two owners.
    func scheduleRebalanceSweep() {
        rebalanceSweepTask?.cancel()
        rebalanceSweepTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.serverDependencies.clock.sleep(.seconds(3)) }
            catch { return }
            guard !Task.isCancelled else { return }
            await self.sweepRebalance()
        }
    }

    /// One node-owned sweep. Host eligibility is batch-shaped; every scheduling and placement
    /// decision after that boundary is isolated on this actor.
    func sweepRebalance() async {
        // An evacuation run is the one writer for this host's sessions while it lasts (R5).
        guard evacuation.runningID == nil else { return }
        guard !rebalanceSweepInProgress, let dispatch = delegates.dispatch else { return }
        rebalanceSweepInProgress = true
        defer { rebalanceSweepInProgress = false }

        let candidates = await dispatch.rebalanceCandidates()
        guard !Task.isCancelled else { return }
        for candidate in candidates {
            guard !Task.isCancelled else { return }
            await rebalance(candidate, delegate: dispatch)
        }
    }
}

extension HydrangeaNode {
    typealias RebalanceTransferOperation = @Sendable (
        HydrangeaNode,
        TransferRequest
    ) async throws -> Void

    /// Deterministic test seam over the final node transfer edge. Production always calls the
    /// real transfer engine; tests replace only the outcome of that one operation.
    @TaskLocal static var rebalanceTransferOperation: RebalanceTransferOperation = {
        node, request in
        _ = try await node.transferSession(request)
    }

    private func rebalance(
        _ candidate: HydrangeaRebalanceCandidate,
        delegate: any HydrangeaDispatchDelegate
    ) async {
        let sessionID = candidate.sessionID
        guard !rebalancingSessions.contains(sessionID) else { return }
        let now = serverDependencies.clock.now()
        if let last = rebalanceLastAttempt[sessionID],
           now.timeIntervalSince(last) < Self.rebalanceCooldown {
            return
        }
        if let arrivedAt = candidate.arrivedAt,
           now.timeIntervalSince(arrivedAt) < Self.rebalanceArrivalHold {
            return
        }
        guard let selfDeviceID = serverDependencies.ownerDeviceIDProvider.value() else { return }
        let local = await delegate.presenceCard()
        guard let project = local.projects.first(where: {
            $0.projectID == candidate.projectID
        }) else { return }
        let attribution: HydrangeaLegacySessionAttribution?
        if await persistenceCoordinator.status(for: .sessionAttribution)?.state == .unused {
            // Compatibility for intentionally partial pre-7.5 test runtimes only. Complete
            // production runtimes activate this gate, and blocked/failed gates stay fail-closed.
            attribution = nil
        } else {
            do {
                attribution = try await persistenceCoordinator.sessionAttribution(
                    sessionID: sessionID.rawValue)
            } catch {
                return
            }
        }
        let originDeviceID: String
        if let attribution {
            guard let persistedOrigin = attribution.originDeviceID else { return }
            originDeviceID = persistedOrigin
        } else {
            // A session created after startup may not have a row until its explicit origin hook
            // lands. Retaining the supplied value only for that absent-row window keeps old test
            // and compatibility delegates usable; any persisted row, including null, wins.
            originDeviceID = candidate.originDeviceID
        }
        var excluded: Set<String> = [selfDeviceID, originDeviceID]
        if let arrivedFrom = candidate.arrivedFromDeviceID { excluded.insert(arrivedFrom) }
        // A between-turn move is never an acquisition, so `rebalanceTarget` ranks in
        // `.holderOnly` and is asked for no pin. Readiness still applies — it is shared tier
        // eligibility, not a dispatch-only prefilter — so the facts join happens here too, and
        // the routing below reads `pick.hostID` alone rather than the compatibility helpers.
        guard let pick = MeshDispatchScorer.rebalanceTarget(
            current: local,
            candidates: dispatchCandidates(facts: await placementFacts(pin: nil)),
            project: project,
            backend: candidate.backend,
            excluding: excluded,
            demand: candidate.environmentDemand,
            holdsEnvironmentState: candidate.holdsEnvironmentState)
        else { return }

        // Load-bearing order: stamp before the transfer edge. A rejection and a missing final ack
        // both retain the cooldown, preventing immediate retry churn.
        rebalanceLastAttempt[sessionID] = now
        rebalancingSessions.insert(sessionID)
        defer { rebalancingSessions.remove(sessionID) }
        do {
            try await Self.rebalanceTransferOperation(
                self,
                TransferRequest(
                    sessionID: sessionID,
                    destinationDeviceID: pick.hostID))
            await delegate.didRebalanceSession(
                sessionID,
                to: pick.hostID,
                ackPending: false)
        } catch SessionTransferError.committedButUnconfirmed {
            // Durably moved; recovery owes only the final acknowledgement. Never classify this as
            // a failed move or retry it from the old owner.
            await delegate.didRebalanceSession(
                sessionID,
                to: pick.hostID,
                ackPending: true)
        } catch {
            // Background rebalancing is best-effort. The pre-attempt cooldown remains stamped.
        }
    }
}
