import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaConvergence
import HydrangeaHostSensing
import HydrangeaNode
import HydrangeaPluginCodex
import HydrangeaTransfer
#if canImport(os)
import os

private let convergenceUnifiedLog = Logger(subsystem: "com.nucleic", category: "convergence")
#endif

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

    /// The FSEvents watcher on a Mac and inotify on a Linux runner, always the one shared registry
    /// (`sharedTreeWatchRegistry`), so capture and lanes share a stream per distinct root. Tests
    /// that fake the node's dependencies watch nothing, as they read no host condition either; the
    /// node then scans with `git status`, and only while durability is producing.
    public func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? {
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return nil }
        return Self.sharedTreeWatchRegistry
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

    /// Whether this Mac keeps session worktree mirrors (B9,
    /// hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md): a live, read-only copy of each live
    /// session another Mac runs in a project this Mac holds, at the session's own worktree path
    /// here when that is free (`standbyStaging`'s), and this Mac's own sessions served to the Macs
    /// that keep one. Off for its first canary, as the containment switches stayed off one more
    /// canary (the plan's default-on waits for a clean soak): `nucleic.convergence.sessionMirrors`
    /// = true turns it on. The node reads it on every follow pass and every Welcome it builds, so
    /// it applies without a relaunch; another Mac asks this one for mirrors once it next connects.
    /// Off again, the mirrors end and their trees go. Tests with fake node dependencies run no
    /// lanes.
    public func followsSessionMirrors() async -> Bool {
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return false }
        return Self.convergenceFlag(Self.sessionMirrorsDefaultsKey, default: false)
    }

    /// Whether `nucleic.convergence.sessionMirrors` is on here (`followsSessionMirrors`), for the
    /// Mesh Viewer.
    public var sessionMirrorsEnabled: Bool {
        Self.convergenceFlag(Self.sessionMirrorsDefaultsKey, default: false)
    }

    /// B9 W3: the session whose lane the node keeps at `path`, a staged standby's tree or a
    /// session mirror's, or nil. The archived-worktree sweep, the artifact sweeper and the
    /// transfer and resuscitation discards ask before they touch a worktree, and leave such a
    /// path to the node, which removes it itself; `purpose` names the asker in the line each path
    /// logs once. With no node yet (the archive sweep runs before remote access makes one), the
    /// disk answers: a tree whose git worktree lock says `nucleic mirror …`, or one a mirror or
    /// staged record the node left names, is still the node's.
    public func hydrangeaLaneTreeOwner(
        _ path: String, skipping purpose: String? = nil
    ) async -> SessionID? {
        let found: SessionID?
        if let node = hydrangeaNode {
            found = await node.stagedTreeOwner(path)
        } else {
            found = HydrangeaNode.recordedLaneTreeOwner(
                path, durabilityStoreRoot: storageLocations.hydrangeaStore)
        }
        guard let owner = found else { return nil }
        if let purpose, Self.hydrangeaLaneTreeSkips.insert("\(purpose)|\(path)").inserted {
            meshDiag(.transfer,
                "lanes: \(purpose) left \(path) alone: the node keeps session \(owner.short)'s "
                    + "staged standby or mirror there")
        }
        return owner
    }

    /// The (purpose, path) pairs `hydrangeaLaneTreeOwner` has logged.
    private static var hydrangeaLaneTreeSkips: Set<String> = []

    /// The session worktree mirrors this Mac keeps of other Macs' sessions and serves them, with
    /// its lane counts (B9 W3), for the Mesh Viewer. Empty before the node exists.
    public func laneMirrorReport() async -> HydrangeaLaneMirrorReport {
        await hydrangeaNode?.laneMirrorReport() ?? HydrangeaLaneMirrorReport()
    }

    /// Starts the sidebar's "Mirrored here" tracking (once): a slow poll of `laneMirrorReport`
    /// into `HydrangeaMirroredHereModel.shared` while `nucleic.convergence.sessionMirrors` is on
    /// (an off switch, or no node yet, clears it). Idempotent; the sidebar rows call it.
    ///
    /// B9 W4: the same poll is where a former owner's return is noticed durably (see
    /// `FormerOwnerReturnTracker`): a chat this Mac follows as a mirror whose local row says it
    /// moved away is one this Mac owned, so the node holds the backups its first reset takes.
    public func startMirroredHereTracking() {
        let returns = FormerOwnerReturnTracker()
        HydrangeaMirroredHereModel.shared.start { [weak self] in
            guard let self, self.sessionMirrorsEnabled, let node = self.hydrangeaNode else { return nil }
            let report = await self.laneMirrorReport()
            // Off the poll's path: the index applies now, the row reads and the hold follow.
            let fresh = returns.claim(report)
            if !fresh.isEmpty {
                Task { [weak self] in
                    await returns.note(
                        fresh,
                        movedAway: { id in
                            await self?.hydrangeaRowMovedAway(id) ?? false
                        },
                        hold: { id in await node.noteFormerOwnerReturned(sessionID: id) })
                }
            }
            return report
        }
    }

    /// Whether this Mac's row of `id` says it was moved to another Mac: it was owned here once.
    func hydrangeaRowMovedAway(_ id: SessionID) async -> Bool {
        guard let row = try? await database.loadSession(id: id) else { return false }
        return row.movedToDeviceID != nil
    }

    /// Which followed mirrors have been looked at for a former owner's return, in this launch.
    /// A session is claimed once per stretch of being followed (a mirror that goes and comes back
    /// is looked at again; the node's hold is idempotent), so the row read is once per mirror,
    /// not once per poll.
    @MainActor
    final class FormerOwnerReturnTracker {
        private var claimed: Set<SessionID> = []

        /// The mirrors of `report` this Mac has a tree for, not yet claimed; they are claimed now.
        func claim(_ report: HydrangeaLaneMirrorReport) -> [SessionID] {
            let following = Set(HydrangeaMirroredHereIndex(report: report).mirrors.keys)
            claimed.formIntersection(following)
            let fresh = following.subtracting(claimed)
            claimed.formUnion(fresh)
            return fresh.sorted { $0.rawValue < $1.rawValue }
        }

        /// Holds the backups of each of `sessions` whose row moved away from here.
        func note(
            _ sessions: [SessionID],
            movedAway: (SessionID) async -> Bool,
            hold: (SessionID) async -> Void
        ) async {
            for id in sessions {
                if await movedAway(id) { await hold(id) }
            }
        }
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
    /// B9's switch (`followsSessionMirrors`), which Settings ▸ Hydrangea ▸ Devices binds.
    public nonisolated static let sessionMirrorsDefaultsKey = "nucleic.convergence.sessionMirrors"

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
                standbyDeviceID: candidate.summary.standbyDeviceID,
                // One lane per worktree: the node groups the chats sharing a worktree under one
                // lane, owned by the chat no worker spawned, else the oldest.
                worktreePath: candidate.summary.worktreePath,
                workerParentSessionID: candidate.summary.workerParentSessionID,
                createdAt: candidate.summary.createdAt, status: candidate.summary.status,
                updatedAt: candidate.summary.updatedAt))
        }
        return result
    }

    /// The chats this Mac owns that get a warm standby (B6): every live one durability captures,
    /// except in a project that opts out of resuscitation (decision 5's per-project opt-out).
    public func standbySessions() async -> [HydrangeaStandbySession] {
        let local = localProjectIDsByUUID()
        var optedOut: [SessionID] = []
        var laneless: [SessionID] = []
        let inputs = await hydrangeaCapturableSessionInputs()
        // One lane per worktree: the node elects once per worktree, for its lane owner, and
        // publishes no standby for a chat sharing another's lane (`publishedStandbyDeviceID`).
        let facts = hydrangeaLaneFacts(inputs)
        let sessions = inputs.compactMap { input -> HydrangeaStandbySession? in
            guard let projectID = local[input.project.uuid] else { return nil }
            let id = SessionID(rawValue: input.sessionID)
            guard !projectOptsOutOfResuscitation(projectID) else {
                optedOut.append(id)
                return nil
            }
            if facts[id]?.laneless == true { laneless.append(id) }
            return HydrangeaStandbySession(
                sessionID: id, projectID: projectID.rawValue,
                projectUUID: input.project.uuid, ownerGeneration: input.ownerGeneration,
                worktreePath: input.worktreePath, workerParentSessionID: facts[id]?.parent,
                createdAt: facts[id]?.createdAt, laneless: facts[id]?.laneless ?? false)
        }
        // B9 W0: the node logs each reason once per change.
        for id in optedOut { await hydrangeaNode?.noteSessionNotServed(id, reason: "project opted out") }
        // A chat in its project's root checkout or the nvrsion trunk has no lane and names no
        // standby, and no standby ever asks for it: said here, in the owner's words for it, so
        // the Mesh Viewer's log lists it rather than nothing.
        for id in laneless {
            await hydrangeaNode?.noteSessionNotServed(
                id, reason: "no session lane (project root or trunk checkout)")
        }
        return sessions
    }

    /// The node's election moved these chats' standbys: republish their rows, so the new standby
    /// reads its name on the summary and starts following, and the old one lets go. It is also
    /// the one callback for a chat's lease grantors moving (C5 P4: a lease granted, released or
    /// lost), whose republished row carries `leaseGrantorIDs` (`publishedLeaseGrantorIDs`).
    public func standbyAssignmentsChanged(_ sessions: [SessionID]) async {
        for id in sessions { broadcastSessionFacetChange(id) }
        await reconcileStandbyPrewarm()
    }

    /// The follower's periodic pass drives both election changes and idle expiry. Only a lane the
    /// node staged at the chat's final path with its native file in place (B6 slice 2,
    /// `standbyStaging`) is a prepared backend workspace; a lane under `.lanes/` reports unstaged
    /// and gets no warm process.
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
              Self.samePath(identity.worktree, session.worktreePath),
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

    /// A counter behind a lock, bumped by `AppStore`'s `didSet`s on the state `sessionWorktree(_:)`
    /// reads and read by the lane service from any thread (`sessionWorktreeGeneration`).
    final class HydrangeaWorktreeFactsGeneration: @unchecked Sendable {
        private let lock = NSLock()
        private var count: UInt64 = 0
        func bump() { lock.withLock { count &+= 1 } }
        var value: UInt64 { lock.withLock { count } }
    }

    /// The lane service's cache key for `sessionWorktree(_:)` answers: moves with the project
    /// list, the session rows and the live controllers (`hydrangeaWorktreeFactsGeneration`), so
    /// `serveTick` asks the main actor again only after one of them changed, not every 2 s. A
    /// move that changes no answer costs one refresh; the lane service also refreshes at least
    /// every 30 s for facts that move somewhere none of these watch (a transfer claim).
    public nonisolated var sessionWorktreeGeneration: UInt64? {
        hydrangeaWorktreeFactsGeneration.value
    }

    /// A live chat worktree this Mac owns, as its lane serves it to the standby (B5 §4.1): the same
    /// sessions durability captures, so a moving, archived or finished chat streams nothing. The
    /// standby is the one this Mac stamps on the session's summary.
    public func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        let inputs = await hydrangeaCapturableSessionInputs(noteServing: false)
        guard let input = inputs.first(where: { $0.sessionID == id.rawValue }) else { return nil }
        let optedOut = localProjectIDsByUUID()[input.project.uuid]
            .map(projectOptsOutOfResuscitation) ?? false
        // One lane per worktree: a chat sharing another's worktree is followed through that
        // chat's lane, and one in a project root or the nvrsion trunk has none.
        let lanes = hydrangeaSessionLanes(inputs)
        return HydrangeaSessionWorktree(
            sessionID: id, path: input.worktreePath, branch: input.branch,
            projectUUID: input.project.uuid, ownerGeneration: input.ownerGeneration,
            standbyDeviceID: Self.publishedStandbyDeviceID(
                elected: hydrangeaNode.map { $0.electedStandby(for: id) } ?? hydrangeaStandbyDeviceID,
                localDeviceID: hydrangeaOwnerDeviceIDProvider.value(), movedAway: false,
                optedOut: optedOut),
            laneOwnerSessionID: lanes.owners[id].flatMap { $0 == id ? nil : $0 },
            laneless: lanes.laneless.contains(id))
    }

    /// B9 W3, settled mirroring: the worktree of a chat of this Mac that *settled* (finished,
    /// interrupted or errored) and is otherwise still here (not archived, not moved away, not
    /// mid-transfer, in a project that is not archived, in a worktree of its own rather than the
    /// project's root or trunk). `sessionWorktree` answers nil for it, since a standby is never
    /// served a finished chat, so the node asks this for a mirror follower alone, which takes the
    /// settled state once and detaches. Nil for a live chat (`sessionWorktree` is its answer) and
    /// for one this Mac holds no controller of. It reads the live controller only and never
    /// hydrates one (`hydrangeaController(for:)` is a lookup), so a follower asking about every
    /// settled chat costs no controllers or transcript writers (canary 1036 soak).
    public func mirrorWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        guard let controller = hydrangeaController(for: id),
            !hydrangeaSessionIsTransferClaimed(id)
        else { return nil }
        let session = await controller.session
        // Re-checked after the await: the chat may have been removed or claimed meanwhile.
        guard let current = hydrangeaController(for: id), current === controller,
            !hydrangeaSessionIsTransferClaimed(id)
        else { return nil }
        let settled: Bool = session.status.isTerminal && !session.archived
            && session.movedToDeviceID == nil
        guard settled, let path = session.worktreePath, !path.isEmpty, session.branch != nil
        else { return nil }
        let projectID: ProjectID = session.projectID
        let candidates: [Project] = projects.filter { $0.id == projectID }
        guard let project = candidates.first(where: { $0.archivedAt == nil }) else { return nil }
        func standardized(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.path
        }
        let worktree = standardized(path)
        guard worktree != standardized(project.rootPath),
            worktree != standardized(project.resolvedTrunkPath)
        else { return nil }
        let uuid = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        return HydrangeaSessionWorktree(
            sessionID: id, path: path, branch: session.branch, projectUUID: uuid,
            ownerGeneration: hydrangeaSessionOwnerGeneration(id) ?? SessionOwnership.baselineGeneration,
            standbyDeviceID: publishedStandbyDeviceID(for: session))
    }

    /// What decides a chat's standby lane (one lane per worktree, `HydrangeaSessionLaneGroups`):
    /// who spawned it and when it was created, from its row, and whether it runs in its
    /// project's root checkout or the nvrsion trunk, which have no session lane.
    struct HydrangeaLaneFacts {
        var parent: SessionID?
        var createdAt: Date?
        var laneless: Bool
    }

    func hydrangeaLaneFacts(
        _ inputs: [HydrangeaService.SessionInput]
    ) -> [SessionID: HydrangeaLaneFacts] {
        let rows = Dictionary(
            summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let trunks = Dictionary(
            projects.map { (convergenceProject($0, bindings: []).projectUUID, $0.resolvedTrunkPath) },
            uniquingKeysWith: { first, _ in first })
        func standardized(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.path
        }
        var facts: [SessionID: HydrangeaLaneFacts] = [:]
        for input in inputs {
            let id = SessionID(rawValue: input.sessionID)
            let path = standardized(input.worktreePath)
            let laneless = path == standardized(input.project.rootPath)
                || trunks[input.project.uuid].map { path == standardized($0) } == true
            facts[id] = HydrangeaLaneFacts(
                parent: rows[id]?.spawnedBySessionID, createdAt: rows[id]?.createdAt,
                laneless: laneless)
        }
        return facts
    }

    /// Each capturable chat's lane owner (itself for a lane owner), and the chats with no lane.
    func hydrangeaSessionLanes(
        _ inputs: [HydrangeaService.SessionInput]
    ) -> (owners: [SessionID: SessionID], laneless: Set<SessionID>) {
        let facts = hydrangeaLaneFacts(inputs)
        var members: [HydrangeaSessionLaneGroups.Member] = []
        var laneless = Set<SessionID>()
        for input in inputs {
            let id = SessionID(rawValue: input.sessionID)
            guard facts[id]?.laneless != true else {
                laneless.insert(id)
                continue
            }
            members.append(HydrangeaSessionLaneGroups.Member(
                sessionID: id, projectUUID: input.project.uuid, worktreePath: input.worktreePath,
                workerParentSessionID: facts[id]?.parent, createdAt: facts[id]?.createdAt))
        }
        return (HydrangeaSessionLaneGroups.laneOwners(members), laneless)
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
        guard hostGitAcceptLaneBase(containing: HydrangeaLanePlacement.path(worktreeBase: local.resolvedWorktreeBase, session: session), of: local) else { return nil }  // H3 6d (review 9 F3): the lanes base is checked link-free and stays agent-writable
        return HydrangeaLanePlacement.path(
            worktreeBase: local.resolvedWorktreeBase, session: session)
    }

    /// B9 W4: the node adopted `path`, this Mac's mirror tree of `id`, as an owner-less local tree
    /// after the session's owner tombstoned it. An archived or moved-away row of the session that
    /// still names `path` as its worktree stops doing so (nil, not the adopted path): the
    /// archived-worktree sweep reclaims (commits, pins refs, removes) the worktree of any such row,
    /// and what the node's state keeps is no tombstone's to reclaim. A live row, or a row naming
    /// another path, is left alone.
    public func mirrorAdoptedTree(session id: SessionID, path: String) async {
        guard var row = try? await database.loadSession(id: id),
            row.archived || row.movedToDeviceID != nil,
            Self.samePath(row.worktreePath, path)
        else { return }
        row.worktreePath = nil
        try? await database.saveSession(row)
        meshDiag(.transfer,
            "lanes: session \(id.short)'s tombstone row no longer names \(path); the node keeps "
                + "that tree")
    }

    /// B9 W4: whether this Mac holds a local row of `id` that moved away from here (a "Moved to"
    /// tombstone) or was superseded after a failover (another device's fence claim outranked this
    /// Mac's: `claimSession` tombstones the row in the same write, and its stored owner stays the
    /// other device even when a late controller save rewrote the moved columns). Only then does
    /// the node adopt its mirror tree of the session once the ledger drops it; a session that
    /// merely left the ledger (archived or deleted by its owner) has no such row here, and its
    /// mirror is removed.
    public func localRowIsTombstoned(session id: SessionID) async -> Bool {
        guard let row = try? await database.loadSession(id: id) else { return false }
        if row.movedToDeviceID != nil { return true }
        guard let local = hydrangeaOwnerDeviceIDProvider.value(),
            let owner = try? await database.sessionOwnership(id: id, localDeviceID: local)
        else { return false }
        return owner.ownerDeviceID != local
    }

    /// B6 slice 2 (owner decision 2026-10-20: on by default, `nucleic.resuscitation.
    /// stageAtFinalPath` = false turns it off): when a peer's owner elects this Mac standby for a
    /// chat, the node keeps the chat's lane at its final path here, the `<worktree base>/<slug>` a
    /// resuscitation restores it at, so a warm backend attaches where the chat will live and
    /// promotion moves nothing. The lane's native file is staged where the backend resumes it
    /// from there: Claude's JSONL in the CLI's project directory for that path, a Codex rollout at
    /// its own path under `CODEX_HOME`. A sandboxed project stages no native file (its CLI home is
    /// per chat), so its lane is never prepared material. Nil: the lane stays under `.lanes/`.
    ///
    /// It is also where a session mirror goes (B9 W3): the node places one at this worktree path
    /// when nothing else is there (no chat of this Mac's, no staged standby), else under `.lanes/`,
    /// and never uses the native placement for one. Off, a mirror stays under `.lanes/` too.
    public func standbyStaging(
        project: UUID, session: SessionID, branch: String?
    ) async -> HydrangeaStandbyStaging? {
        guard Self.convergenceFlag(Self.stageAtFinalPathDefaultsKey, default: true) else {
            return nil
        }
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        guard let local = projects.first(where: {
            $0.archivedAt == nil
                && convergenceProject($0, bindings: bindings).namespaces.contains(project)
        }) else { return nil }
        // The resuscitator's own rule for the chat's worktree name.
        let slug = branch.flatMap {
            $0.hasPrefix("nucleic/") ? String($0.dropFirst("nucleic/".count)) : nil
        } ?? session.rawValue
        // H3 (h3-lane-fix-1, review S3-2): the slug comes from the peer's branch name and becomes a folder beside this
        // Mac's own worktrees and lanes: the transfer's rule for a peer-chosen name (no leading `.` or `-`, so never
        // `.lanes`; letters, digits, `-`, `_` and `.` only; no `..`), as a transferred session's branch is checked.
        guard SessionTransferImporter.isSafePathComponent(slug) else { return nil }
        let worktree = URL(fileURLWithPath: local.resolvedWorktreeBase, isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true).path
        guard hostGitAcceptLaneBase(containing: worktree, of: local) else { return nil }  // H3 6d (review 9 F3): the base holding the staged lane is checked link-free and stays agent-writable
        let sandboxed = ContainerServiceSettings.serviceEnabled && local.effectiveSandbox != nil
        let claudeProjects = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".claude/projects", isDirectory: true)
            .appendingPathComponent(
                SessionController.claudeProjectDirName(GitWorktreeManager.canonical(worktree)),
                isDirectory: true)
        let codexHome = Self.codexHome()
        // Round 6g (review RD, RD6f-8; H3-D146): a standby placement replaces an existing rollout only where this process
        // placed that very path for this very session (`CodexStandbyRollouts`); this device's row of `session` decides
        // nothing and is not read (round 6f, RC-1).
        return HydrangeaStandbyStaging(worktreePath: worktree, nativePlacement: { relative in
            guard !sandboxed else { return nil }
            // H3 6d (byte review 10, S1-1): the relative path is the owner's (a peer's). Only exactly a rollout path
            // Codex writes is placed, decided on its bytes (`CodexAppServerBackend.stagedRolloutPlacement` cut it at
            // `Character`s); its folders are made through descriptors opened without following a link, and a link or a
            // non-regular file in the way refuses the placement (nothing falls through to the Claude rule below).
            // Round 6g (review RD, RD6f-8; H3-D146): the node asks again on every lane change (`stageNative`), so the
            // copy this process placed for this session may be refreshed: an existing regular file at the path is
            // replaced only when `CodexStandbyRollouts` holds that path for `session`; any other existing entry refuses
            // the placement (round 6f, RC-1), and a placement that succeeds is recorded.
            if let shape = CodexRolloutPath.parse(relative) {
                let url = CodexRolloutPath.url(codexHome: codexHome, shape: shape)
                let replacing = CodexStandbyRollouts.shared.placed(path: url.path, session: session)
                guard CodexRolloutFiles.prepareDestination(
                    codexHome: codexHome, shape: shape, replacingExisting: replacing)
                else { return nil }
                CodexStandbyRollouts.shared.record(path: url.path, session: session)
                return HydrangeaStagedNativePlacement(url: url, backendSessionID: shape.threadID)
            }
            // Claude: `projects/<dir>/<id>.jsonl`, re-homed under this path's project directory.
            // H3 6d (byte review 10): cut at the byte 0x2F (a `Character` cut does not see a `/` that a combining mark
            // follows or a prepended-class code point precedes), the suffix and the first piece compared as bytes.
            let parts = HostPathBytes.components(relative, omittingEmpty: true)
            let suffix = Array(".jsonl".utf8)
            guard parts.count == 3, HostPathBytes.same(parts[0], "projects"),
                  Array(parts[2].utf8.suffix(suffix.count)) == suffix
            else {
                return nil
            }
            let id = String(decoding: Array(parts[2].utf8.dropLast(suffix.count)), as: UTF8.self)
            guard Self.isStagingPathComponent(id) else { return nil }
            return HydrangeaStagedNativePlacement(
                url: claudeProjects.appendingPathComponent("\(id).jsonl"), backendSessionID: id)
        })
    }

    nonisolated static let stageAtFinalPathDefaultsKey = "nucleic.resuscitation.stageAtFinalPath"

    /// One plain path component: no separator, not `.` or `..`, not empty.
    nonisolated static func isStagingPathComponent(_ value: String) -> Bool {
        // H3 6d (byte review 10): by bytes (`HostPathBytes.isComponent`): `String.contains("/")` is false for a slash
        // that a combining mark follows, and `a\u{600}/..` is one `Character` piece. Answers for ordinary ids unchanged.
        HostPathBytes.isComponent(value)
    }

    /// Two spellings of one directory (symlinks and trailing slashes aside).
    nonisolated static func samePath(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return URL(fileURLWithPath: a).standardizedFileURL.resolvingSymlinksInPath().path
            == URL(fileURLWithPath: b).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// A Codex thread's rollout under `CODEX_HOME` (`sessions/**/rollout-…-<thread>.jsonl`), for a
    /// chat whose backend did not report one this Mac can read. A found path is remembered, and a
    /// miss is not looked for again for 30 s: the owner's lane asks on every pump.
    nonisolated static func locateCodexRollout(
        thread: String, codexHome: String = AppStore.codexHome(), now: Date = Date()
    ) -> String? {
        let key = "\(codexHome)|\(thread.lowercased())"
        switch CodexRolloutLookups.shared.cached(key, now: now) {
        case .found(let path) where FileManager.default.fileExists(atPath: path): return path
        case .missed: return nil
        default: break
        }
        let sessions = URL(fileURLWithPath: codexHome, isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        let suffix = "-\(thread.lowercased()).jsonl"
        var found: String?
        if let walker = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                let name = url.lastPathComponent.lowercased()
                if name.hasPrefix("rollout-"), name.hasSuffix(suffix) {
                    found = url.path
                    break
                }
            }
        }
        CodexRolloutLookups.shared.record(key, found, now: now)
        return found
    }

    /// The native resume file of a chat this Mac owns, which its standby lane streams as
    /// `nativeAppend` (B5 §3.5): Claude Code's JSONL, found by the same rule undo and transfer
    /// use. Its relative path is the one under the CLI's home (`projects/<dir>/<id>.jsonl`), which
    /// is what a standby's promotion places it under. Nil while no file can be located.
    /// A Codex chat's rollout streams the same way (B6 slice 2): the path its backend reported for
    /// the thread, else the thread's rollout under `CODEX_HOME`, named by its path there
    /// (`sessions/…/rollout-….jsonl`), which is where a standby stages it.
    public func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        guard let native = await hydrangeaLaneNativeTranscript(id) else { return nil }
        if let rollout = CodexAppServerBackend.laneRolloutRelativePath(native.url.path),
            CodexRolloutPath.parse(rollout) != nil  // H3 6d (byte review 10): the byte-exact shape, not the plugin's `Character` cut
        {
            return HydrangeaNativeTranscriptLocation(
                url: native.url, backendSessionID: native.backendSessionID, relativePath: rollout)
        }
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
    /// encoded, so every summary without a standby is byte-identical to before. One lane per
    /// worktree: the node answers nil for a chat sharing another's worktree lane, or with none
    /// (a project root, the nvrsion trunk), so only the lane owner's summary names the standby,
    /// which every follower plans the worktree's lane from.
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
        // An adoption that moves the lane or rewrites its native file invalidates an attach. Only
        // one made against exactly this staged material at this final path survives (B6 slice 2:
        // the lane is adopted in place, and a byte-identical native file is left alone).
        let material = await node.preparedLaneMaterial(for: request.sessionID)
        let identity = hydrangeaPrewarmIdentities[request.sessionID]
        if material?.nativeFilesStaged != true || identity == nil
            || !Self.samePath(identity?.worktree, request.worktree.path)
            || !Self.samePath(material?.checkoutPath, request.worktree.path)
            || identity?.ownerGeneration != request.ownerGeneration
            || identity?.laneCursor != material?.laneOpSeq
            || identity?.workspaceGeneration != material?.workspaceGeneration
            || identity?.nativeRevision != material?.nativeRevision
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
        let place = restored.inPlace ? ", staged in place" : ""
        meshDiag(.transfer,
            "resuscitate: \(request.sessionID.short) restored from its standby lane at \(at), \(native)\(redo)\(place)")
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

    /// The node's convergence lines (`standby: ...`, `lane switch: ...`, `lanes: ...`) reach the
    /// unified log at `.notice` (category `convergence`); the node keeps its own in-memory ring.
    public func convergenceDidLog(_ line: String) async {
        #if canImport(os)
        convergenceUnifiedLog.notice("\(line, privacy: .public)")
        #else
        print(line)
        #endif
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

/// `AppStore.locateCodexRollout`'s memory (B6 slice 2): a thread's rollout path once found, and
/// when a lookup last came up empty.
final class CodexRolloutLookups: @unchecked Sendable {
    static let shared = CodexRolloutLookups()
    static let missRetry: TimeInterval = 30

    enum Cached { case found(String), missed, unknown }

    private let lock = NSLock()
    private var found: [String: String] = [:]
    private var missed: [String: Date] = [:]

    func cached(_ key: String, now: Date) -> Cached {
        lock.withLock {
            if let path = found[key] { return .found(path) }
            if let at = missed[key], now.timeIntervalSince(at) < Self.missRetry { return .missed }
            return .unknown
        }
    }

    func record(_ key: String, _ path: String?, now: Date) {
        lock.withLock {
            if let path {
                found[key] = path
                missed[key] = nil
            } else {
                found[key] = nil
                missed[key] = now
            }
        }
    }
}
