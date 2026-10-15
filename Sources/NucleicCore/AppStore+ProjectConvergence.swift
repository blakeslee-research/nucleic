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

    /// Every peer session this Mac's ledger could rebuild, and whether its copy is complete now
    /// (the same eligibility a manual Resuscitate checks).
    public func standbyCandidates() async -> [HydrangeaStandbyCandidate] {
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
                branch: candidate.summary.branch.isEmpty ? nil : candidate.summary.branch))
        }
        return result
    }

    /// A live chat worktree this Mac owns, as its lane serves it to the standby (B5 §4.1): the same
    /// sessions durability captures, so a moving, archived or finished chat streams nothing. The
    /// standby is the one this Mac stamps on the session's summary.
    public func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        guard let input = await hydrangeaCapturableSessionInputs()
            .first(where: { $0.sessionID == id.rawValue })
        else { return nil }
        return HydrangeaSessionWorktree(
            sessionID: id, path: input.worktreePath, branch: input.branch,
            projectUUID: input.project.uuid, ownerGeneration: input.ownerGeneration,
            standbyDeviceID: Self.publishedStandbyDeviceID(
                configured: hydrangeaStandbyDeviceID,
                localDeviceID: hydrangeaOwnerDeviceIDProvider.value(), movedAway: false))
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
    /// It is this Mac's "Standby Mac", and nil whenever that is unset, is this Mac itself, or the
    /// session has moved away: a nil key is not encoded, so every summary without a standby is
    /// byte-identical to before.
    static func publishedStandbyDeviceID(
        configured: String?, localDeviceID: String?, movedAway: Bool
    ) -> String? {
        guard !movedAway, let configured, !configured.isEmpty, configured != localDeviceID
        else { return nil }
        return configured
    }

    func publishedStandbyDeviceID(for session: Session) -> String? {
        Self.publishedStandbyDeviceID(
            configured: hydrangeaStandbyDeviceID,
            localDeviceID: hydrangeaOwnerDeviceIDProvider.value(),
            movedAway: session.movedToDeviceID != nil)
    }

    /// The worktree restore a resuscitation runs (AGENT_RESUSCITATION §6.3 item 2): this Mac's
    /// standby lane of the session first, adopted as the worktree in place (B5 §3.6), and the
    /// shard rebuild when there is no usable lane. Logs which one restored it.
    func restoreResuscitatedWorktree(
        node: HydrangeaNode, root: URL, projectUUID: UUID, sessionID: SessionID, worktree: URL
    ) async throws -> HydrangeaRestoreOutcome {
        let candidate = resuscitationCandidates?[sessionID]
        let branch = candidate?.summary.branch
        if let promoted = await node.promoteSessionLane(
            sessionID, projectRoot: root, worktree: worktree,
            branch: branch?.isEmpty == false ? branch : nil,
            ownerGeneration: candidate?.ownership.generation)
        {
            meshDiag(.transfer, "resuscitate: \(sessionID.short) restored from its standby lane")
            return promoted
        }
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
