import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaConvergence
import HydrangeaHostSensing
import HydrangeaNode

/// Live project convergence (docs/HYDRANGEA_MATERIALIZATION.md for the lanes it reads;
/// hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md for the phases). The node runs it now: the
/// follow loop that turns another writer's newer history and root heads into this Mac's refs and
/// files (`ProjectConvergenceFollower`, in the SDK), watcher-triggered capture of every project
/// root and chat worktree, and the standby coverage presence advertises. This Mac only says what
/// it holds, through `HydrangeaConvergenceHostDelegate`.
extension AppStore: HydrangeaConvergenceHostDelegate {
    /// Every local project, with the origin namespaces a materialized copy is bound to. The root
    /// checkout's uncommitted state follows the device the copy was materialized from; a project
    /// with no binding is an origin and follows refs only.
    public func convergenceProjects() async -> [HydrangeaConvergenceProject] {
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        return projects.map { convergenceProject($0, bindings: bindings) }
    }

    /// The FSEvents watcher on a Mac and inotify on a Linux runner. Tests that fake the node's
    /// dependencies watch nothing, as they read no host condition either; the node then scans with
    /// `git status`, and only while durability is producing.
    public func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? {
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return nil }
        #if os(macOS)
        return DarwinFSEventsTreeChangeSource()
        #elseif os(Linux)
        return LinuxInotifyTreeChangeSource()
        #else
        return nil
        #endif
    }

    /// Whether a materialized copy follows its root source's root lane (B5 §3.2): ops apply to
    /// the root checkout as they happen, a local version they replace backed up first. On since
    /// phase 1's applied marker moves with the lane (a pin older than the lane's state is skipped,
    /// and lane-applied files are not mistaken for local work); `nucleic.convergence.rootLanes`
    /// = false turns it off. Tests with fake node dependencies run no lanes.
    public func followsRootLanes() async -> Bool {
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return false }
        return Self.convergenceFlag(Self.rootLanesDefaultsKey, default: true)
    }

    /// Whether this Mac's root lane streams a device-user edit only while it holds the path's
    /// implicit lock (B5 phase 4). Off until the status surface for parked edits exists:
    /// `nucleic.convergence.implicitLocks` = true turns it on.
    public func implicitPathLocks() async -> Bool {
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return false }
        return Self.convergenceFlag(Self.implicitLocksDefaultsKey, default: false)
    }

    /// Where the parked-edit panel reads from (B5 phase 4's status surface): the node's own parked
    /// state, with Retry and Discard, while this Mac runs a node. With none it is a read-only scan
    /// of the aside copies under the durability store; see `ParkedEditsDiskScanner` for what that
    /// can and cannot say.
    public func parkedEditsProvider() -> any ParkedEditsProviding {
        guard let node = hydrangeaNode else {
            return ParkedEditsDiskScanner(durabilityStoreRoot: hydrangeaDurabilityStoreRoot)
        }
        return ParkedEditsNodeProvider(
            list: {
                await node.parkedEdits().map {
                    ParkedEdit(
                        projectUUID: $0.namespace, path: $0.path, since: $0.since,
                        copies: max(1, $0.copies), holder: $0.holder, lastAsked: $0.lastAsked,
                        lease: $0.lease.map {
                            ParkedEditLease(
                                leaseID: $0.leaseID, grantorDeviceID: $0.grantorDeviceID,
                                opSeq: $0.opSeq)
                        })
                }
            },
            retryProject: { namespace in await node.retryParkedEdits(namespace: namespace) },
            discardPath: { namespace, path in
                await node.discardParkedEdit(namespace: namespace, path: path)
            })
    }

    /// Hydrangea namespace to project name for the parked-edit panel: a project's own namespace
    /// and the source namespaces a materialized copy is bound to.
    public func parkedEditProjectNames() async -> [UUID: String] {
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        var names: [UUID: String] = [:]
        for project in projects {
            for namespace in convergenceProject(project, bindings: bindings).namespaces
            where names[namespace] == nil {
                names[namespace] = project.name
            }
        }
        return names
    }

    static let rootLanesDefaultsKey = "nucleic.convergence.rootLanes"
    static let implicitLocksDefaultsKey = "nucleic.convergence.implicitLocks"

    /// A boolean convergence setting: the stored value, else `default`.
    static func convergenceFlag(
        _ key: String, default fallback: Bool, defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    /// Every peer session this Mac's ledger could rebuild, whether its copy is complete now (the
    /// same eligibility a manual Resuscitate checks), and the standby its owner last named, which
    /// is what tells this Mac to follow its lane (B6).
    public func standbyCandidates() async -> [HydrangeaStandbyCandidate] {
        await reconcileStandbyPrewarm()
        var result: [HydrangeaStandbyCandidate] = []
        for candidate in (resuscitationCandidates ?? [:]).values {
            let eligibility = await resuscitationEligibility(candidate)
            // The owner's project ID names the namespace its lane is sealed under.
            let projectID = candidate.summary.projectID
            result.append(HydrangeaStandbyCandidate(
                sessionID: candidate.sessionID, ownerDeviceID: candidate.ownerDeviceID,
                ownerGeneration: candidate.ownership.generation,
                complete: eligibility == .eligible,
                projectUUID: UUID(uuidString: projectID)
                    ?? HydrangeaService.derivedUUID(fromLegacyID: projectID),
                branch: candidate.summary.branch.isEmpty ? nil : candidate.summary.branch,
                standbyDeviceID: candidate.summary.standbyDeviceID))
        }
        return result
    }

    /// The chats this Mac owns that get a warm standby (B6): every live one durability captures,
    /// except in a project that opts out of resuscitation (decision 5's per-project opt-out).
    public func standbySessions() async -> [HydrangeaStandbySession] {
        let local = localProjectIDsByUUID()
        return await hydrangeaCapturableSessionInputs().compactMap { input in
            guard let projectID = local[input.project.uuid],
                !projectOptsOutOfResuscitation(projectID)
            else { return nil }
            return HydrangeaStandbySession(
                sessionID: SessionID(rawValue: input.sessionID), projectID: projectID.rawValue,
                projectUUID: input.project.uuid, ownerGeneration: input.ownerGeneration)
        }
    }

    /// The node's election moved these chats' standbys: republish their rows, so the new standby
    /// reads its name on the summary and starts following, and the old one lets go. It is also
    /// the one callback for a chat's lease grantors moving (C5 P4: a lease granted, released or
    /// lost), whose republished row carries `leaseGrantorIDs` (`publishedLeaseGrantorIDs`).
    public func standbyAssignmentsChanged(_ sessions: [SessionID]) async {
        for id in sessions { broadcastSessionFacetChange(id) }
        await reconcileStandbyPrewarm()
    }

    /// The follower's periodic pass drives both election changes and idle expiry. A lane at a
    /// temporary path is not a prepared backend workspace. The current node reports unstaged;
    /// slice 2 will publish final-path/native identities under the standby lease.
    func reconcileStandbyPrewarm() async {
        var observations: [AgentPrewarmObservation] = []
        var identities: [SessionID: AgentPrewarmIdentity] = [:]
        if let node = hydrangeaNode, let local = hydrangeaOwnerDeviceIDProvider.value() {
            for candidate in (resuscitationCandidates ?? [:]).values {
                guard candidate.summary.standbyDeviceID == local,
                      (try? await database.sessionOwnership(
                        id: candidate.sessionID, localDeviceID: local))?.ownerDeviceID != local,
                      candidate.summary.backend != .claudeCode || ClaudePrewarmSettings.enabled,
                      let material = await node.preparedLaneMaterial(for: candidate.sessionID),
                      material.nativeFilesStaged, let nativePath = material.nativePath,
                      let nativeRevision = material.nativeRevision,
                      let nativeID = material.backendSessionID,
                      let workspaceGeneration = material.workspaceGeneration else { continue }
                let identity = AgentPrewarmIdentity(
                    sessionID: candidate.sessionID, ownerGeneration: candidate.ownership.generation,
                    workspaceGeneration: workspaceGeneration,
                    transcriptCursor: candidate.summary.lastSeq, worktree: material.checkoutPath,
                    nativePath: nativePath, nativeRevision: nativeRevision, backendSessionID: nativeID,
                    laneCursor: material.laneOpSeq)
                identities[candidate.sessionID] = identity
                observations.append(AgentPrewarmObservation(
                    identity: identity, elected: true,
                    optedOut: projectOptsOutOfResuscitation(
                        ProjectID(rawValue: candidate.summary.projectID)),
                    standbyPresent: true, materialStagedAtFinalPath: true,
                    lastActivity: candidate.summary.updatedAt))
            }
        }
        hydrangeaPrewarmIdentities = identities
        await hydrangeaPrewarmPolicy.reconcile(observations, now: now()) { [weak self] identity in
            try await self?.prepareStandbyBackend(identity)
        }
    }

    /// Activation is after the persisted claim. Merely restoring a lane never releases input.
    func promotedStandbyBackend(for session: Session) async -> (any AgentBackend)? {
        guard let identity = hydrangeaPrewarmIdentities.removeValue(forKey: session.id),
              identity.worktree == session.worktreePath,
              identity.backendSessionID == session.backendSessionID,
              identity.transcriptCursor == session.lastSeq,
              let local = hydrangeaOwnerDeviceIDProvider.value(),
              let owner = try? await database.sessionOwnership(id: session.id, localDeviceID: local),
              owner.ownerDeviceID == local else {
            await hydrangeaPrewarmPolicy.discard(session.id)
            return nil
        }
        let credentials = NucleicCredentialPort(sources: .init(claude: claudeCredentialBroker))
        return await hydrangeaPrewarmPolicy.promote(identity, claimedGeneration: owner.generation) {
            _ = try await credentials.agentEnvironment(for: session.backend, placement: .host)
        }
    }

    /// Each local project's Hydrangea namespace, to the project.
    private func localProjectIDsByUUID() -> [UUID: ProjectID] {
        Dictionary(
            projects.map { (convergenceProject($0, bindings: []).projectUUID, $0.id) },
            uniquingKeysWith: { first, _ in first })
    }

    /// A live chat worktree this Mac owns, as its lane serves it to the standby (B5 §4.1): the same
    /// sessions durability captures, so a moving, archived or finished chat streams nothing. The
    /// standby is the one this Mac stamps on the session's summary.
    public func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        guard let input = await hydrangeaCapturableSessionInputs()
            .first(where: { $0.sessionID == id.rawValue })
        else { return nil }
        let optedOut = localProjectIDsByUUID()[input.project.uuid]
            .map(projectOptsOutOfResuscitation) ?? false
        return HydrangeaSessionWorktree(
            sessionID: id, path: input.worktreePath, branch: input.branch,
            projectUUID: input.project.uuid, ownerGeneration: input.ownerGeneration,
            standbyDeviceID: Self.publishedStandbyDeviceID(
                elected: hydrangeaNode.map { $0.electedStandby(for: id) } ?? hydrangeaStandbyDeviceID,
                localDeviceID: hydrangeaOwnerDeviceIDProvider.value(), movedAway: false,
                optedOut: optedOut))
    }

    /// Where this Mac keeps its standby lane of a peer's chat (B5 §3.4): `<worktree base>/.lanes/
    /// <session>` of the local project whose namespaces hold the chat's project, so the lane sits
    /// on the worktrees' filesystem and promotion is a rename. The worktree base is under the
    /// git-excluded `.nucleic/`, and `Slug.sanitize` never yields `.lanes`, so a lane never
    /// collides with a chat's own worktree. `WorktreeManager.reconcile` never reports a lane as
    /// an orphan. Nil (the node's own directory) when no local project holds the namespace.
    public func laneCheckoutPath(project: UUID, session: SessionID) async -> String? {
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        guard let local = projects.first(where: {
            $0.archivedAt == nil
                && convergenceProject($0, bindings: bindings).namespaces.contains(project)
        }) else { return nil }
        return HydrangeaLanePlacement.path(
            worktreeBase: local.resolvedWorktreeBase, session: session)
    }

    /// The native resume file of a chat this Mac owns, which its standby lane streams as
    /// `nativeAppend` (B5 §3.5): Claude Code's JSONL, found by the same rule undo and transfer
    /// use. Its relative path is the one under the CLI's home (`projects/<dir>/<id>.jsonl`), which
    /// is what a standby's promotion places it under. Nil while no file can be located.
    public func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        guard let native = await hydrangeaLaneNativeTranscript(id) else { return nil }
        let components = native.url.pathComponents
        let relative = components.count >= 3
            ? components.suffix(3).joined(separator: "/") : native.url.lastPathComponent
        return HydrangeaNativeTranscriptLocation(
            url: native.url, backendSessionID: native.backendSessionID, relativePath: relative)
    }

    /// `SessionSummary.standbyDeviceID` (B5 §5.2): the owner's own statement of its standby, so
    /// every observer, and the resuscitation ledger after the owner dies, reads one designation.
    /// Since B6 it is the node's per-session election (`HydrangeaNode.electedStandby(for:)`,
    /// the "Standby Mac" pinning it), and nil whenever no peer qualifies, it names this Mac, the
    /// session has moved away, or its project opts out of resuscitation: a nil key is not
    /// encoded, so every summary without a standby is byte-identical to before.
    static func publishedStandbyDeviceID(
        elected: String?, localDeviceID: String?, movedAway: Bool, optedOut: Bool = false
    ) -> String? {
        guard !movedAway, !optedOut, let elected, !elected.isEmpty, elected != localDeviceID
        else { return nil }
        return elected
    }

    func publishedStandbyDeviceID(for session: Session) -> String? {
        Self.publishedStandbyDeviceID(
            // The node's answer, pin included; without a node, the pin alone (B5).
            elected: hydrangeaNode.map { $0.electedStandby(for: session.id) }
                ?? hydrangeaStandbyDeviceID,
            localDeviceID: hydrangeaOwnerDeviceIDProvider.value(),
            movedAway: session.movedToDeviceID != nil,
            optedOut: projectOptsOutOfResuscitation(session.projectID))
    }

    /// The `.lane` code source of a resuscitation (B6): this Mac's standby lane of the session,
    /// adopted as the worktree in place (B5 §3.6), with the native resume file placed from the
    /// lane's verified copy where the resuscitator names a placement. Nil when there is no usable
    /// lane; the resuscitator then restores from shards (`restoreResuscitatedWorktree`). The
    /// resuscitator commits or puts back the adoption (`finishSessionLanePromotion`).
    ///
    /// A lane rolled back to a backend checkpoint returns it (`HydrangeaLaneRestore.checkpoint`):
    /// once the session is active, the resuscitator decides from the trace whether the step after
    /// it is re-run from there or put to the user (B7, `resuscitatedSessionRedo`).
    func restoreResuscitatedLane(
        node: HydrangeaNode, request: HydrangeaLaneRestoreRequest
    ) async -> HydrangeaLaneRestore? {
        // The current adoption renames/restores material. An attach against its old path/cursor
        // must be discarded before that mutation. Only a verified final-path attach can survive.
        let material = await node.preparedLaneMaterial(for: request.sessionID)
        if material?.nativeFilesStaged != true
            || hydrangeaPrewarmIdentities[request.sessionID]?.worktree != request.worktree.path
            || hydrangeaPrewarmIdentities[request.sessionID]?.ownerGeneration != request.ownerGeneration
        {
            hydrangeaPrewarmIdentities[request.sessionID] = nil
            await hydrangeaPrewarmPolicy.discard(request.sessionID)
        }
        guard let restored = await node.promoteSessionLaneRestore(
            request.sessionID, projectRoot: request.projectRoot, worktree: request.worktree,
            branch: request.branch, ownerGeneration: request.ownerGeneration,
            rollBackToCheckpoint: request.rollBackToCheckpoint,
            nativePlacement: request.nativePlacement)
        else { return nil }
        let at = restored.rolledBackToStep.map { "step \($0)" } ?? "its tip"
        let native = restored.nativeTranscript == nil ? "native file from shards" : "native file from the lane"
        let redo = restored.checkpoint == nil ? "" : ", checkpoint kept for a re-run"
        meshDiag(.transfer,
            "resuscitate: \(request.sessionID.short) restored from its standby lane at \(at), \(native)\(redo)")
        return restored
    }

    /// The shard half of a resuscitation's worktree restore (AGENT_RESUSCITATION §6.3 item 2),
    /// once the resuscitator found no usable standby lane.
    func restoreResuscitatedWorktree(
        node: HydrangeaNode, root: URL, projectUUID: UUID, sessionID: SessionID, worktree: URL
    ) async throws -> HydrangeaRestoreOutcome {
        let outcome = try await node.rebuildDurabilitySession(
            sessionID: sessionID.rawValue, projectUUID: projectUUID,
            repoPath: root.path, worktreePath: worktree.path, progress: { _ in })
        meshDiag(.transfer, "resuscitate: \(sessionID.short) restored from shards")
        return outcome
    }

    public func convergenceDidLog(_ line: String) async {
        print(line)
    }

    func convergenceProject(
        _ project: Project, bindings: [HydrangeaMaterializedNamespaceBinding]
    ) -> HydrangeaConvergenceProject {
        let localUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        let bound = bindings.filter { $0.localProjectID == project.id }
        return HydrangeaConvergenceProject(
            projectID: project.id.rawValue, name: project.name, projectUUID: localUUID,
            rootPath: project.rootPath,
            sourceNamespaces: bound.map(\.sourceProjectUUID),
            rootSourceDeviceID: bound.first?.sourceDeviceID)
    }

    /// Kept for the launch call in `startAutoArchivePolling()`: the node starts the follow loop
    /// with its own `start()` now, so there is nothing to start here.
    func startProjectConvergencePolling() {}

    /// Run with the mesh ref lease held, before a merge into `lease.branch`: bring this Mac's copy
    /// of the target up to every other writer's, so the merge starts from the mesh's tip rather
    /// than this Mac's last view of it. Throws when the target stays behind — a merge from a stale
    /// tip would only be parked as a divergence everywhere else.
    func convergeBeforeIntegration(_ lease: MeshRefLease) async throws {
        guard let node = hydrangeaNode else { return }
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        do {
            try await node.convergeBeforeIntegration(
                convergenceProject(lease.project, bindings: bindings), branch: lease.branch,
                timeout: Self.integrationConvergenceTimeout)
        } catch let behind as HydrangeaConvergenceBehind {
            throw MeshRefLeaseUnavailable(description: behind.description)
        }
    }

    /// How long a merge holding the ref lease waits for its target to catch up with the mesh.
    static let integrationConvergenceTimeout: TimeInterval = 120
}
