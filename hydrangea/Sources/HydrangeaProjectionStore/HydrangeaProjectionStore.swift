import Foundation
import HydrangeaProtocol

/// The generic row store every viewer surface folds from (§10.8).
///
/// It holds per-host capabilities, projects, sessions, opaque facets, dashboard, approval
/// subscription buckets, connectivity and a store-local revision. Session lists replace wholesale,
/// single updates upsert, disconnects clear, and derivation stops at lineage, per-project pools
/// and the generic half of readiness. Nothing above that — rollups, badges, presentation, or any
/// application vocabulary — is computed here.
///
/// Deliberately holds no transcript: chat content lives in `HydrangeaSessionContentStore`, so a
/// wholesale row replacement can never invalidate an open pane's events.
public actor HydrangeaProjectionStore {
    private nonisolated let subscribers = HydrangeaProjectionSubscribers<HydrangeaProjectionChange>()

    private struct HostState {
        var hostLabel: String
        var capabilities: WireCapabilities?
        var connection: HydrangeaProjectionConnectionID?
        var connectivity: HydrangeaProjectionConnectivity
        var availability: HydrangeaProjectionAvailability
        var projects: [WireProject] = []
        var sessionsByID: [SessionID: SessionSummary] = [:]
        var dashboard: DashboardSnapshot?
        var approvalsBySubscription: [SessionID: [ApprovalRequest]] = [:]
        var peerFacets: [String: JSONValue]?
        var revision: UInt64 = 0
        var diagnostics: [HydrangeaProjectionDiagnostic] = []

        /// True while the host has not proved it can serve this store's contract at all. Payload
        /// mutations are discarded and every derivation stays empty.
        var hardBlocked: Bool {
            guard let capabilities else { return true }
            return !capabilities.canServeUnifiedProjection
        }

        mutating func clearPayload() {
            projects = []
            sessionsByID = [:]
            dashboard = nil
            approvalsBySubscription = [:]
            peerFacets = nil
            diagnostics = []
        }
    }

    private var states: [HydrangeaProjectionHostID: HostState] = [:]
    private var published: [HydrangeaProjectionHostID: HydrangeaHostProjection] = [:]
    private var globalRevision: UInt64 = 0

    public init() {}

    deinit { subscribers.finish() }

    /// Whole-state replacements, one independent stream per call.
    ///
    /// Every caller gets its own subscription: a stored single stream is consumed competitively,
    /// so a second viewer surface would steal elements from the first rather than mirroring it.
    /// Each subscription buffers newest-first with depth one on purpose — an element is a
    /// complete snapshot, so a queued older one has no value to a consumer that fell behind, and
    /// a slow consumer therefore costs one snapshot rather than a growing queue.
    ///
    /// The stream ends when the store is deinitialized; dropping it unregisters the subscription.
    public nonisolated func changes() -> AsyncStream<HydrangeaProjectionChange> {
        subscribers.subscribe(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - Connection lifecycle

    /// Open a new generation for `hostID`, discarding anything an earlier one left behind.
    ///
    /// The returned token is required on every subsequent mutation. A plain host id cannot tell a
    /// late frame from the socket that just died apart from a fresh one, which is exactly how
    /// cleared rows come back from the dead after a rapid reconnect.
    ///
    /// `retainingPayload` keeps the previous generation's projects, sessions, dashboard and facets
    /// on screen until the new generation's first replace overwrites them — for a viewer that held
    /// a dropped host's last-known rows through a reconnect grace and must not blank them in the
    /// instant between minting the new generation and delivering its snapshot. The fence is
    /// unchanged (the new token still retires the old one); only subscription-bound state, the
    /// approvals and diagnostics, always starts empty.
    @discardableResult
    public func connect(
        hostID: HydrangeaProjectionHostID,
        hostLabel: String,
        capabilities: WireCapabilities,
        connectivity: HydrangeaProjectionConnectivity,
        retainingPayload: Bool = false
    ) -> HydrangeaProjectionConnectionID {
        let connection = HydrangeaProjectionConnectionID()
        var state =
            states[hostID]
            ?? HostState(
                hostLabel: hostLabel,
                capabilities: capabilities,
                connection: connection,
                connectivity: connectivity,
                availability: .ready)
        state.hostLabel = hostLabel
        state.capabilities = capabilities
        state.connection = connection
        state.connectivity = connectivity
        if retainingPayload {
            state.approvalsBySubscription = [:]
            state.diagnostics = []
        } else {
            state.clearPayload()
        }
        state.availability =
            capabilities.canServeUnifiedProjection ? .ready : .requiresUpdate(hostLabel: hostLabel)
        states[hostID] = state
        // A new generation is a change even when the payload it replaces was already empty.
        bump(hostID, force: true)
        return connection
    }

    /// Record a transport change within the *same* generation — a relayed session upgrading to a
    /// direct path, or a dialing host reaching `connected`. Distinct from `connect` because it
    /// must not clear the rows already delivered over that connection.
    public func setConnectivity(
        _ connectivity: HydrangeaProjectionConnectivity,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = live(hostID, connection) else { return }
        state.connectivity = connectivity
        states[hostID] = state
        bump(hostID)
    }

    /// Retire the generation and everything it delivered. The identity row survives so a
    /// connection surface can still name what went away; it contributes no projects or sessions.
    public func disconnect(
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = states[hostID], state.connection == connection else { return }
        state.connection = nil
        state.capabilities = nil
        state.connectivity = .disconnected
        state.clearPayload()
        states[hostID] = state
        bump(hostID, force: true)
    }

    /// Forget the host outright, identity row included.
    public func forget(hostID: HydrangeaProjectionHostID) {
        guard states.removeValue(forKey: hostID) != nil else { return }
        published.removeValue(forKey: hostID)
        globalRevision &+= 1
        publish()
    }

    // MARK: - Payload

    /// Wholesale, including deletions.
    public func replaceProjects(
        _ projects: [WireProject],
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        state.projects = canonicalProjects(projects)
        states[hostID] = state
        bump(hostID)
    }

    /// Wholesale, including deletions — this is what a `sessionList` frame carries.
    public func replaceSessions(
        _ sessions: [SessionSummary],
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        var rows: [SessionID: SessionSummary] = [:]
        rows.reserveCapacity(sessions.count)
        for session in sessions { rows[session.sessionID] = session }
        state.sessionsByID = rows
        states[hostID] = state
        bump(hostID)
    }

    /// One row — a `sessionUpdated` frame. It can never delete a sibling.
    public func upsertSession(
        _ session: SessionSummary,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        state.sessionsByID[session.sessionID] = session
        states[hostID] = state
        bump(hostID)
    }

    public func setDashboard(
        _ dashboard: DashboardSnapshot?,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        state.dashboard = dashboard
        if let dashboard { state.projects = canonicalProjects(dashboard.projects) }
        states[hostID] = state
        bump(hostID)
    }

    /// Replacement state for one open subscription — a cold snapshot's tree approvals when the
    /// carrier was negotiated, its own-session approvals otherwise.
    public func replaceApprovals(
        _ approvals: [ApprovalRequest],
        for subscription: SessionID,
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        let sorted = canonicalApprovals(approvals)
        if sorted.isEmpty {
            state.approvalsBySubscription.removeValue(forKey: subscription)
        } else {
            state.approvalsBySubscription[subscription] = sorted
        }
        states[hostID] = state
        bump(hostID)
    }

    /// One live request, folded into one subscription bucket. The caller upserts it once per
    /// subscription the owner delivered it to — its own session, and any open ancestor — so a
    /// viewer holding both a supervisor and one of its workers sees it under both.
    public func upsertApproval(
        _ approval: ApprovalRequest,
        for subscription: SessionID,
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        var bucket = state.approvalsBySubscription[subscription] ?? []
        if let existing = bucket.firstIndex(where: { $0.id == approval.id }) {
            bucket[existing] = approval
        } else {
            bucket.append(approval)
        }
        state.approvalsBySubscription[subscription] = canonicalApprovals(bucket)
        states[hostID] = state
        bump(hostID)
    }

    /// Resolution is host-wide: the id retires from every bucket that held it.
    public func resolveApproval(
        _ approvalID: ApprovalID,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        for (subscription, bucket) in state.approvalsBySubscription {
            let remaining = bucket.filter { $0.id != approvalID }
            guard remaining.count != bucket.count else { continue }
            if remaining.isEmpty {
                state.approvalsBySubscription.removeValue(forKey: subscription)
            } else {
                state.approvalsBySubscription[subscription] = remaining
            }
        }
        states[hostID] = state
        bump(hostID)
    }

    /// Stop tracking one subscription's bucket entirely (the pane closed).
    public func clearApprovals(
        for subscription: SessionID,
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        guard state.approvalsBySubscription.removeValue(forKey: subscription) != nil else { return }
        states[hostID] = state
        bump(hostID)
    }

    /// Opaque, namespaced application data advertised by the peer itself. Stored, compared and
    /// returned verbatim; never parsed.
    public func setPeerFacets(
        _ facets: [String: JSONValue]?,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard var state = servable(hostID, connection) else { return }
        state.peerFacets = facets
        states[hostID] = state
        bump(hostID)
    }

    // MARK: - Reads

    public func snapshot() -> HydrangeaProjectionSnapshot {
        HydrangeaProjectionSnapshot(
            revision: globalRevision,
            hosts: published.keys.sorted().compactMap { published[$0] })
    }

    public func host(_ hostID: HydrangeaProjectionHostID) -> HydrangeaHostProjection? {
        published[hostID]
    }

    /// Repairs the lineage derivation had to perform on this host's current rows. Advisory only —
    /// it is not part of the published row, so an advisory never changes snapshot equality.
    public func diagnostics(for hostID: HydrangeaProjectionHostID) -> [HydrangeaProjectionDiagnostic]
    {
        states[hostID]?.diagnostics ?? []
    }

    /// The generation currently accepted for `hostID`, or nil once it disconnected.
    public func currentConnection(for hostID: HydrangeaProjectionHostID)
        -> HydrangeaProjectionConnectionID?
    {
        states[hostID]?.connection
    }

    // MARK: - Internals

    private func live(
        _ hostID: HydrangeaProjectionHostID, _ connection: HydrangeaProjectionConnectionID
    ) -> HostState? {
        guard let state = states[hostID], state.connection == connection else { return nil }
        return state
    }

    /// A mutation is applied only when it presents the live generation *and* the host proved it
    /// can serve the contract. A hard-blocked host discards content rather than projecting a
    /// half-populated modern row.
    private func servable(
        _ hostID: HydrangeaProjectionHostID, _ connection: HydrangeaProjectionConnectionID
    ) -> HostState? {
        guard let state = live(hostID, connection), !state.hardBlocked else { return nil }
        return state
    }

    private func canonicalProjects(_ projects: [WireProject]) -> [WireProject] {
        var byID: [ProjectID: WireProject] = [:]
        for project in projects { byID[project.id] = project }
        return byID.keys.sorted { $0.rawValue < $1.rawValue }.compactMap { byID[$0] }
    }

    private func canonicalApprovals(_ approvals: [ApprovalRequest]) -> [ApprovalRequest] {
        var byID: [ApprovalID: ApprovalRequest] = [:]
        for approval in approvals { byID[approval.id] = approval }
        return byID.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.rawValue < $1.id.rawValue
        }
    }

    /// Rebuild one host's projection and publish it only if it actually differs. An Equatable
    /// no-op — a re-delivered identical row, an unchanged opaque facet map — leaves both revisions
    /// alone, which is what makes a revision meaningful to a consumer that diffs on it.
    private func bump(_ hostID: HydrangeaProjectionHostID, force: Bool = false) {
        guard var state = states[hostID] else { return }
        // One sort and one derivation per upsert: the projection that decides "differs?" and the
        // one that is published are the same rows, differing only in the revision stamp, so the
        // derivation is done once and assembled at each revision (cheap, copy-on-write).
        let derived = derive(state: state)
        let projection = assemble(
            hostID: hostID, state: state, derived: derived, revision: state.revision)
        if !force, let previous = published[hostID], previous == projection {
            state.diagnostics = derived.diagnostics
            states[hostID] = state
            return
        }
        state.revision &+= 1
        state.diagnostics = derived.diagnostics
        states[hostID] = state
        globalRevision &+= 1
        published[hostID] = assemble(
            hostID: hostID, state: state, derived: derived, revision: state.revision)
        publish()
    }

    private func publish() {
        subscribers.yield(.replaced(snapshot()))
    }

    /// What the derivation yields from a host's state: everything in a projection but the
    /// revision stamp and the fields copied verbatim from the state.
    private struct Derived {
        var sessions: [SessionSummary]
        var tree: HydrangeaProjectionTree
        var dependencies: HydrangeaDependencyTree
        var pools: [ProjectID: [SessionSummary]]
        var diagnostics: [HydrangeaProjectionDiagnostic]
    }

    private func derive(state: HostState) -> Derived {
        let sessions = state.sessionsByID.values.sorted(by: hydrangeaProjectionOrderPrecedes)
        let orderedIDs = sessions.map(\.sessionID)
        var diagnostics: [HydrangeaProjectionDiagnostic] = []
        var tree = HydrangeaProjectionTree.empty
        var dependencies = HydrangeaDependencyTree.empty
        var pools: [ProjectID: [SessionSummary]] = [:]

        if !sessions.isEmpty {
            let worker = HydrangeaProjectionDerivation.workerTree(
                sessions: sessions, orderedIDs: orderedIDs, summaryByID: state.sessionsByID)
            tree = worker.tree
            diagnostics = worker.diagnostics
            let dependency = HydrangeaProjectionDerivation.dependencyTree(
                sessions: sessions, orderedIDs: orderedIDs)
            dependencies = dependency.tree
            diagnostics.append(contentsOf: dependency.diagnostics)
            for session in sessions {
                pools[ProjectID(rawValue: session.projectID), default: []].append(session)
            }
        }

        return Derived(
            sessions: sessions, tree: tree, dependencies: dependencies, pools: pools,
            diagnostics: diagnostics)
    }

    private func assemble(
        hostID: HydrangeaProjectionHostID, state: HostState, derived: Derived, revision: UInt64
    ) -> HydrangeaHostProjection {
        HydrangeaHostProjection(
            id: hostID,
            hostLabel: state.hostLabel,
            capabilities: state.capabilities,
            projects: state.projects,
            sessions: derived.sessions,
            dashboard: state.dashboard,
            approvalsBySubscription: state.approvalsBySubscription,
            peerFacets: state.peerFacets,
            connectivity: state.connectivity,
            availability: state.availability,
            revision: revision,
            tree: derived.tree,
            dependencyTree: derived.dependencies,
            sessionsByProject: derived.pools)
    }
}
