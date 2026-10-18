import Foundation
import HydrangeaProtocol

/// Automatic failover is separately opt-in (decision 5). Empty means manual-only. B6 kept that
/// default: a warm standby is elected and streamed for every session regardless, but it promotes
/// on its own only for these projects. Enabling rescue on the source is not this opt-in.
public struct HydrangeaResuscitationPolicy: Codable, Sendable, Equatable {
    public var automaticProjectIDs: Set<String>
    public var designatedBackupDeviceID: String?

    public init(automaticProjectIDs: Set<String> = [], designatedBackupDeviceID: String? = nil) {
        self.automaticProjectIDs = automaticProjectIDs
        self.designatedBackupDeviceID = designatedBackupDeviceID
    }

    private enum CodingKeys: String, CodingKey { case automaticProjectIDs, designatedBackupDeviceID }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        automaticProjectIDs = Set(try c.decodeIfPresent([String].self, forKey: .automaticProjectIDs) ?? [])
        designatedBackupDeviceID = try c.decodeIfPresent(String.self, forKey: .designatedBackupDeviceID)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(automaticProjectIDs.sorted(), forKey: .automaticProjectIDs)
        try c.encodeIfPresent(designatedBackupDeviceID, forKey: .designatedBackupDeviceID)
    }
}

/// Evidence about one potential destination, supplied from authenticated mesh/mirror facts.
/// `holdsProject` excludes phones and hosts that would first have to acquire the project.
public struct HydrangeaResuscitationMember: Sendable, Equatable {
    public var deviceID: String
    public var canResuscitate: Bool
    public var holdsProject: Bool
    public var mirrorComplete: Bool
    public var relayReachable: Bool
    public var newestDurableSnapshotReplica: Bool

    public init(deviceID: String, canResuscitate: Bool, holdsProject: Bool,
                mirrorComplete: Bool, relayReachable: Bool,
                newestDurableSnapshotReplica: Bool = false) {
        self.deviceID = deviceID
        self.canResuscitate = canResuscitate
        self.holdsProject = holdsProject
        self.mirrorComplete = mirrorComplete
        self.relayReachable = relayReachable
        self.newestDurableSnapshotReplica = newestDurableSnapshotReplica
    }
}

public struct HydrangeaResuscitationObservation: Sendable {
    public var candidate: HydrangeaResuscitationCandidate
    /// Any live path, including relay, vetoes takeover; losing direct alone is insufficient.
    public var ownerConnected: Bool
    public var standbyCovered: Bool
    public var eligibility: HydrangeaResuscitationEligibility
    public var members: [HydrangeaResuscitationMember]
    /// The session's own standby, as `HydrangeaStandbyEvidence` resolved it from the owner's last
    /// summary (B6's elected standby). It is preferred over the policy's `designatedBackupDeviceID`;
    /// nil falls back to that.
    public var designatedBackup: String?

    public init(candidate: HydrangeaResuscitationCandidate, ownerConnected: Bool,
                standbyCovered: Bool, eligibility: HydrangeaResuscitationEligibility,
                members: [HydrangeaResuscitationMember], designatedBackup: String? = nil) {
        self.candidate = candidate
        self.ownerConnected = ownerConnected
        self.standbyCovered = standbyCovered
        self.eligibility = eligibility
        self.members = members
        self.designatedBackup = designatedBackup
    }
}

/// The ledger, connection state and mirror/shard coverage remain host-owned ports. A probe must
/// join the owner's relay room with its membership token using HydrangeaRelayPresenceProbe on
/// the node clock. Missing membership, stale evidence or an observer outage is `unreachable`.
public struct HydrangeaResuscitationMonitorEnvironment: Sendable {
    public var observations: @Sendable () async throws -> [HydrangeaResuscitationObservation]
    public var probe: @Sendable (String) async -> HydrangeaRelayPresenceProbeResult

    public init(
        observations: @escaping @Sendable () async throws -> [HydrangeaResuscitationObservation],
        probe: @escaping @Sendable (String) async -> HydrangeaRelayPresenceProbeResult
    ) {
        self.observations = observations
        self.probe = probe
    }
}

/// The low-latency tier's inputs (platform plan B4): thresholds and the heartbeat sampler.
public struct HydrangeaSubSecondDetection: Sendable {
    public var parameters: HydrangeaSubSecondParameters
    public var source: any HydrangeaPathSampleSource

    public init(parameters: HydrangeaSubSecondParameters = .init(), source: any HydrangeaPathSampleSource) {
        self.parameters = parameters
        self.source = source
    }
}

/// Node-side detection/election. The 250 ms poll, 3 s standby debounce, 45 s fallback and
/// 0–500 ms stable election jitter all use the injected clock. Relay absence is continuously
/// debounced too: a present/unreachable answer resets detection, never accelerates it.
///
/// With a heartbeat source installed, a qualified direct path adds the low-latency tier: when the
/// owner has gone `missTolerance` heartbeat slots without answering on a path that was qualified
/// at its last answer, the owner is suspect and the election runs at once, with no jitter (only
/// the deterministic winner acts, and the owner fence decides any race). Any other path, and any
/// session the tier does not cover, takes the general tier unchanged.
///
/// A silent path alone does not promote (B6, owner decision 2026-10-14): a cut cable looks the
/// same as a dead owner from one end. The winner confirms over a second path first. Inside the
/// confirmation window (1 s) it asks the relay every 250 ms whether the owner still holds its room;
/// an absence promotes at once. A relay that still sees the owner (a live owner, or a dead one's
/// socket lingering until the relay's ping timeout) or cannot be asked is no confirmation: the
/// session then waits out the general tier's debounce on the silent path (3 s when a standby
/// covers it, else 45 s, from the suspicion) and promotes if the path is still silent. An answer
/// on the path at any point resets it.
public actor HydrangeaResuscitationMonitor {
    public enum State: Sendable, Equatable {
        case watching
        case debouncing(since: Date)
        case candidate
        case electing(winner: String, notBefore: Date)
        case reconstructing
        case promoted(SessionOwnership)
        case failed(String)
    }
    public struct Event: Sendable, Equatable {
        public let sessionID: SessionID
        public let state: State
    }

    public nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let localDeviceID: String
    private let clock: HydrangeaNodeClock
    private let environment: HydrangeaResuscitationMonitorEnvironment
    private let drills: HydrangeaDrillController?
    private let restore: @Sendable (HydrangeaResuscitationCandidate,
        HydrangeaSessionResuscitator.OwnerEvidence,
        @escaping @Sendable () async throws -> Void) async throws -> SessionOwnership
    private var policy: HydrangeaResuscitationPolicy
    private var task: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var sweeping = false
    private var reconstructions: [SessionID: Task<Void, Never>] = [:]
    private var stamps: [SessionID: SessionOwnership] = [:]
    private var absentSince: [SessionID: Date] = [:]
    private var election: [SessionID: (winner: String, deadline: Date)] = [:]
    private let subSecond: HydrangeaSubSecondDetection?
    private var qualifiers: [String: HydrangeaPathQualifier] = [:]
    private var fastRetryAfter: [SessionID: Date] = [:]
    /// The low-latency tier's second-path confirmation (B6): when the owner turned suspect, and
    /// when the relay was last asked about it.
    private var suspectSince: [SessionID: Date] = [:]
    private var lastRelayConfirmation: [SessionID: Date] = [:]
    private var detections: [SessionID: (tier: HydrangeaResuscitationHandoff.Tier, confirmation: HydrangeaResuscitationHandoff.Confirmation?, lastSeen: Date?, detectedAt: Date)] = [:]
    /// Relay probes the low-latency tier sent to confirm a silent owner. Read by tests.
    public private(set) var confirmationProbes = 0
    /// Per promoted session: which tier fired and how long the handoff took.
    public private(set) var handoffs: [SessionID: HydrangeaResuscitationHandoff] = [:]
    public private(set) var states: [SessionID: State] = [:]

    public init(localDeviceID: String, clock: HydrangeaNodeClock = .continuous,
                policy: HydrangeaResuscitationPolicy = .init(),
                environment: HydrangeaResuscitationMonitorEnvironment,
                resuscitator: HydrangeaSessionResuscitator,
                activation: any HydrangeaResuscitationActivationPersistence,
                subSecond: HydrangeaSubSecondDetection? = nil,
                drills: HydrangeaDrillController? = nil) {
        self.init(localDeviceID: localDeviceID, clock: clock, policy: policy,
                  environment: environment, subSecond: subSecond, drills: drills, restore: { candidate, evidence, validate in
            _ = try await resuscitator.resuscitateAutomatically(
                candidate, activation: activation, ownerEvidence: evidence, validate: validate)
            return SessionOwnership.claim(by: localDeviceID, over: candidate.ownership)
        })
    }

    /// Internal seam for tests of timers; the public path always runs the real resuscitator.
    init(localDeviceID: String, clock: HydrangeaNodeClock,
         policy: HydrangeaResuscitationPolicy, environment: HydrangeaResuscitationMonitorEnvironment,
         subSecond: HydrangeaSubSecondDetection? = nil,
         drills: HydrangeaDrillController? = nil,
         restore: @escaping @Sendable (HydrangeaResuscitationCandidate,
             HydrangeaSessionResuscitator.OwnerEvidence,
             @escaping @Sendable () async throws -> Void) async throws -> SessionOwnership) {
        self.localDeviceID = localDeviceID
        self.clock = clock
        self.policy = policy
        self.environment = environment
        self.subSecond = subSecond
        self.drills = drills
        self.restore = restore
        (events, continuation) = AsyncStream.makeStream()
    }

    deinit {
        task?.cancel()
        for reconstruction in reconstructions.values { reconstruction.cancel() }
        continuation.finish()
    }

    public func start() {
        guard task == nil else { return }
        task = Task { [weak self, clock] in
            while !Task.isCancelled {
                await self?.poll()
                let delay = await self?.pollDelay() ?? .milliseconds(250)
                do { try await clock.sleep(delay) } catch { break }
            }
        }
    }

    public func stop() {
        revision &+= 1
        task?.cancel()
        task = nil
        for reconstruction in reconstructions.values { reconstruction.cancel() }
        absentSince.removeAll()
        election.removeAll()
        states.removeAll()
        stamps.removeAll()
        qualifiers.removeAll()
        fastRetryAfter.removeAll()
        suspectSince.removeAll()
        lastRelayConfirmation.removeAll()
        detections.removeAll()
    }

    /// Heartbeat period while any path is qualified, so a suspect owner is seen within a slot.
    func pollDelay() -> Duration {
        guard let subSecond, qualifiers.values.contains(where: \.isQualified) else {
            return .milliseconds(250)
        }
        return .milliseconds(subSecond.parameters.heartbeatMilliseconds)
    }

    /// The qualifier for a peer, if the low-latency tier is installed and has samples for it.
    public func pathQualification(for deviceID: String) -> HydrangeaPathQualifier? { qualifiers[deviceID] }

    /// What the relay says about `deviceID`'s own room, through the very probe the second-path
    /// confirmation asks (platform plan B4). The lease borrower calls it for a grantor silent on
    /// its live view (C5 P4): only `.hostAbsent` loses the lease early.
    public nonisolated func relayPresence(of deviceID: String) async -> HydrangeaRelayPresenceProbeResult {
        await environment.probe(deviceID)
    }

    public func setPolicy(_ policy: HydrangeaResuscitationPolicy) {
        self.policy = policy
        revision &+= 1
        election.removeAll()
    }

    public static func electedMember(
        _ members: [HydrangeaResuscitationMember], designatedBackup: String? = nil
    ) -> String? {
        let eligible = members.filter {
            $0.canResuscitate && $0.holdsProject && $0.mirrorComplete && $0.relayReachable
        }
        if let designatedBackup, eligible.contains(where: { $0.deviceID == designatedBackup }) {
            return designatedBackup
        }
        return eligible.sorted {
            if $0.newestDurableSnapshotReplica != $1.newestDurableSnapshotReplica {
                return $0.newestDurableSnapshotReplica
            }
            return $0.deviceID < $1.deviceID
        }.first?.deviceID
    }

    public static func electionJitter(sessionID: SessionID, deviceID: String) -> TimeInterval {
        // Swift Hasher is randomized between processes; FNV-1a is stable across the mesh.
        let bytes = (sessionID.rawValue + "\u{0}" + deviceID).utf8
        let hash = bytes.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return Double(hash % 501) / 1000
    }

    /// May also be driven explicitly by a virtual-time runner; overlapping polls coalesce.
    public func poll() async {
        guard !sweeping else { return }
        sweeping = true
        defer { sweeping = false }
        let pass = revision
        if let subSecond {
            for evidence in await subSecond.source.drain() {
                var qualifier = qualifiers[evidence.peerDeviceID]
                    ?? HydrangeaPathQualifier(parameters: subSecond.parameters)
                qualifier.ingest(evidence)
                qualifiers[evidence.peerDeviceID] = qualifier
            }
        }
        do {
            let observations = try await environment.observations()
            guard pass == revision, !Task.isCancelled else { return }
            let ids = Set(observations.map { $0.candidate.sessionID })
            for id in Array(stamps.keys) where !ids.contains(id) { reset(id); stamps[id] = nil }
            for observation in observations.sorted(by: {
                $0.candidate.sessionID.rawValue < $1.candidate.sessionID.rawValue
            }) {
                guard pass == revision, !Task.isCancelled else { return }
                try await consider(observation, revision: pass)
            }
        } catch {
            // Losing the ledger/evidence is an observer outage, not evidence of owner death.
            for id in Array(absentSince.keys) { reset(id) }
        }
    }

    /// The virtual-time harness can drain already-started work before judging a tick. Production
    /// polling never waits for file reconstruction: a slow restore cannot stall other sessions.
    func drainReconstructions() async {
        for reconstruction in Array(reconstructions.values) { await reconstruction.value }
    }

    private func consider(_ observation: HydrangeaResuscitationObservation, revision pass: UInt64) async throws {
        let candidate = observation.candidate
        let id = candidate.sessionID
        if stamps[id] != candidate.ownership { reset(id); stamps[id] = candidate.ownership }
        guard reconstructions[id] == nil else { return }
        if case .promoted = states[id] { return }
        let suspect = subSecondSuspect(of: candidate.ownerDeviceID, retryKey: id)
        if !suspect {
            // The path answered (or was never qualified): any confirmation starts over.
            suspectSince[id] = nil
            lastRelayConfirmation[id] = nil
        }
        // A suspect owner is judged on the direct heartbeat alone: a relay connection that is
        // still open says nothing about a peer that stopped answering on the wire.
        guard candidate.ownerDeviceID != localDeviceID, suspect || !observation.ownerConnected,
              observation.eligibility == .eligible, drills?.isBlackedOut != true else {
            reset(id); return
        }
        if suspect { try await electSubSecond(observation, revision: pass); return }
        let presence = await environment.probe(candidate.ownerDeviceID)
        guard pass == revision, !Task.isCancelled else { return }
        guard presence == .hostAbsent else { reset(id); return }
        let now = clock.now()
        let since = absentSince[id] ?? now
        absentSince[id] = since
        let debounce: TimeInterval = observation.standbyCovered ? 3 : 45
        guard now.timeIntervalSince(since) >= debounce else {
            emit(id, .debouncing(since: since)); return
        }
        guard policy.automaticProjectIDs.contains(candidate.summary.projectID) else {
            election[id] = nil
            emit(id, .candidate); return
        }
        guard let winner = Self.electedMember(observation.members,
            designatedBackup: designatedBackup(observation)) else {
            election[id] = nil
            emit(id, .candidate); return
        }
        if election[id]?.winner != winner {
            election[id] = (winner, now + Self.electionJitter(sessionID: id, deviceID: winner))
        }
        let deadline = election[id]!.deadline
        emit(id, .electing(winner: winner, notBefore: deadline))
        guard winner == localDeviceID, now >= deadline else { return }
        detections[id] = (.general, nil, since, now)
        emit(id, .reconstructing)
        reconstructions[id] = Task { [weak self] in
            await self?.reconstruct(candidate, revision: pass)
        }
    }

    private func subSecondSuspect(of owner: String, retryKey id: SessionID) -> Bool {
        guard subSecond != nil, let qualifier = qualifiers[owner] else { return false }
        let now = clock.now()
        if let retry = fastRetryAfter[id], now < retry { return false }
        return qualifier.isSuspect(at: now)
    }

    /// The low-latency tier's election: only the deterministic winner acts, without jitter, once a
    /// second path confirms the silence (B6) or the general tier's debounce has run out on it.
    private func electSubSecond(_ observation: HydrangeaResuscitationObservation,
                                revision pass: UInt64) async throws {
        let candidate = observation.candidate
        let id = candidate.sessionID
        guard policy.automaticProjectIDs.contains(candidate.summary.projectID),
              let winner = Self.electedMember(observation.members,
                  designatedBackup: designatedBackup(observation)) else {
            election[id] = nil
            emit(id, .candidate); return
        }
        let now = clock.now()
        let since = suspectSince[id] ?? now
        suspectSince[id] = since
        election[id] = (winner, now)
        guard winner == localDeviceID else {
            emit(id, .electing(winner: winner, notBefore: now)); return
        }
        guard let confirmation = await confirmSilence(
            observation, since: since, revision: pass)
        else { return }
        detections[id] = (
            .subSecond, confirmation, qualifiers[candidate.ownerDeviceID]?.lastReplyAt, clock.now())
        emit(id, .reconstructing)
        reconstructions[id] = Task { [weak self] in
            await self?.reconstruct(candidate, revision: pass, tier: .subSecond)
        }
    }

    /// The second-path confirmation for a winner whose owner fell silent on a qualified path. Nil
    /// until it may promote, with `.debouncing(since:)` emitted meanwhile.
    private func confirmSilence(
        _ observation: HydrangeaResuscitationObservation, since: Date, revision pass: UInt64
    ) async -> HydrangeaResuscitationHandoff.Confirmation? {
        guard let parameters = subSecond?.parameters else { return .debounce }
        let id = observation.candidate.sessionID
        let now = clock.now()
        if now.timeIntervalSince(since) < parameters.confirmationWindow - HydrangeaPathQualifier.clockSlack {
            let due = lastRelayConfirmation[id].map {
                now.timeIntervalSince($0)
                    >= parameters.relayConfirmationInterval - HydrangeaPathQualifier.clockSlack
            } ?? true
            if due {
                lastRelayConfirmation[id] = now
                confirmationProbes += 1
                let relay = await environment.probe(observation.candidate.ownerDeviceID)
                guard pass == revision, !Task.isCancelled else { return nil }
                if relay == .hostAbsent { return .relayAbsent }
            }
        }
        let debounce: TimeInterval = observation.standbyCovered ? 3 : 45
        if clock.now().timeIntervalSince(since) >= debounce - HydrangeaPathQualifier.clockSlack {
            return .debounce
        }
        emit(id, .debouncing(since: since))
        return nil
    }

    private func designatedBackup(_ observation: HydrangeaResuscitationObservation) -> String? {
        observation.designatedBackup ?? policy.designatedBackupDeviceID
    }

    private func reconstruct(_ candidate: HydrangeaResuscitationCandidate, revision pass: UInt64,
                             tier: HydrangeaResuscitationHandoff.Tier = .general) async {
        let id = candidate.sessionID
        defer { reconstructions[id] = nil }
        do {
            let evidence: HydrangeaSessionResuscitator.OwnerEvidence =
                tier == .subSecond ? .heartbeatSilence : .relayAbsence
            let stamp = try await restore(candidate, evidence) { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.validate(candidate, revision: pass, tier: tier)
            }
            if pass == revision {
                if let detected = detections[id] {
                    handoffs[id] = HydrangeaResuscitationHandoff(
                        tier: detected.tier, confirmation: detected.confirmation,
                        ownerLastSeenAt: detected.lastSeen,
                        detectedAt: detected.detectedAt, promotedAt: clock.now())
                }
                emit(id, .promoted(stamp))
            }
        } catch {
            if pass == revision {
                absentSince[id] = nil
                election[id] = nil
                detections[id] = nil
                suspectSince[id] = nil
                lastRelayConfirmation[id] = nil
                if tier == .subSecond { fastRetryAfter[id] = clock.now() + 3 }
                emit(id, .failed(String(describing: error)))
            }
        }
    }

    private func validate(_ candidate: HydrangeaResuscitationCandidate, revision pass: UInt64,
                          tier: HydrangeaResuscitationHandoff.Tier) async throws {
        if tier == .subSecond {
            // The same fence inputs as the general tier, with the heartbeat in place of the
            // relay probe: the owner must still be silent on a path that was qualified.
            try Task.checkCancellation()
            guard pass == revision, drills?.isBlackedOut != true,
                  policy.automaticProjectIDs.contains(candidate.summary.projectID),
                  let current = try await environment.observations().first(where: {
                      $0.candidate.sessionID == candidate.sessionID
                  }), current.candidate.ownership == candidate.ownership,
                  current.eligibility == .eligible,
                  Self.electedMember(current.members, designatedBackup: designatedBackup(current)) == localDeviceID,
                  qualifiers[candidate.ownerDeviceID]?.isSuspect(at: clock.now()) == true,
                  pass == revision, drills?.isBlackedOut != true else {
                throw CancellationError()
            }
            return
        }
        try await validate(candidate, revision: pass)
    }

    private func validate(_ candidate: HydrangeaResuscitationCandidate, revision pass: UInt64) async throws {
        try Task.checkCancellation()
        guard pass == revision, drills?.isBlackedOut != true,
              policy.automaticProjectIDs.contains(candidate.summary.projectID),
              let current = try await environment.observations().first(where: {
                  $0.candidate.sessionID == candidate.sessionID
              }), current.candidate.ownership == candidate.ownership,
              current.eligibility == .eligible, !current.ownerConnected,
              Self.electedMember(current.members, designatedBackup: designatedBackup(current)) == localDeviceID,
              await environment.probe(candidate.ownerDeviceID) == .hostAbsent,
              pass == revision, drills?.isBlackedOut != true else {
            throw CancellationError()
        }
    }

    private func reset(_ id: SessionID) {
        absentSince[id] = nil
        election[id] = nil
        suspectSince[id] = nil
        lastRelayConfirmation[id] = nil
        emit(id, .watching)
    }
    private func emit(_ id: SessionID, _ state: State) {
        guard states[id] != state else { return }
        states[id] = state
        continuation.yield(Event(sessionID: id, state: state))
    }
}
