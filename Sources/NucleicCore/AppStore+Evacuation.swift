import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaNode

// "Evacuate this Mac" on the app side (docs/AGENT_EVACUATION.md R1, R5, R11, R13;
// hydrangea/docs/HYDRANGEA_EVACUATION_B1_PLAN.md §3.5): the store is the node's evacuation
// delegate, the bulk hand-off (`transferableSessions`, `moveSessionsToPeer`) is rebuilt on the
// node's plan and run, and the node's evacuation events leave a trail in the mesh log and the
// network activity. The same file wires the per-project automatic failover that the resuscitation
// monitor needs from the app: its opt-in and its observation evidence.

/// One live session with the app state the evacuation facts are built from. `AppStore.swift`
/// supplies these (it owns the controller table); everything below is plain mapping.
struct EvacuationSessionFacts {
    var session: Session
    var project: Project
    var isParentOfLiveChild: Bool
    /// The session controller's backend can park a turn at a durable step boundary (B2).
    var supportsStepBoundaries: Bool = false
}

/// A Mac a user can send everything to.
public struct EvacuationRefugeChoice: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
}

// MARK: - The delegate (R1)

extension AppStore: HydrangeaEvacuationDelegate {
    /// The sessions in `scope` this Mac owns, as the generic facts the planner reads:
    ///
    /// | Planner field | Where it comes from |
    /// |---|---|
    /// | `eligibility` | the transfer engine's own facts: turn in flight, shared-trunk project, worktree/branch/base, nested, parent of a live child |
    /// | `repoShapeReject` | `TransferGitProbe.repoShape` on the project root, once per project per call |
    /// | `hasUnshippedWork` | the session has a diff against its base, or commits ahead of it |
    /// | `estimatedPayloadBytes` | the transcript's size on disk (the worktree bundle is not sized) |
    /// | `startedLocally` | the session did not arrive from another Mac |
    /// | `postTurnPipelineBusy` | the merge queue has the session queued or merging (autoship's "Shipping…") |
    /// | `composerDraftActive` | someone is typing a follow-up to it |
    /// | `shardResidencyByHost` | left empty: unknown, which the scorer reads as no preference |
    public func evacuationCandidates(
        scope: HydrangeaEvacuationScope
    ) async -> [HydrangeaEvacuationCandidate] {
        let facts = await evacuationSessionFacts().filter { scope.contains($0.session.id) }
        return await evacuationCandidates(from: facts)
    }

    func evacuationCandidates(
        from facts: [EvacuationSessionFacts]
    ) async -> [HydrangeaEvacuationCandidate] {
        var shapes: [String: TransferRejectReason?] = [:]
        var candidates: [HydrangeaEvacuationCandidate] = []
        for fact in facts {
            let root = fact.project.rootPath
            if shapes[root] == nil {
                shapes[root] = .some((try? await TransferGitProbe().repoShape(rootPath: root))?.rejectReason)
            }
            let id = fact.session.id
            candidates.append(Self.evacuationCandidate(
                from: fact, descriptor: descriptor(for: fact.project),
                repoShapeReject: shapes[root] ?? nil, shipStatus: shipStatuses[id],
                composerEditing: composerTypingBySession[id]?.editing == true,
                payloadBytes: Self.fileSize(atPath: fact.session.transcriptPath)))
        }
        return candidates
    }

    /// The pure mapping from the app's session state onto the node's generic fields.
    static func evacuationCandidate(
        from fact: EvacuationSessionFacts, descriptor: ProjectDescriptor,
        repoShapeReject: TransferRejectReason?, shipStatus: ShipStatus?,
        composerEditing: Bool, payloadBytes: Int64
    ) -> HydrangeaEvacuationCandidate {
        let session = fact.session
        // A mid-turn session is evacuated by step handoff (B2): the backend's step-boundary
        // capability plus the request flag lift `notQuiescent`; a session without the capability
        // still strands there. Quiescent sessions are unaffected.
        let eligibility = TransferSourceEligibilityFacts(
            hasTurnInFlight: session.status.hasTurnInFlight,
            nvrsionActive: fact.project.nvrsionActive,
            hasWorktree: session.worktreePath != nil,
            hasBranch: session.branch != nil,
            hasBaseSHA: session.baseSHA != nil,
            isNested: session.parentSessionID != nil,
            isParentOfLiveChild: fact.isParentOfLiveChild,
            supportsStepBoundaries: fact.supportsStepBoundaries,
            stepHandoffRequested: session.status.hasTurnInFlight)
        let shipping: Bool
        switch shipStatus {
        case .queued, .merging: shipping = true
        default: shipping = false
        }
        return HydrangeaEvacuationCandidate(
            sessionID: session.id, projectDescriptor: descriptor, backend: session.backend,
            eligibility: eligibility, repoShapeReject: repoShapeReject,
            hasUnshippedWork: (session.diffStat?.filesChanged ?? 0) > 0 || (session.ahead ?? 0) > 0,
            estimatedPayloadBytes: payloadBytes,
            startedLocally: session.arrivedFromDeviceID == nil,
            postTurnPipelineBusy: shipping, composerDraftActive: composerEditing)
    }

    private static func fileSize(atPath path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// One summary per run (R16): the mesh log and the activity list. The per-session rows
    /// already carry their own entries from `foldHydrangeaEvacuation`.
    public func evacuationDidFinish(_ run: HydrangeaEvacuationRun) async {
        let moved = run.movedCount, stranded = run.strandedCount
        let summary = Self.evacuationSummary(moved: moved, stranded: stranded, cancelled: run.cancelled)
        meshDiag(.transfer, level: stranded > 0 ? .warning : .info, "evacuation finished: \(summary)")
        noteNetworkActivity(
            kind: .transfer, direction: .outbound, items: max(moved + stranded, 1),
            summary: "Evacuation: \(summary)", level: stranded > 0 ? .warning : .info,
            state: .idle)
    }

    /// "5 moved, 1 stranded" or "Cancelled: 2 moved, 3 left here".
    public static func evacuationSummary(moved: Int, stranded: Int, cancelled: Bool) -> String {
        if cancelled { return "Cancelled: \(moved) moved, \(stranded) left here" }
        switch (moved, stranded) {
        case (0, 0): return "Nothing to move"
        case (_, 0): return "\(moved) moved"
        case (0, _): return "\(stranded) stranded"
        default: return "\(moved) moved, \(stranded) stranded"
        }
    }
}

// MARK: - The bulk hand-off, rebuilt on the evacuation path (R11)

extension AppStore {
    /// The sessions eligible to hand off to a peer Mac right now (mesh P5 bulk hand-off): live,
    /// non-archived, quiescent, standalone (not a nested child or a parent of a live child), not
    /// already moving, and in a repository the transfer engine accepts. These are the sessions the
    /// node's plan does not strand for a reason of their own; having no peer to go to right now
    /// (`noRefuge`) is a fact about the mesh and keeps a session listed.
    ///
    /// With the node running this is its plan for every session; before it starts, the planner's
    /// own source-side rules are applied to the same candidates.
    public func transferableSessions() async -> [SessionSummary] {
        let facts = await evacuationSessionFacts()
        var strands: [SessionID: HydrangeaStrandReason?] = [:]
        if let node = hydrangeaNode {
            let plan = await node.evacuationPlan(HydrangeaEvacuationRequest(scope: .all))
            for row in plan.rows { strands[row.sessionID] = .some(row.stranded) }
        } else {
            for candidate in await evacuationCandidates(from: facts) {
                strands[candidate.sessionID] = .some(HydrangeaEvacuationPlanner.rejection(of: candidate))
            }
        }
        return facts
            .filter { fact in
                guard let strand = strands[fact.session.id] else { return false }
                return Self.isTransferable(strandReason: strand)
            }
            .map { SessionSummary($0.session, pendingApprovalCount: 0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    static func isTransferable(strandReason: HydrangeaStrandReason?) -> Bool {
        guard let strandReason else { return true }
        return strandReason == .noRefuge || strandReason == .refusedEverywhere
    }

    /// Hand several sessions off to one peer Mac (mesh P5): one evacuation run over exactly these
    /// sessions with the peer as every row's chosen refuge. Failures are aggregated into one
    /// `lastError` rollup rather than a burst of alerts. Returns the counts.
    @discardableResult
    public func moveSessionsToPeer(
        _ ids: [SessionID], to peerDeviceID: String, label: String
    ) async -> (moved: Int, failed: Int) {
        guard !ids.isEmpty else { return (0, 0) }
        var moved = 0, failed = 0
        var firstFailure: String?
        if let node = hydrangeaNode {
            do {
                let run = try await node.evacuate(HydrangeaEvacuationRequest(
                    scope: .sessions(ids), sendAllTo: peerDeviceID))
                for id in ids {
                    switch run.outcomes[id] {
                    case .some(let outcome) where outcome.countsAsMoved:
                        moved += 1   // `movedAckPending` too: durably moved, recovery finishes it
                    case .some(let outcome):
                        failed += 1
                        if firstFailure == nil { firstFailure = Self.evacuationOutcomeMessage(outcome) }
                    case nil:
                        failed += 1
                        if firstFailure == nil { firstFailure = "That chat isn't ready to move." }
                    }
                }
            } catch {
                failed = ids.count
                firstFailure = Self.evacuationErrorMessage(error)
            }
        } else {
            failed = ids.count
            firstFailure = "The mesh isn't running."
        }
        if failed > 0 {
            let total = moved + failed
            lastError = moved == 0
                ? "Couldn't hand off to \(label). \(firstFailure ?? "")"
                : "Handed \(moved) of \(total) off to \(label). \(firstFailure ?? "")"
        }
        return (moved, failed)
    }

    // MARK: Words

    /// Why a session stays on this Mac, in the user's words (R13).
    public static func evacuationStrandMessage(_ reason: HydrangeaStrandReason) -> String {
        switch reason {
        case .notQuiescent: "Waiting for its turn to finish"
        case .nestedOrParent: "Part of a stack of dependent sessions"
        case .noWorktree: "It has no worktree and branch of its own to carry"
        case .shallowRepo: "Its repository is a shallow clone"
        case .partialClone: "Its repository is a partial clone"
        case .lfsRepo: "Its repository uses Git LFS"
        case .submoduleRepo: "Its repository has submodules"
        case .noRefuge: "No other Mac can take it right now"
        case .refusedEverywhere: "Every Mac it could go to refused it"
        case .pipelineBusy: "Still shipping its last turn"
        case .transferFailed: "The move failed"
        case .cancelled: "Cancelled before it moved"
        case .inFlight: "It is already being moved"
        case .budget: "There was not enough time to move it"
        case .windDownFailed: "Its turn would not stop"
        case .sleep: "This Mac went to sleep first"
        default:
            // The shared-trunk reason and any a newer node adds read from their raw value.
            reason.rawValue == TransferRejectReason.nvrsion.rawValue
                ? "It works in the project's shared trunk, so it has no worktree of its own"
                : "It could not be moved (\(reason.rawValue))"
        }
    }

    public static func evacuationOutcomeMessage(_ outcome: HydrangeaEvacuationOutcome) -> String {
        switch outcome {
        case .moved, .movedAckPending: "Moved."
        case .refused(let reason): evacuationStrandMessage(HydrangeaStrandReason(reason))
        case .stranded(let reason): evacuationStrandMessage(reason)
        case .cancelled: evacuationStrandMessage(.cancelled)
        }
    }

    public static func evacuationErrorMessage(_ error: Error) -> String {
        switch error {
        case HydrangeaEvacuationError.unavailable: "The mesh isn't running."
        case HydrangeaEvacuationError.alreadyRunning: "An evacuation is already in progress."
        case HydrangeaEvacuationError.unsupportedUrgency: "That kind of evacuation isn't supported yet."
        default: "The move failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - What the sheet drives

extension AppStore {
    /// Whether the node is up to plan and run an evacuation.
    public var canEvacuate: Bool { hydrangeaNode != nil }

    /// What an evacuation of `request.scope` would do right now; nil before the node starts.
    public func evacuationPlan(
        _ request: HydrangeaEvacuationRequest
    ) async -> HydrangeaEvacuationPlan? {
        await hydrangeaNode?.evacuationPlan(request)
    }

    /// Runs `request`, returning once every row has its outcome.
    public func runEvacuation(_ request: HydrangeaEvacuationRequest) async throws -> HydrangeaEvacuationRun {
        guard let node = hydrangeaNode else { throw HydrangeaEvacuationError.unavailable }
        return try await node.evacuate(request)
    }

    public func cancelEvacuation(_ id: HydrangeaEvacuationID) async {
        await hydrangeaNode?.cancelEvacuation(id)
    }

    /// A new subscription to the node's evacuation progress; nil before the node starts.
    public func evacuationEventStream() -> AsyncStream<HydrangeaEvacuationEvent>? {
        hydrangeaNode?.evacuationEvents
    }

    /// The Macs "Send everything to…" offers: connected and willing to receive a session.
    public var evacuationRefugeChoices: [EvacuationRefugeChoice] {
        meshPeers
            .filter { $0.connected && $0.canReceiveSessionTransfer }
            .map { EvacuationRefugeChoice(id: $0.deviceID, label: meshHostLabel($0.deviceID)) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// A session's title and project name for the sheet's rows.
    public func evacuationRowLabel(_ id: SessionID) -> (title: String, project: String) {
        guard let summary = summaries.first(where: { $0.id == id }) else { return (id.short, "") }
        return (summary.title, project(summary.projectID)?.name ?? "")
    }
}

// MARK: - The trail of a run (the `.evacuation` event arm)

extension AppStore {
    /// One mesh-log line per event, and an activity entry where the user would want one: the run
    /// starting, a session staying behind, and the moves that landed. The per-move "Moved to"
    /// rows of the activity feed come from the transfer's own teardown, as for any move.
    func foldHydrangeaEvacuation(_ event: HydrangeaEvacuationEvent) {
        func title(_ id: SessionID) -> String { "\"\(evacuationRowLabel(id).title)\"" }
        switch event {
        case .started(let plan):
            let movable = plan.movable.count, stranded = plan.stranded.count
            meshDiag(.transfer,
                "evacuation started: \(movable) to move, \(stranded) staying")
            noteNetworkActivity(
                kind: .transfer, direction: .outbound, items: max(movable, 1),
                summary: "Evacuating this Mac: \(movable) session\(movable == 1 ? "" : "s") to move")
        case .moving(let sessionID, let refuge):
            meshDiag(.transfer, "evacuation: \(title(sessionID)) moving to \(meshHostLabel(refuge))")
        case .moved(let sessionID, let outcome):
            var refuge = ""
            var pending = false
            switch outcome {
            case .moved(let host): refuge = host
            case .movedAckPending(let host): refuge = host; pending = true
            default: break
            }
            meshDiag(.transfer,
                "evacuation: \(title(sessionID)) moved to \(meshHostLabel(refuge))"
                    + (pending ? " (ack pending)" : ""))
            noteNetworkActivity(
                kind: .transfer, peerID: refuge, direction: .outbound,
                summary: pending ? "Evacuated session: acknowledgement pending" : "Evacuated session",
                state: .idle)
        case .stranded(let sessionID, let reason):
            let why = Self.evacuationStrandMessage(reason)
            meshDiag(.transfer, level: .warning,
                "evacuation: \(title(sessionID)) stays here", detail: why)
            noteNetworkActivity(
                kind: .transfer, direction: .outbound, summary: "Session stayed on this Mac: \(why)",
                level: .warning, state: .failed)
        case .cancelled:
            meshDiag(.transfer, level: .warning, "evacuation: cancelled; moves in flight finish")
        case .finished:
            break   // `evacuationDidFinish` records the one summary per run.
        }
    }
}

// MARK: - Automatic failover (B4's activation port, adopted)

/// The automatic failover's activation port with its one call run on the session-attribution lane.
/// The wrapped store's atomic ownership compare-and-set is called unchanged inside the lane body;
/// this adds only the serialization. `serialize` must run `body` alone on the lane.
struct LaneSerializedResuscitationActivation: HydrangeaResuscitationActivationPersistence {
    private let base: any HydrangeaResuscitationActivationPersistence
    private let serialize: @Sendable (@Sendable () async throws -> Bool) async throws -> Bool

    init(
        _ base: any HydrangeaResuscitationActivationPersistence,
        serialize: @escaping @Sendable (@Sendable () async throws -> Bool) async throws -> Bool
    ) {
        self.base = base
        self.serialize = serialize
    }

    func activateResuscitation(
        _ activation: TransferDestinationActivation,
        expectedOwner: SessionOwnership, claimingOwner: SessionOwnership
    ) async throws -> Bool {
        let base = base
        return try await serialize {
            try await base.activateResuscitation(
                activation, expectedOwner: expectedOwner, claimingOwner: claimingOwner)
        }
    }
}

extension AppStore {
    static let automaticFailoverDefaultsKey = "nucleic.resuscitation.automaticProjectIDs"

    /// The projects whose chats this Mac rebuilds on its own when their owner is confirmed gone.
    /// Opt-in per project, default empty (AGENT_RESUSCITATION decision 5). Kept in
    /// `UserDefaults`: it is a per-Mac choice, like the preferred refuges, not project content.
    public var automaticFailoverProjectIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.automaticFailoverDefaultsKey) ?? [])
    }

    public func projectAutomaticFailover(_ projectID: ProjectID) -> Bool {
        automaticFailoverProjectIDs.contains(projectID.rawValue)
    }

    /// Opts `projectID` in or out, then tells the node, installing its monitor the first time any
    /// project is opted in.
    public func setProjectAutomaticFailover(_ projectID: ProjectID, enabled: Bool) async {
        var ids = automaticFailoverProjectIDs
        if enabled { ids.insert(projectID.rawValue) } else { ids.remove(projectID.rawValue) }
        UserDefaults.standard.set(ids.sorted(), forKey: Self.automaticFailoverDefaultsKey)
        await applyHydrangeaAutomaticFailover()
    }

    /// `base` with each activation run alone on the session-attribution lane. The lane body is the
    /// store's own compare-and-set call, so the atomic ownership check is untouched and nothing in
    /// the body re-enters the lane.
    func laneSerializedResuscitationActivation(
        _ base: any HydrangeaResuscitationActivationPersistence
    ) -> LaneSerializedResuscitationActivation {
        LaneSerializedResuscitationActivation(base, serialize: { [weak self] body in
            guard let self else { return try await body() }
            return try await self.withSessionAttributionLane { try await body() }
        })
    }

    /// Hands the node the persisted opt-in set, and installs the automatic monitor when the set is
    /// non-empty. Called once the device identity resolves and again when the set changes. An
    /// empty set installs nothing, so the default build runs no monitor at all.
    func applyHydrangeaAutomaticFailover() async {
        await reconcileStandbyPrewarm()
        guard let node = hydrangeaNode else { return }
        let ids = automaticFailoverProjectIDs
        if !ids.isEmpty, !hydrangeaAutomaticFailoverInstalled,
           let localDeviceID = hydrangeaOwnerDeviceIDProvider.value(),
           let rawActivation = database as? any HydrangeaResuscitationActivationPersistence
        {
            // The automatic path's compare-and-set insert is a session-row write like the manual
            // path's `activateDestination`, so it runs on the attribution lane too: a mirror-only
            // rescue must not land a row between a reconciliation's snapshot and its read-back.
            let activation = laneSerializedResuscitationActivation(rawActivation)
            hydrangeaAutomaticFailoverInstalled = true
            await node.installResuscitationMonitor(
                localDeviceID: localDeviceID,
                environment: HydrangeaResuscitationMonitorEnvironment(
                    observations: { [weak self] in
                        try await self?.automaticFailoverObservations(localDeviceID: localDeviceID) ?? []
                    },
                    probe: { [weak self] ownerDeviceID in
                        await self?.confirmOwnerGone(ownerDeviceID)
                            ?? .unreachable("this Mac's store is gone")
                    }),
                resuscitator: makeHydrangeaResuscitator(localDeviceID: localDeviceID, node: node),
                activation: activation)
        }
        await node.setResuscitationPolicy(HydrangeaResuscitationPolicy(automaticProjectIDs: ids))
    }

    /// The monitor's view of every peer session this Mac could rebuild. This Mac is a member,
    /// judged on what it can verify itself (the mirror, the project, the relay); a peer is one
    /// only when its presence advertises standby coverage of the session at the owner's
    /// generation (`HydrangeaStandbyEvidence`, B5 §5.3). With no coverage anywhere — every mesh
    /// without a Standby Mac — this Mac is the only member, as before, and two surviving Macs can
    /// both rebuild a session; the owner fence settles that. When the Standby Mac covers it, the
    /// monitor takes its 3 s standby debounce instead of the 45 s fallback.
    func automaticFailoverObservations(
        localDeviceID: String
    ) async throws -> [HydrangeaResuscitationObservation] {
        await reconcileStandbyPrewarm()
        var observations: [HydrangeaResuscitationObservation] = []
        let relayReachable = syncActiveTransports.contains(.relay)
        for candidate in (resuscitationCandidates ?? [:]).values {
            // A session already running here (a rescue that just landed) is no longer a candidate.
            if try await database.sessionOwnership(
                id: candidate.sessionID, localDeviceID: localDeviceID)?.ownerDeviceID == localDeviceID
            { continue }
            let eligibility = await resuscitationEligibility(candidate)
            let projectID = ProjectID(rawValue: candidate.summary.projectID)
            let ownerConnected = meshPeers.contains {
                $0.deviceID == candidate.ownerDeviceID && $0.connected
            }
            let local = HydrangeaResuscitationMember(
                deviceID: localDeviceID, canResuscitate: true,
                holdsProject: projectsHoldingForResuscitation(projectID),
                mirrorComplete: eligibility == .eligible, relayReachable: relayReachable)
            let evidence = await hydrangeaNode?.standbyEvidence(for: candidate, local: local)
            observations.append(HydrangeaResuscitationObservation(
                candidate: candidate, ownerConnected: ownerConnected,
                standbyCovered: evidence?.standbyCovered ?? false,
                eligibility: eligibility,
                members: evidence?.members ?? [local],
                designatedBackup: Self.designatedBackup(
                    covering: evidence?.designatedBackup, summary: candidate.summary)))
        }
        return observations
    }

    /// The standby the monitor prefers for one observation (B6): the evidence's designated backup
    /// (the owner's elected standby, or this Mac's "Standby Mac" when the owner names none, when
    /// that Mac covers the session), else the standby on the owner's last published summary, which
    /// the ledger keeps after the owner dies. The monitor ignores a name that is not an eligible
    /// member, and its policy's backup applies only when this is nil.
    static func designatedBackup(covering: String?, summary: WireSessionSummary) -> String? {
        if let covering, !covering.isEmpty { return covering }
        guard let named = summary.standbyDeviceID, !named.isEmpty else { return nil }
        return named
    }

    private func projectsHoldingForResuscitation(_ projectID: ProjectID) -> Bool {
        project(projectID) != nil
    }
}
