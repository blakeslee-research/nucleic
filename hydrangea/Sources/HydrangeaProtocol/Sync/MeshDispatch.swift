import Foundation

/// Mesh dispatch — routing a new chat to "whatever runner fits" (mesh casting's
/// `runner.presence` state channel + the acknowledged `startChat` verb).
///
/// The dispatcher is the chooser: it ranks candidates locally and sends a directed
/// `startChat(requestID:)` to ONE host at a time — never a claim-race over casts. Convergence
/// contract: the target treats a repeated `requestID` as the same dispatch (acks the existing
/// session, starts nothing), so a timeout is retried once against the SAME candidate before
/// moving on, and at most one session exists per (candidate, requestID).
///
/// Pure and platform-neutral (lives here, not in NucleicCore) so the Mac cockpit and the
/// iPhone rank identically.
public enum MeshDispatchScorer {
    /// What the dispatcher knows about a candidate's applied proof for one exact pin. `unknown` is
    /// the honest answer for an unprobed or timed-out candidate and is **never** optimistic
    /// eligibility: such a host may become a materializer, never a pinned holder.
    public enum HeldPinnedState: String, Sendable, Codable, Equatable {
        case unknown
        case complete
        case incomplete
    }

    /// How much of a pin's Hydrangea content a candidate already holds in its own shard store, read
    /// from the candidate's own heads report. A host advances a head only after a full closure
    /// audit (HYDRANGEA_SHARDING §5.4.8), so a reported head is proof its whole closure is local.
    ///
    /// It orders hosts *within* the materializer tier, ahead of load: acquiring a project a host
    /// already mirrors is a local restore, while one holding nothing must pull the whole history
    /// over the mesh first. It never makes a host a pinned holder — shards in a store are not a
    /// checked-out project.
    public enum ShardResidency: Int, Sendable, Codable, Equatable, Comparable {
        /// No evidence the host holds any of it: unprobed, timed out, or nothing on either lane.
        case unknown = 0
        /// The host holds an earlier head on both pinned lanes from the pin's writer, so only the
        /// gap since then has to cross the mesh.
        case partial = 1
        /// The host holds exactly the pinned heads on both lanes: nothing has to be fetched.
        case complete = 2

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Which tiers a ranking pass may use. Between-turn rebalancing is a move among already
    /// prepared holders, so it never acquires a project.
    public enum Mode: Sendable, Equatable {
        case dispatch
        case holderOnly
    }

    /// How the picked host would come to hold the project. Authoritative: no caller may route from
    /// the compatibility helpers on `Pick`.
    public enum Acquisition: Sendable, Equatable {
        /// The host already holds it, under this destination-local project ID.
        case holder(projectID: ProjectID)
        /// The host will reproduce it from pinned Hydrangea content, adopting the named existing
        /// destination-local project when one strictly matched.
        case materialize(existingProjectID: ProjectID?)
        /// The host will clone it from the supplied URL.
        case clone
    }

    /// One rankable host: its presence card plus what only the dispatcher knows — whether it
    /// currently holds a live connection to it, and the capability its welcome advertised.
    public struct Candidate: Sendable, Equatable {
        public let hostID: String
        public let presence: RunnerPresence
        /// The dispatcher can reach it right now (its own live socket — presence casts are
        /// capability metadata, not liveness).
        public let live: Bool
        /// The host advertised `canAcknowledgeDispatch` (from its welcome).
        public let canAcknowledgeDispatch: Bool
        /// The host advertised `canReceiveSessionTransfer` (from its welcome). Only consulted by
        /// `rebalanceTarget` — a between-turn move rides the transfer engine, so a host that
        /// can't import a session isn't a rebalance destination. Irrelevant to a fresh dispatch.
        public let canReceiveSessionTransfer: Bool
        /// The Welcome/host capability, distinct from the presence policy bit.
        public let welcomeCanMaterializeProjects: Bool
        /// The host's projection is caught up enough to own a session. Part of shared eligibility,
        /// not a caller-side prefilter.
        public let projectionHostIsReady: Bool
        /// The folded applied-pin probe result for the pin this pass is ranking against.
        public let heldPinnedState: HeldPinnedState
        /// The dispatcher holds every key generation the pin needs and will seal them to this
        /// host with the materialization request (per-dispatch key delivery). It stands in for
        /// advertised custody in the materializer tier only: a host that merely *will* receive a
        /// key has proved nothing about content it holds, so it never becomes a pinned holder.
        public let originCanSupplyProjectKey: Bool
        /// How much of the pin's content this host already holds. Orders the materializer tier
        /// only; `.unknown` for every host when the pass has no pin or no heads evidence.
        public let shardResidency: ShardResidency

        public init(
            hostID: String, presence: RunnerPresence, live: Bool,
            canAcknowledgeDispatch: Bool, canReceiveSessionTransfer: Bool = false,
            welcomeCanMaterializeProjects: Bool = false,
            projectionHostIsReady: Bool = true,
            heldPinnedState: HeldPinnedState = .unknown,
            originCanSupplyProjectKey: Bool = false,
            shardResidency: ShardResidency = .unknown
        ) {
            self.hostID = hostID
            self.presence = presence
            self.live = live
            self.canAcknowledgeDispatch = canAcknowledgeDispatch
            self.canReceiveSessionTransfer = canReceiveSessionTransfer
            self.welcomeCanMaterializeProjects = welcomeCanMaterializeProjects
            self.projectionHostIsReady = projectionHostIsReady
            self.heldPinnedState = heldPinnedState
            self.originCanSupplyProjectKey = originCanSupplyProjectKey
            self.shardResidency = shardResidency
        }
    }

    /// Why a candidate did not qualify for the materializer tier. Diagnostic only: `rank` is the
    /// authority, and `materializerMisses` reads the same fields afterwards to say which gates
    /// each host failed, so a dispatch that falls through to cloning can log why no host
    /// reproduced the project from shards.
    public enum MaterializerMiss: String, Sendable, Codable, Equatable, CaseIterable {
        /// Excluded by the caller (cooldown, an earlier failed attempt, or the origin itself).
        case excluded
        /// No live connection to the host.
        case notLive
        /// The host's welcome did not advertise `canAcknowledgeDispatch`.
        case cannotAcknowledgeDispatch
        /// The host's presence card declines mesh dispatch.
        case notAcceptingMeshDispatch
        /// The host cannot run agents.
        case cannotRunAgents
        /// The host's kind cannot own sessions.
        case cannotOwnSessions
        /// The host's unified projection is not caught up.
        case projectionNotReady
        /// The requested backend is not available on the host.
        case backendUnavailable
        /// The host is at its session capacity.
        case atCapacity
        /// The ranking pass is between-turn rebalancing, which never acquires a project.
        case holderOnlyMode
        /// The dispatch carries no pin, so there is no content to materialize from.
        case noPin
        /// An earlier materialization attempt on this host failed during this dispatch.
        case materializeFailed
        /// A local project on the host disagrees with the dispatched project's identity.
        case identityConflict
        /// The host advertises no custody of the pinned key generations and the dispatcher
        /// cannot deliver them.
        case noKeyCustody
        /// The host's presence card says it cannot materialize right now (not yet running,
        /// quarantined, or mid key lifecycle).
        case presenceNotReady
        /// The host's build does not support materialization.
        case welcomeIncapable
        /// The host's presence card carries a departure notice (AGENT_EVACUATION R8), real or
        /// simulated by a drill.
        case departing
        /// The host is on battery in bucket `low` or `critical` (R8).
        case lowBattery
        /// The host is in Low Power Mode, hot, or critically low on disk (R4's advisory rows).
        case hostStrained
    }

    /// One host's materializer-tier verdict: empty `misses` means it qualified.
    public struct MaterializerDiagnosis: Sendable, Equatable {
        public let hostID: String
        public let misses: [MaterializerMiss]

        public init(hostID: String, misses: [MaterializerMiss]) {
            self.hostID = hostID
            self.misses = misses
        }

        /// `hostID: reason,reason` (or `hostID: ok`) for a one-line diagnostic.
        public var summary: String {
            "\(hostID): " + (misses.isEmpty ? "ok" : misses.map(\.rawValue).joined(separator: ","))
        }
    }

    /// A ranked pick: which host, how it acquires the project, and the load figure it was ranked
    /// on (so a caller can report the same number the comparator used).
    public struct Pick: Sendable, Equatable {
        public let hostID: String
        public let acquisition: Acquisition
        public let activeSessionCount: Int

        public init(
            hostID: String, acquisition: Acquisition, activeSessionCount: Int
        ) {
            self.hostID = hostID
            self.acquisition = acquisition
            self.activeSessionCount = activeSessionCount
        }

        /// Compatibility helper for pre-slice-3 call sites. `.materialize` is deliberately neither
        /// a clone nor a held project: a caller that still reads these two gets no false authority
        /// and must migrate to `acquisition`.
        public var mustClone: Bool { acquisition == .clone }

        /// Compatibility helper: the target host's own id for the repo when it already holds it.
        public var projectID: ProjectID? {
            if case .holder(let projectID) = acquisition { return projectID }
            return nil
        }
    }

    /// Rank the eligible candidates for dispatching a chat on `project`, best first.
    ///
    /// Eligibility common to every tier (§3.1): not excluded (cooldown, and always the origin),
    /// live, acknowledging, session-owning kind, agent-capable, accepting mesh dispatch, the
    /// requested backend available when the candidate reports any, under capacity, and
    /// `projectionHostIsReady`.
    ///
    /// Tiers are strict — one is exhausted before the next is considered (§3.2):
    ///
    /// 1. **Holder.** With a pin: a strictly matched local descriptor, `heldPinnedState ==
    ///    .complete`, and custody advertised for every normalized generation the pin needs. With
    ///    no pin: the legacy descriptor match, with no applied proof required.
    /// 2. **Materializer.** `mode == .dispatch`, a pin exists, the host is not in
    ///    `materializeExcluding`, both the presence (live readiness) and welcome (build
    ///    capability) materialize bits are set, custody is advertised for both pinned lanes or the
    ///    dispatcher will deliver the keys (`originCanSupplyProjectKey`), and any existing local
    ///    descriptor passed strict identity.
    /// 3. **Clone.** `mode == .dispatch`, the candidate advertises `canCreateProjects`, and
    ///    `cloneURL` is nonempty. Pin-independent.
    ///
    /// `materializeExcluding` removes hosts from the materializer tier only. A host whose
    /// materialization failed may still be the last-resort cloner, but only after every other
    /// host's clone tier, so one bad host never turns a shard-reproducible project back into a git
    /// clone on itself while another host could still take the dispatch.
    ///
    /// Within the materializer tier, hosts that already hold more of the pin's shards come first
    /// (``ShardResidency``: complete, then partial, then unknown), because Hydrangea transfer time
    /// dwarfs any load difference. Otherwise the comparator is unchanged: load (``effectiveLoad``,
    /// which is the session ratio active / maxConcurrent, unbounded ⇒ assume 8, unless `demand`
    /// names environment classes), a Mac-over-cloud bias on near ties (within 0.1), then lower
    /// load, then hostID. `demand` only reorders hosts inside a tier; it never moves a host to
    /// another tier or makes it ineligible.
    public static func rank(
        candidates: [Candidate], project: ProjectDescriptor, backend: BackendID?,
        excluding: Set<String> = [], materializeExcluding: Set<String> = [],
        cloneURL: String? = nil,
        pin: HydrangeaMaterializationPin? = nil,
        mode: Mode = .dispatch,
        demand: Set<EnvironmentClass> = []
    ) -> [Pick] {
        struct Scored {
            let pick: Pick
            let tier: Int
            /// ``ShardResidency`` raw value in the materializer tier, 0 everywhere else.
            let residency: Int
            let loadRatio: Double
            let kind: PeerKind
            let hostID: String
        }
        let requiredGenerations = pin?.requiredKeyGenerations ?? []
        let usableCloneURL = (cloneURL?.isEmpty == false) ? cloneURL : nil

        let scored: [Scored] = candidates.compactMap { candidate in
            guard commonMisses(candidate, backend: backend, excluding: excluding).isEmpty
            else { return nil }

            let acquisition: Acquisition
            let tier: Int
            if pin != nil {
                // Strict identity: one agreeing descriptor adopts, any disagreement disqualifies
                // adoption entirely.
                let strict = candidate.presence.projects.map {
                    ($0, $0.materializationIdentityMatch(project))
                }
                let conflicted = strict.contains { $0.1 == .conflict }
                let matched = conflicted ? nil : strict.first(where: { $0.1 == .match })?.0
                let custody = advertises(requiredGenerations, on: candidate.presence)

                if let matched, candidate.heldPinnedState == .complete, custody {
                    acquisition = .holder(projectID: matched.projectID)
                    tier = 0
                } else if mode == .dispatch, !conflicted,
                          !materializeExcluding.contains(candidate.hostID),
                          custody || candidate.originCanSupplyProjectKey,
                          candidate.presence.canMaterializeProjects,
                          candidate.welcomeCanMaterializeProjects {
                    acquisition = .materialize(existingProjectID: matched?.projectID)
                    tier = 1
                } else if mode == .dispatch, usableCloneURL != nil,
                          candidate.presence.canCreateProjects {
                    acquisition = .clone
                    // A host whose materialization already failed clones only after every other
                    // host has had its chance (see `materializeExcluding`).
                    tier = materializeExcluding.contains(candidate.hostID) ? 3 : 2
                } else {
                    return nil
                }
            } else if let held = candidate.presence.projects.first(where: { $0.matches(project) }) {
                // Pinless compatibility dispatch: the legacy OR-rule holder, no proof required.
                acquisition = .holder(projectID: held.projectID)
                tier = 0
            } else if mode == .dispatch, usableCloneURL != nil,
                      candidate.presence.canCreateProjects {
                acquisition = .clone
                tier = 2
            } else {
                return nil
            }

            return Scored(
                pick: Pick(
                    hostID: candidate.hostID, acquisition: acquisition,
                    activeSessionCount: candidate.presence.activeSessionCount),
                tier: tier,
                residency: tier == 1 ? candidate.shardResidency.rawValue : 0,
                loadRatio: effectiveLoad(candidate.presence, demand: demand),
                kind: candidate.presence.kind,
                hostID: candidate.hostID)
        }
        return scored.sorted { a, b in
            // Holders, then materializers, then cloners, then failed materializers as cloners.
            if a.tier != b.tier { return a.tier < b.tier }
            // A materializer that already holds the content beats a less loaded one that must
            // fetch it: transfer time, not load, is what the user waits on.
            if a.residency != b.residency { return a.residency > b.residency }
            // Near-tied load (within 0.1): prefer a Mac over a cloud runner.
            if abs(a.loadRatio - b.loadRatio) <= 0.1, a.kind != b.kind {
                if a.kind == .mac { return true }
                if b.kind == .mac { return false }
            }
            if a.loadRatio != b.loadRatio { return a.loadRatio < b.loadRatio }
            return a.hostID < b.hostID
        }.map(\.pick)
    }

    /// Per-host reasons each candidate missed the materializer tier, sorted by host ID. Reads the
    /// same gates `rank` applies and reports every one that failed rather than the first, so a
    /// single log line says everything a host would need to change.
    public static func materializerMisses(
        candidates: [Candidate], project: ProjectDescriptor, backend: BackendID?,
        excluding: Set<String> = [], materializeExcluding: Set<String> = [],
        pin: HydrangeaMaterializationPin?, mode: Mode = .dispatch
    ) -> [MaterializerDiagnosis] {
        let requiredGenerations = pin?.requiredKeyGenerations ?? []
        return candidates.map { candidate in
            var misses = commonMisses(candidate, backend: backend, excluding: excluding)
            if mode != .dispatch { misses.append(.holderOnlyMode) }
            if pin == nil {
                misses.append(.noPin)
            } else {
                if materializeExcluding.contains(candidate.hostID) {
                    misses.append(.materializeFailed)
                }
                if candidate.presence.projects.contains(where: {
                    $0.materializationIdentityMatch(project) == .conflict
                }) {
                    misses.append(.identityConflict)
                }
                if !advertises(requiredGenerations, on: candidate.presence),
                   !candidate.originCanSupplyProjectKey {
                    misses.append(.noKeyCustody)
                }
            }
            if !candidate.presence.canMaterializeProjects { misses.append(.presenceNotReady) }
            if !candidate.welcomeCanMaterializeProjects { misses.append(.welcomeIncapable) }
            return MaterializerDiagnosis(hostID: candidate.hostID, misses: misses)
        }.sorted { $0.hostID < $1.hostID }
    }

    /// The tier-independent eligibility gates (§3.1), each failure named. `rank` admits a
    /// candidate only when this is empty, and refuge ranking (`evacuationTargets`) reads the same
    /// list, so dispatch, rebalance and refuge choice all share the evacuation gates.
    ///
    /// The three evacuation gates (AGENT_EVACUATION R8) fail only on information a card actually
    /// carries: a peer older than B1 publishes none of it and ranks exactly as before.
    static func commonMisses(
        _ candidate: Candidate, backend: BackendID?, excluding: Set<String>
    ) -> [MaterializerMiss] {
        var misses: [MaterializerMiss] = []
        if excluding.contains(candidate.hostID) { misses.append(.excluded) }
        if !candidate.live { misses.append(.notLive) }
        if !candidate.canAcknowledgeDispatch { misses.append(.cannotAcknowledgeDispatch) }
        if !candidate.presence.acceptsMeshDispatch { misses.append(.notAcceptingMeshDispatch) }
        if !candidate.presence.canRunAgents { misses.append(.cannotRunAgents) }
        if !candidate.presence.kind.canOwnSessions { misses.append(.cannotOwnSessions) }
        if !candidate.projectionHostIsReady { misses.append(.projectionNotReady) }
        if let backend, !candidate.presence.backends.isEmpty,
           !candidate.presence.backends.contains(backend) {
            misses.append(.backendUnavailable)
        }
        if let cap = candidate.presence.maxConcurrent,
           candidate.presence.activeSessionCount >= cap {
            misses.append(.atCapacity)
        }
        if candidate.presence.departing != nil { misses.append(.departing) }
        if candidate.presence.isOnLowBattery { misses.append(.lowBattery) }
        if candidate.presence.isStrained { misses.append(.hostStrained) }
        return misses
    }

    /// Absent or zero means generation 1 (§2.1); the wire never carries a zero.
    fileprivate static func normalized(_ keyGeneration: UInt64?) -> UInt64 {
        guard let keyGeneration, keyGeneration > 0 else { return 1 }
        return keyGeneration
    }

    /// Whether the presence card proves custody of every generation the pin needs. When both lanes
    /// share a generation one advertised pair satisfies both, which falls out of the set compare.
    private static func advertises(
        _ required: Set<HydrangeaDecryptableProjectKey>, on presence: RunnerPresence
    ) -> Bool {
        guard !required.isEmpty else { return true }
        let advertised = Set(presence.decryptableProjectKeyGenerations.map {
            HydrangeaDecryptableProjectKey(
                projectUUID: $0.projectUUID, generation: normalized($0.generation))
        })
        return required.isSubset(of: advertised)
    }

    // MARK: - Between-turn rebalancing (Hydrangea)

    /// Hysteresis margin for between-turn rebalancing: a candidate must beat the current owner's
    /// load ratio by MORE than this to justify moving the session. At the default denominator
    /// (8), one running session is 0.125 — under the margin, so a single-session imbalance never
    /// moves anyone; two (0.25) does. The move itself shifts one session (source −0.125,
    /// destination +0.125), collapsing a just-over-margin gap to ~0, so a completed rebalance
    /// can't immediately re-trigger in reverse — no ping-pong.
    public static let rebalanceMargin = 0.15

    /// A presence card's load ratio — the same running/capacity fraction `rank` orders by
    /// (unbounded capacity ⇒ assume 8).
    public static func loadRatio(_ presence: RunnerPresence) -> Double {
        Double(presence.activeSessionCount) / max(Double(presence.maxConcurrent ?? 8), 1)
    }

    /// The load a host would be ranked on for a chat that needs the `demand` classes. Exactly
    /// ``loadRatio(_:)`` when `demand` is empty or the host publishes no environment profile, so
    /// a chat that needs no VM, or a host that predates profiles, ranks as it always has.
    ///
    /// Otherwise it is the highest of: the session ratio; each demanded class's ratio, counting
    /// waiting callers as occupying a slot (``EnvironmentClassCapacity/loadRatio``); and the
    /// memory pressure level. A class with no fixed count adds nothing of its own, which leaves
    /// memory pressure as its limit. A class the profile does not list at all is one the host
    /// cannot run, scored ``unservableLoad``: worse than any full host, but still eligible,
    /// because a chat that might use a VM can run on a host without one.
    public static func effectiveLoad(
        _ presence: RunnerPresence, demand: Set<EnvironmentClass> = []
    ) -> Double {
        let sessions = loadRatio(presence)
        guard !demand.isEmpty, let profile = presence.environmentProfile else { return sessions }
        var load = sessions
        for environmentClass in demand {
            guard let entry = profile.capacity(for: environmentClass) else {
                load = max(load, unservableLoad)
                continue
            }
            if let ratio = entry.loadRatio { load = max(load, ratio) }
        }
        if let memory = profile.hostPressure?.memory {
            load = max(load, memory.loadEquivalent)
        }
        return load
    }

    /// ``effectiveLoad(_:demand:)`` for a class the host cannot run at all. Finite, so load
    /// arithmetic never meets infinity or NaN.
    public static let unservableLoad = 10.0

    /// The demanded classes `presence` has no free slot for right now: full, waited on, or not
    /// served at all. Empty when the host publishes no profile, since that proves nothing is
    /// short. A class with no fixed count is never short here; memory pressure covers it.
    public static func classesShort(
        on presence: RunnerPresence, demand: Set<EnvironmentClass>
    ) -> Set<EnvironmentClass> {
        guard let profile = presence.environmentProfile else { return [] }
        return demand.filter { environmentClass in
            guard let entry = profile.capacity(for: environmentClass) else { return true }
            return entry.freeSlots == 0
        }
    }

    /// Where an idle Hydrangea-managed session should move between turns, if anywhere: the best
    /// eligible peer that beats the current owner's load by more than `rebalanceMargin`, or nil
    /// to stay put. Holders only (`.holderOnly` — a rebalance never clones or materializes a repo
    /// just to move a chat, regardless of advertised capability) and transfer-capable only (the
    /// move rides the session-transfer engine). The caller pre-excludes itself and the session's
    /// Hydrangea origin device via `excluding` (or by omitting them from `candidates`).
    ///
    /// `demand` is the environment classes the session is waiting for (its last turn queued on
    /// or was refused VM admission); load is then compared with ``effectiveLoad(_:demand:)``, so
    /// a session stuck behind a full class moves toward a host with a free slot. While any
    /// demanded class is short here, only a destination with a free slot of every short class
    /// qualifies: moving to a host just as full would only queue the session there instead. A
    /// destination with no profile proves no free slot.
    ///
    /// `holdsEnvironmentState` is true when the session has a VM on this host that is running, or
    /// suspended with a save that would restore. The transfer does not carry it, so moving throws
    /// that state away. Such a session moves only to get a slot it is waiting for, so some
    /// demanded class must be short here; evening out load is never reason enough. The caller
    /// passes false when a save is already known to be lost (the app's
    /// `MacVMSavedStateManifest.likelyRestoreFailureCause` names a cause).
    public static func rebalanceTarget(
        current: RunnerPresence, candidates: [Candidate], project: ProjectDescriptor,
        backend: BackendID? = nil, excluding: Set<String> = [],
        demand: Set<EnvironmentClass> = [], holdsEnvironmentState: Bool = false
    ) -> Pick? {
        var movable = candidates.filter(\.canReceiveSessionTransfer)
        let short = classesShort(on: current, demand: demand)
        if holdsEnvironmentState, short.isEmpty { return nil }
        if !short.isEmpty {
            movable = movable.filter {
                $0.presence.environmentProfile != nil
                    && classesShort(on: $0.presence, demand: short).isEmpty
            }
        }
        guard let best = rank(
            candidates: movable, project: project, backend: backend,
            excluding: excluding, cloneURL: nil, pin: nil, mode: .holderOnly,
            demand: demand).first,
            let candidate = movable.first(where: { $0.hostID == best.hostID })
        else { return nil }
        guard effectiveLoad(current, demand: demand)
            - effectiveLoad(candidate.presence, demand: demand) > rebalanceMargin
        else { return nil }
        return best
    }
}

extension HydrangeaMaterializationPin {
    /// Every project key generation a host must be able to read to walk this pin: one per lane,
    /// normalized (absent or zero means generation 1), collapsing to one when the lanes share it.
    public var requiredKeyGenerations: Set<HydrangeaDecryptableProjectKey> {
        Set([history, rootCheckout].map {
            HydrangeaDecryptableProjectKey(
                projectUUID: projectUUID,
                generation: MeshDispatchScorer.normalized($0.keyGeneration))
        })
    }

    /// How much of this pin a host holds, judged from that host's own heads report for the pin's
    /// project (its `HydrangeaHeadsReply.heads`). Only the pinned writer's project-scoped lanes
    /// count; a session lane or another writer's lane holds none of this closure.
    ///
    /// `.complete` needs both pinned heads exactly. `.partial` needs some head on the history lane
    /// — the pinned one, or an earlier or later position of the same writer's lane — because
    /// history is where nearly all of a project's bytes live; the root-checkout lane is a small
    /// working-state snapshot either way. Anything less is `.unknown`.
    public func shardResidency(in heads: [HydrangeaHead]) -> MeshDispatchScorer.ShardResidency {
        func lane(_ pinned: HydrangeaPinnedHead) -> [HydrangeaHead] {
            heads.filter {
                $0.key.projectUUID == pinned.projectUUID
                    && $0.key.stream == pinned.stream
                    && $0.key.sessionID == nil
                    && $0.ownerDeviceID == pinned.writerDeviceID
            }
        }
        func exact(_ pinned: HydrangeaPinnedHead) -> Bool {
            lane(pinned).contains {
                $0.manifestID == pinned.manifestID
                    && $0.ownerGeneration == pinned.ownerGeneration
                    && $0.snapshotSeq == pinned.snapshotSeq
                    && MeshDispatchScorer.normalized($0.keyGeneration)
                        == MeshDispatchScorer.normalized(pinned.keyGeneration)
            }
        }
        if exact(history), exact(rootCheckout) { return .complete }
        return lane(history).isEmpty ? .unknown : .partial
    }
}
