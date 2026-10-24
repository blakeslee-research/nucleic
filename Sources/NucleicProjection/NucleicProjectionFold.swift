import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

public struct NucleicUpdateRequiredEntry: Identifiable, Sendable, Equatable {
    public var id: String { hostID }
    public let hostID: String
    public let hostLabel: String
    public let connectivity: HydrangeaProjectionConnectivity
    public let reason: NucleicProjectionReadiness.Reason

    public init(
        hostID: String,
        hostLabel: String,
        connectivity: HydrangeaProjectionConnectivity,
        reason: NucleicProjectionReadiness.Reason
    ) {
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.connectivity = connectivity
        self.reason = reason
    }
}

public struct NucleicHostProjection: Identifiable, Sendable, Equatable {
    public let id: String
    public let hostLabel: String
    public let isRemote: Bool
    public let connectivity: HydrangeaProjectionConnectivity
    public let readiness: NucleicProjectionReadiness.Readiness
    public let revision: UInt64
    public let projects: [NucleicProjectProjection]
    public let sessionRows: [NucleicSessionRow]
    public let updateRequired: NucleicUpdateRequiredEntry?

    public var isReady: Bool { readiness == .ready }
}

public struct NucleicProjection: Sendable, Equatable {
    /// The Hydrangea projection store revision. Viewer-overlay-only changes do not advance it;
    /// never use this value as the sole cache key for a folded projection.
    public let revision: UInt64
    public let localHostID: String
    public let hosts: [NucleicHostProjection]
    public let projects: [NucleicProjectProjection]
    public let sessionRows: [NucleicSessionRow]
    /// `sessionRows` keyed by identity. Derived in `init`, never passed in.
    ///
    /// Every other lookup collection here is already a dictionary; `sessionRows` was the lone flat
    /// array, so each caller that wanted one row scanned the whole mesh. The sidebar did that twice
    /// per rendered row on every fold — 5 ms per body pass at 500 sessions, versus 3 µs through
    /// this index. Prefer ``sessionRow(_:)`` over `sessionRows.first { $0.id == key }`.
    public let sessionRowsByID: [NucleicProjectionSessionKey: NucleicSessionRow]
    public let workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree]
    public let supervisorRollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup]
    public let presentedApprovalsBySession:
        [NucleicProjectionSessionKey: [NucleicPresentedApproval]]
    public let openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection]
    public let updateRequiredEntries: [NucleicUpdateRequiredEntry]
    public let diagnostics: [NucleicFacetDiagnostic]

    /// One row by host + session, in constant time.
    public func sessionRow(_ key: NucleicProjectionSessionKey) -> NucleicSessionRow? {
        sessionRowsByID[key]
    }

    public init(
        revision: UInt64,
        localHostID: String,
        hosts: [NucleicHostProjection],
        projects: [NucleicProjectProjection],
        sessionRows: [NucleicSessionRow],
        workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree],
        supervisorRollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup],
        presentedApprovalsBySession:
            [NucleicProjectionSessionKey: [NucleicPresentedApproval]],
        openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection],
        updateRequiredEntries: [NucleicUpdateRequiredEntry],
        diagnostics: [NucleicFacetDiagnostic]
    ) {
        self.revision = revision
        self.localHostID = localHostID
        self.hosts = hosts
        self.projects = projects
        self.sessionRows = sessionRows
        var rowsByID = [NucleicProjectionSessionKey: NucleicSessionRow](
            minimumCapacity: sessionRows.count)
        for row in sessionRows { rowsByID[row.id] = row }
        self.sessionRowsByID = rowsByID
        self.workerTrees = workerTrees
        self.supervisorRollups = supervisorRollups
        self.presentedApprovalsBySession = presentedApprovalsBySession
        self.openSessions = openSessions
        self.updateRequiredEntries = updateRequiredEntries
        self.diagnostics = diagnostics
    }

    public static func empty(localHostID: String) -> NucleicProjection {
        NucleicProjection(
            revision: 0, localHostID: localHostID, hosts: [], projects: [], sessionRows: [],
            workerTrees: [:], supervisorRollups: [:], presentedApprovalsBySession: [:],
            openSessions: [:], updateRequiredEntries: [], diagnostics: [])
    }

    /// Hand-written so `sessionRowsByID` stays out of it: the index is a pure function of
    /// `sessionRows`, so comparing it can only repeat an answer `sessionRows` already gave — at
    /// the cost of a second whole-mesh walk. Whole-projection equality is already the expensive
    /// operation this codebase avoids on the main thread (see `AppStore.projection`). **A new
    /// stored property must be added here**, or it silently stops participating in equality.
    public static func == (lhs: NucleicProjection, rhs: NucleicProjection) -> Bool {
        lhs.revision == rhs.revision
            && lhs.localHostID == rhs.localHostID
            && lhs.hosts == rhs.hosts
            && lhs.projects == rhs.projects
            && lhs.sessionRows == rhs.sessionRows
            && lhs.workerTrees == rhs.workerTrees
            && lhs.supervisorRollups == rhs.supervisorRollups
            && lhs.presentedApprovalsBySession == rhs.presentedApprovalsBySession
            && lhs.openSessions == rhs.openSessions
            && lhs.updateRequiredEntries == rhs.updateRequiredEntries
            && lhs.diagnostics == rhs.diagnostics
    }
}

/// Design-document spelling retained for Phase 3 consumers.
public typealias NucleicUIProjection = NucleicProjection

public enum NucleicProjectionFold {
    /// `memo`, when given, carries each ready host's fold and decoded facets across calls, so an
    /// unchanged host is reused rather than rebuilt (see `NucleicProjectionFoldMemo` for the key).
    /// The result is identical with or without it; without it is the reference fold the memo is
    /// tested against. `workerTreeConstructionObserver` fires only for hosts actually folded.
    public static func fold(
        rows: HydrangeaProjectionSnapshot,
        localHostID: String,
        overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
        workerTokenTallies: [NucleicProjectionSessionKey: Int]? = nil,
        memo: NucleicProjectionFoldMemo? = nil,
        workerTreeConstructionObserver: ((NucleicProjectionSessionKey) -> Void)? = nil
    ) -> NucleicProjection {
        memo?.lock.lock()
        defer { memo?.lock.unlock() }
        let overlaySlices = memo?.overlaySlices(overlays)
        let tallySlices = memo?.tallySlices(workerTokenTallies)
        var readyHostIDs: Set<HydrangeaProjectionHostID> = []

        var projectedHosts: [NucleicHostProjection] = []
        var allProjects: [NucleicProjectProjection] = []
        var allRows: [NucleicSessionRow] = []
        var allWorkerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree] = [:]
        var allRollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup] = [:]
        var approvalsBySession: [NucleicProjectionSessionKey: [NucleicPresentedApproval]] = [:]
        var allOpenSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection] = [:]
        var updateRequired: [NucleicUpdateRequiredEntry] = []
        var diagnostics: [NucleicFacetDiagnostic] = []

        for host in rows.hosts.sorted(by: { $0.id < $1.id }) {
            let readiness = host.nucleicReadiness
            if case .requiresUpdate(let reason) = readiness {
                let entry = NucleicUpdateRequiredEntry(
                    hostID: host.id, hostLabel: host.hostLabel,
                    connectivity: host.connectivity, reason: reason)
                updateRequired.append(entry)
                projectedHosts.append(
                    NucleicHostProjection(
                        id: host.id, hostLabel: host.hostLabel,
                        isRemote: host.id != localHostID, connectivity: host.connectivity,
                        readiness: readiness, revision: host.revision, projects: [],
                        sessionRows: [], updateRequired: entry))
                continue
            }

            let hostFold: ReadyHostFold
            if let memo {
                readyHostIDs.insert(host.id)
                let key = NucleicProjectionFoldMemo.HostKey(
                    host: host,
                    localHostID: localHostID,
                    overlays: overlaySlices?[host.id] ?? [:],
                    workerTokenTallies: tallySlices.map { $0[host.id] ?? [:] })
                if let reused = memo.reusableFold(for: key) {
                    hostFold = reused
                } else {
                    var facets: FacetDecoder? = FacetDecoder(
                        hostID: host.id, previous: memo.previousFacets(for: host.id))
                    hostFold = foldReadyHost(
                        host, localHostID: localHostID, overlays: overlays,
                        workerTokenTallies: workerTokenTallies, facets: &facets,
                        workerTreeConstructionObserver: workerTreeConstructionObserver)
                    memo.store(hostFold, for: key, decoder: facets!)
                }
            } else {
                var facets: FacetDecoder?
                hostFold = foldReadyHost(
                    host, localHostID: localHostID, overlays: overlays,
                    workerTokenTallies: workerTokenTallies, facets: &facets,
                    workerTreeConstructionObserver: workerTreeConstructionObserver)
            }
            projectedHosts.append(hostFold.host)
            allProjects.append(contentsOf: hostFold.projects)
            allRows.append(contentsOf: hostFold.rows)
            allWorkerTrees.merge(hostFold.workerTrees) { _, new in new }
            allRollups.merge(hostFold.rollups) { _, new in new }
            approvalsBySession.merge(hostFold.approvalsBySession) { _, new in new }
            allOpenSessions.merge(hostFold.openSessions) { _, new in new }
            diagnostics.append(contentsOf: hostFold.diagnostics)
        }
        memo?.retain(only: readyHostIDs)

        return NucleicProjection(
            revision: rows.revision,
            localHostID: localHostID,
            hosts: projectedHosts,
            projects: allProjects,
            sessionRows: allRows,
            workerTrees: allWorkerTrees,
            supervisorRollups: allRollups,
            presentedApprovalsBySession: approvalsBySession,
            openSessions: allOpenSessions,
            updateRequiredEntries: updateRequired,
            diagnostics: diagnostics)
    }

    /// `HydrangeaProjectionChange` is intentionally a whole-snapshot replacement. Applying it is
    /// therefore exactly the snapshot fold, which makes every incremental prefix equivalent by
    /// construction while leaving content versions and their cache untouched.
    public static func applying(
        _ change: HydrangeaProjectionChange,
        to previous: NucleicProjection,
        localHostID: String,
        overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
        workerTokenTallies: [NucleicProjectionSessionKey: Int]? = nil
    ) -> NucleicProjection {
        _ = previous
        switch change {
        case .replaced(let snapshot):
            return fold(
                rows: snapshot, localHostID: localHostID, overlays: overlays,
                workerTokenTallies: workerTokenTallies)
        }
    }

    /// Internal rather than private so `NucleicProjectionFoldMemo` can hold one per host.
    struct ReadyHostFold {
        let host: NucleicHostProjection
        let projects: [NucleicProjectProjection]
        let rows: [NucleicSessionRow]
        let workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree]
        let rollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup]
        let approvalsBySession: [NucleicProjectionSessionKey: [NucleicPresentedApproval]]
        let openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection]
        let diagnostics: [NucleicFacetDiagnostic]
    }

    private static func foldReadyHost(
        _ host: HydrangeaHostProjection,
        localHostID: String,
        overlays: NucleicViewerOverlays,
        workerTokenTallies: [NucleicProjectionSessionKey: Int]?,
        facets facetDecoder: inout FacetDecoder?,
        workerTreeConstructionObserver: ((NucleicProjectionSessionKey) -> Void)?
    ) -> ReadyHostFold {
        let lineage = HostLineageIndex(host: host)
        var diagnostics: [NucleicFacetDiagnostic] = []
        var facetsByID: [SessionID: NucleicSessionFacet] = [:]
        var baseRowsByID: [SessionID: NucleicSessionRow] = [:]
        for summary in host.sessions {
            let key = NucleicProjectionSessionKey(
                hostID: host.id, sessionID: summary.sessionID)
            let decoded: (value: NucleicSessionFacet?, diagnostic: NucleicFacetDiagnostic?) =
                facetDecoder?.session(summary)
                ?? NucleicFacetCodec.decode(
                    from: summary.appFacets,
                    namespace: NucleicFacetNamespace.session,
                    hostID: host.id,
                    key: summary.sessionID.rawValue)
            if let diagnostic = decoded.diagnostic { diagnostics.append(diagnostic) }
            let facet = summary.appFacets?[NucleicFacetNamespace.session] == nil
                ? summary.nucleicFacet(legacyFallback: true) : decoded.value
            let row = NucleicSessionRow(
                summary: summary, facet: facet, hostID: host.id, hostLabel: host.hostLabel,
                localHostID: localHostID, overlay: overlays.sessions[key],
                workerApprovalCount: 0, workerQuestionCount: nil, workerAttentionCount: 0)
            facetsByID[summary.sessionID] = facet
            baseRowsByID[summary.sessionID] = row
        }

        var rawApprovalsBySession: [SessionID: [ApprovalRequest]] = [:]
        var rollupParts: [SessionID: (approvalCount: Int, questionCount: Int?, attentionCount: Int)] =
            [:]
        for summary in host.sessions {
            let sessionID = summary.sessionID
            let workerIDs = lineage.workerIDsByAnchor[sessionID] ?? []
            let workerIDSet = Set(workerIDs)
            let key = NucleicProjectionSessionKey(hostID: host.id, sessionID: sessionID)
            let answered = overlays.sessions[key]?.answeredApprovalIDs ?? []
            let visible = collectApprovals(
                subscriptionIDs: [sessionID] + workerIDs,
                buckets: host.approvalsBySubscription,
                excluding: answered
            ).filter { $0.sessionID == sessionID || workerIDSet.contains($0.sessionID) }
            rawApprovalsBySession[sessionID] = visible

            // Sidebar rollups must exist before a supervisor is opened (and therefore before its
            // tree-approval subscription exists). The worker rows are the authoritative rollup
            // input: each carries its pending counts, status, and autoship alarms. Approval bodies
            // above are retained solely to build the composer's presented cards.
            let workers = workerIDs.compactMap { baseRowsByID[$0] }
            let approvalCount = workers.reduce(into: 0) {
                $0 += $1.pendingApprovalCount
            }
            let questionCount = workers.lazy.compactMap(\.pendingQuestionCount).first
            let attentionCount = workers.reduce(into: 0) { count, worker in
                if worker.pendingApprovalCount > 0
                    || worker.autoShipFailed == true || worker.autoShipConflict == true
                    // A just-answered request can leave the worker at awaiting-approval until the
                    // backend round-trip settles. Its count is already zero, but the defensive
                    // status-only block still needs one cue. Awaiting-input alone never counts.
                    || (worker.status == .awaitingApproval && worker.pendingApprovalCount == 0)
                {
                    count += 1
                }
            }
            rollupParts[sessionID] = (
                approvalCount: approvalCount,
                questionCount: questionCount,
                attentionCount: attentionCount)
        }

        var finalRowsByID: [SessionID: NucleicSessionRow] = [:]
        for summary in host.sessions {
            let key = NucleicProjectionSessionKey(
                hostID: host.id, sessionID: summary.sessionID)
            let rollup = rollupParts[summary.sessionID]
            finalRowsByID[summary.sessionID] = NucleicSessionRow(
                summary: summary,
                facet: facetsByID[summary.sessionID],
                hostID: host.id,
                hostLabel: host.hostLabel,
                localHostID: localHostID,
                overlay: overlays.sessions[key],
                workerApprovalCount: rollup?.approvalCount ?? 0,
                workerQuestionCount: rollup?.questionCount,
                workerAttentionCount: rollup?.attentionCount ?? 0)
        }

        let finalRows = host.sessions.compactMap { finalRowsByID[$0.sessionID] }
        var projectedApprovals: [NucleicProjectionSessionKey: [NucleicPresentedApproval]] = [:]
        for row in finalRows {
            let workerIDs = Set(lineage.workerIDsByAnchor[row.sessionID] ?? [])
            projectedApprovals[row.id] = (rawApprovalsBySession[row.sessionID] ?? []).map {
                approval in
                let worker = approval.sessionID != row.sessionID
                    && workerIDs.contains(approval.sessionID)
                    ? finalRowsByID[approval.sessionID] : nil
                return NucleicPresentedApproval(
                    presentedFor: row.id, approval: approval, worker: worker)
            }
        }

        var workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree] = [:]
        var workerTreeCache: [SessionID: WorkerTreeTemplate] = [:]
        var rollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup] = [:]
        for row in finalRows {
            let anchorID = lineage.anchorBySession[row.sessionID] ?? row.sessionID
            let template: WorkerTreeTemplate
            if let cached = workerTreeCache[anchorID] {
                template = cached
            } else {
                let anchorKey = NucleicProjectionSessionKey(
                    hostID: host.id, sessionID: anchorID)
                workerTreeConstructionObserver?(anchorKey)
                let made = makeWorkerTree(
                    anchorID: anchorID,
                    ids: lineage.workerIDsByAnchor[anchorID] ?? [],
                    host: host,
                    lineage: lineage,
                    rowsByID: finalRowsByID,
                    workerTokenTallies: workerTokenTallies)
                workerTreeCache[anchorID] = made
                template = made
            }
            workerTrees[row.id] = template.projected(for: row.id)

            let nodes = makeNodes(
                ids: lineage.workerIDsByAnchor[row.sessionID] ?? [],
                anchor: row.sessionID, host: host, lineage: lineage,
                rowsByID: finalRowsByID)
            let progress = NucleicWorkerProgress(workers: nodes)
            let tokenRollup = tokenRollup(
                nodes: nodes, tallies: workerTokenTallies)
            let parts = rollupParts[row.sessionID]
            rollups[row.id] = NucleicSupervisorRollup(
                workerCount: nodes.count,
                workerApprovalCount: parts?.approvalCount ?? 0,
                workerQuestionCount: parts?.questionCount,
                workerAttentionCount: parts?.attentionCount ?? 0,
                progress: progress,
                currentWaveProgress: NucleicWorkerProgress.currentWave(nodes),
                tokens: tokenRollup)
        }

        var rowsByProject: [ProjectID: [NucleicSessionRow]] = [:]
        for row in finalRows { rowsByProject[row.projectID, default: []].append(row) }
        let projects = host.projects.map { project in
            let decoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
                facetDecoder?.project(project)
                ?? NucleicFacetCodec.decode(
                    from: project.appFacets,
                    namespace: NucleicFacetNamespace.project,
                    hostID: host.id,
                    key: project.id.rawValue)
            if let diagnostic = decoded.diagnostic { diagnostics.append(diagnostic) }
            let facet = project.appFacets?[NucleicFacetNamespace.project] == nil
                ? project.nucleicFacet(legacyFallback: true) : decoded.value
            return NucleicProjectProjection(
                project: project, facet: facet, hostID: host.id, hostLabel: host.hostLabel,
                localHostID: localHostID, sessionPool: rowsByProject[project.id] ?? [])
        }
        let projectByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection] = [:]
        for row in finalRows {
            openSessions[row.id] = NucleicOpenSessionProjection(
                row: row,
                project: projectByID[row.projectKey],
                workerTree: workerTrees[row.id]!,
                presentedApprovals: projectedApprovals[row.id] ?? [],
                readiness: .ready)
        }

        return ReadyHostFold(
            host: NucleicHostProjection(
                id: host.id, hostLabel: host.hostLabel, isRemote: host.id != localHostID,
                connectivity: host.connectivity, readiness: .ready, revision: host.revision,
                projects: projects, sessionRows: finalRows, updateRequired: nil),
            projects: projects,
            rows: finalRows,
            workerTrees: workerTrees,
            rollups: rollups,
            approvalsBySession: projectedApprovals,
            openSessions: openSessions,
            diagnostics: diagnostics)
    }

    /// Host-wide indexes equivalent to the Mac's `workerAnchor` ancestor lookup and
    /// `workerSummaries` descendant scope. Each advertised worker enters at most two buckets.
    private struct HostLineageIndex {
        let anchorBySession: [SessionID: SessionID]
        let workerIDsByAnchor: [SessionID: [SessionID]]
        let depthBySession: [SessionID: Int]
        let presentSessions: Set<SessionID>

        init(host: HydrangeaHostProjection) {
            presentSessions = Set(host.sessions.map(\.sessionID))
            var anchors: [SessionID: SessionID] = [:]
            var workers: [SessionID: [SessionID]] = [:]
            var seenByAnchor: [SessionID: Set<SessionID>] = [:]

            for row in host.sessions {
                let id = row.sessionID
                anchors[id] = host.tree.rootBySession[id]
                    ?? row.workerRootSessionID
                    ?? row.workerParentSessionID
                    ?? id
                // A root names itself (§10.2) so a stranded child can still say which tree it
                // belongs to. That self-anchor is an *identity*, not an edge — without this
                // guard every supervisor would turn up in its own workers panel.
                for advertisedAnchor in [row.workerRootSessionID, row.workerParentSessionID]
                    .compactMap({ $0 }) where advertisedAnchor != id
                {
                    if seenByAnchor[advertisedAnchor, default: []].insert(id).inserted {
                        workers[advertisedAnchor, default: []].append(id)
                    }
                }
            }

            var depths: [SessionID: Int] = [:]
            var stack: [(SessionID, Int)] = host.sessions.compactMap { row in
                host.tree.parentBySession[row.sessionID] == nil ? (row.sessionID, 0) : nil
            }
            while let (id, depth) = stack.popLast() {
                guard depths[id] == nil else { continue }
                depths[id] = depth
                for child in (host.tree.childrenBySession[id] ?? []).reversed() {
                    stack.append((child, depth + 1))
                }
            }

            anchorBySession = anchors
            workerIDsByAnchor = workers
            depthBySession = depths
        }

        func depth(of sessionID: SessionID, relativeTo anchor: SessionID) -> Int {
            let depth = depthBySession[sessionID] ?? 0
            guard presentSessions.contains(anchor), let anchorDepth = depthBySession[anchor] else {
                return depth + 1
            }
            return max(1, depth - anchorDepth)
        }
    }

    private struct WorkerTreeTemplate {
        let anchorSession: NucleicProjectionSessionKey
        let workers: [NucleicWorkerNode]
        let groups: [NucleicWorkerGroup]
        let progress: NucleicWorkerProgress
        let currentWaveProgress: NucleicWorkerProgress
        let tokenRollup: NucleicWorkerTokenRollup?

        func projected(for requested: NucleicProjectionSessionKey) -> NucleicWorkerTree {
            NucleicWorkerTree(
                requestedSession: requested,
                anchorSession: anchorSession,
                workers: workers,
                groups: groups,
                progress: progress,
                currentWaveProgress: currentWaveProgress,
                tokenRollup: tokenRollup)
        }
    }

    private static func makeWorkerTree(
        anchorID: SessionID,
        ids: [SessionID],
        host: HydrangeaHostProjection,
        lineage: HostLineageIndex,
        rowsByID: [SessionID: NucleicSessionRow],
        workerTokenTallies: [NucleicProjectionSessionKey: Int]?
    ) -> WorkerTreeTemplate {
        let nodes = makeNodes(
            ids: ids, anchor: anchorID, host: host, lineage: lineage, rowsByID: rowsByID)
        return WorkerTreeTemplate(
            anchorSession: NucleicProjectionSessionKey(
                hostID: host.id, sessionID: anchorID),
            workers: nodes,
            groups: NucleicWorkerGroup.arrange(nodes),
            progress: NucleicWorkerProgress(workers: nodes),
            currentWaveProgress: NucleicWorkerProgress.currentWave(nodes),
            tokenRollup: tokenRollup(nodes: nodes, tallies: workerTokenTallies))
    }

    private static func makeNodes(
        ids: [SessionID],
        anchor: SessionID,
        host: HydrangeaHostProjection,
        lineage: HostLineageIndex,
        rowsByID: [SessionID: NucleicSessionRow]
    ) -> [NucleicWorkerNode] {
        ids.compactMap { id in
            guard let row = rowsByID[id] else { return nil }
            let dependency = row.orchestraSequence?.dependsOnWorkerID
            return NucleicWorkerNode(
                row: row,
                parentSessionID: host.tree.parentBySession[id],
                depth: lineage.depth(of: id, relativeTo: anchor),
                runState: NucleicWorkerRunState(row: row),
                waitingOn: dependency.flatMap { rowsByID[$0]?.title })
        }
    }

    private static func tokenRollup(
        nodes: [NucleicWorkerNode],
        tallies: [NucleicProjectionSessionKey: Int]?
    ) -> NucleicWorkerTokenRollup? {
        guard !nodes.isEmpty, let tallies else { return nil }
        return NucleicWorkerTokenRollup(
            workers: nodes.count,
            tokens: nodes.reduce(into: 0) { $0 += tallies[$1.id] ?? 0 })
    }

    private static func collectApprovals(
        subscriptionIDs: [SessionID],
        buckets: [SessionID: [ApprovalRequest]],
        excluding answered: Set<ApprovalID>
    ) -> [ApprovalRequest] {
        var byID: [ApprovalID: ApprovalRequest] = [:]
        for subscriptionID in subscriptionIDs {
            for approval in buckets[subscriptionID] ?? [] where !answered.contains(approval.id) {
                byID[approval.id] = approval
            }
        }
        return byID.values.sorted(by: approvalOrder)
    }

}

private func approvalOrder(_ lhs: ApprovalRequest, _ rhs: ApprovalRequest) -> Bool {
    if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
    return lhs.id.rawValue < rhs.id.rawValue
}
