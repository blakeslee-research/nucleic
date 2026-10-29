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
        var rowsByID = [NucleicProjectionSessionKey: NucleicSessionRow](
            minimumCapacity: sessionRows.count)
        for row in sessionRows { rowsByID[row.id] = row }
        self.init(
            revision: revision, localHostID: localHostID, hosts: hosts, projects: projects,
            sessionRows: sessionRows, sessionRowsByID: rowsByID, workerTrees: workerTrees,
            supervisorRollups: supervisorRollups,
            presentedApprovalsBySession: presentedApprovalsBySession,
            openSessions: openSessions, updateRequiredEntries: updateRequiredEntries,
            diagnostics: diagnostics)
    }

    /// The memoized fold's spelling: `sessionRowsByID` is the fold memo's merged index, kept equal
    /// to the index the public `init` would derive from `sessionRows` by updating only the keys of
    /// the hosts that re-folded (`NucleicProjectionFoldMemoTests` compares the two).
    init(
        revision: UInt64,
        localHostID: String,
        hosts: [NucleicHostProjection],
        projects: [NucleicProjectProjection],
        sessionRows: [NucleicSessionRow],
        sessionRowsByID: [NucleicProjectionSessionKey: NucleicSessionRow],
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
        self.sessionRowsByID = sessionRowsByID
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
    /// unchanged host is reused rather than rebuilt (see `NucleicProjectionFoldMemo` for the key);
    /// a changed host rebuilds only its changed rows, re-orders only those within its project pools,
    /// and reuses worker templates whose key is unchanged. The result is identical with or without
    /// it; without it is the reference fold — every row built, every pool fully sorted, every table
    /// merged afresh — that the memo is tested against. `workerTreeConstructionObserver` fires once
    /// per worker-tree template actually built: never for a reused host, and, through the memo,
    /// never for a template handed back unchanged.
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
        var readyFolds: [ReadyHostFold] = []
        var repeatsReadyHost = false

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
            // Only a host on a live, authenticated connection can be update-required
            // (`nucleicReadiness`); a disconnected or never-authenticated one is `unknown` — no
            // row, no entry, nothing claimed about its build. Its absence is the sidebar's
            // unreachable row to explain.
            switch readiness {
            case .ready:
                break
            case .unknown:
                projectedHosts.append(
                    NucleicHostProjection(
                        id: host.id, hostLabel: host.hostLabel,
                        isRemote: host.id != localHostID, connectivity: host.connectivity,
                        readiness: readiness, revision: host.revision, projects: [],
                        sessionRows: [], updateRequired: nil))
                continue
            case .requiresUpdate(let reason):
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
                if !readyHostIDs.insert(host.id).inserted { repeatsReadyHost = true }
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
                    var remembered: RememberedRows? = RememberedRows(
                        previous: memo.previousRows(for: host.id))
                    hostFold = foldReadyHost(
                        host, localHostID: localHostID, overlays: overlays,
                        workerTokenTallies: workerTokenTallies, facets: &facets,
                        remembered: &remembered, counting: &memo.counting,
                        workerTreeConstructionObserver: workerTreeConstructionObserver)
                    memo.store(
                        hostFold, for: key, decoder: facets!, rows: remembered!.next!,
                        delta: remembered!.delta!)
                }
                readyFolds.append(hostFold)
            } else {
                var facets: FacetDecoder?
                var remembered: RememberedRows?
                var counting: NucleicProjectionFoldMemo.Instrumentation?
                hostFold = foldReadyHost(
                    host, localHostID: localHostID, overlays: overlays,
                    workerTokenTallies: workerTokenTallies, facets: &facets,
                    remembered: &remembered, counting: &counting,
                    workerTreeConstructionObserver: workerTreeConstructionObserver)
                allWorkerTrees.merge(hostFold.workerTrees) { _, new in new }
                allRollups.merge(hostFold.rollups) { _, new in new }
                approvalsBySession.merge(hostFold.approvalsBySession) { _, new in new }
                allOpenSessions.merge(hostFold.openSessions) { _, new in new }
            }
            projectedHosts.append(hostFold.host)
            allProjects.append(contentsOf: hostFold.projects)
            allRows.append(contentsOf: hostFold.rows)
            diagnostics.append(contentsOf: hostFold.diagnostics)
        }

        guard let memo else {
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
        memo.retain(only: readyHostIDs)
        let merged = memo.mergedTables(folds: readyFolds, exact: !repeatsReadyHost)
        return NucleicProjection(
            revision: rows.revision,
            localHostID: localHostID,
            hosts: projectedHosts,
            projects: allProjects,
            sessionRows: allRows,
            sessionRowsByID: merged.sessionRowsByID,
            workerTrees: merged.workerTrees,
            supervisorRollups: merged.rollups,
            presentedApprovalsBySession: merged.approvalsBySession,
            openSessions: merged.openSessions,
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

    /// `remembered` is nil on the reference path. Through the memo it carries the host's previous
    /// `HostRowState` in and this fold's state and `HostRowDelta` out: rows whose `RowInputs` are
    /// unchanged are the previous rows, pools change only where rows did, and a worker template
    /// whose key is unchanged is handed back whole. `counting` is the memo's test instrumentation.
    private static func foldReadyHost(
        _ host: HydrangeaHostProjection,
        localHostID: String,
        overlays: NucleicViewerOverlays,
        workerTokenTallies: [NucleicProjectionSessionKey: Int]?,
        facets facetDecoder: inout FacetDecoder?,
        remembered: inout RememberedRows?,
        counting: inout NucleicProjectionFoldMemo.Instrumentation?,
        workerTreeConstructionObserver: ((NucleicProjectionSessionKey) -> Void)?
    ) -> ReadyHostFold {
        let lineage = HostLineageIndex(host: host)
        var diagnostics: [NucleicFacetDiagnostic] = []
        // A repeated session id keeps its last summary, here and for its row below.
        var facetsByID: [SessionID: NucleicSessionFacet] = [:]
        var summariesByID: [SessionID: SessionSummary] = [:]
        for summary in host.sessions {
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
            facetsByID[summary.sessionID] = facet
            summariesByID[summary.sessionID] = summary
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
            // tree-approval subscription exists). The workers' summaries and decoded facets — the
            // very fields their rows carry — are the authoritative rollup input: each carries its
            // pending counts, status, and autoship alarms. Approval bodies above are retained
            // solely to build the composer's presented cards.
            var approvalCount = 0
            var questionCount: Int?
            var attentionCount = 0
            for workerID in workerIDs {
                guard let worker = summariesByID[workerID] else { continue }
                let facet = facetsByID[workerID]
                approvalCount += worker.pendingApprovalCount
                if questionCount == nil { questionCount = worker.pendingQuestionCount }
                if worker.pendingApprovalCount > 0
                    || facet?.autoShipFailed == true || facet?.autoShipConflict == true
                    // A just-answered request can leave the worker at awaiting-approval until the
                    // backend round-trip settles. Its count is already zero, but the defensive
                    // status-only block still needs one cue. Awaiting-input alone never counts.
                    || (worker.status == .awaitingApproval && worker.pendingApprovalCount == 0)
                {
                    attentionCount += 1
                }
            }
            rollupParts[sessionID] = (
                approvalCount: approvalCount,
                questionCount: questionCount,
                attentionCount: attentionCount)
        }

        // Each row is built once, from its last summary and its workers' rollup. Through the memo,
        // a row whose inputs and host-wide inputs are unchanged is the previous fold's row.
        let previous = remembered?.previous
        let rowsReusable = previous.map {
            $0.hostLabel == host.hostLabel && $0.localHostID == localHostID
        } ?? false
        var finalRowsByID = [SessionID: NucleicSessionRow](minimumCapacity: summariesByID.count)
        var rowEntries: [SessionID: HostRowState.RowEntry] = [:]
        var rebuilt: [NucleicSessionRow] = []
        var added = 0
        for summary in host.sessions where finalRowsByID[summary.sessionID] == nil {
            let sessionID = summary.sessionID
            let latest = summariesByID[sessionID] ?? summary
            let key = NucleicProjectionSessionKey(hostID: host.id, sessionID: sessionID)
            let overlay = overlays.sessions[key]
            let rollup = rollupParts[sessionID]
            let inputs = remembered == nil
                ? nil
                : RowInputs(
                    summary: latest, overlay: overlay,
                    workerApprovalCount: rollup?.approvalCount ?? 0,
                    workerQuestionCount: rollup?.questionCount,
                    workerAttentionCount: rollup?.attentionCount ?? 0)
            let row: NucleicSessionRow
            if rowsReusable, let inputs, let entry = previous?.rows[sessionID],
                entry.inputs == inputs
            {
                row = entry.row
            } else {
                row = NucleicSessionRow(
                    summary: latest,
                    facet: facetsByID[sessionID],
                    hostID: host.id,
                    hostLabel: host.hostLabel,
                    localHostID: localHostID,
                    overlay: overlay,
                    workerApprovalCount: rollup?.approvalCount ?? 0,
                    workerQuestionCount: rollup?.questionCount,
                    workerAttentionCount: rollup?.attentionCount ?? 0)
                counting?.rowConstructions += 1
                if remembered != nil {
                    rebuilt.append(row)
                    if previous?.rows[sessionID] == nil { added += 1 }
                }
            }
            finalRowsByID[sessionID] = row
            if let inputs { rowEntries[sessionID] = HostRowState.RowEntry(inputs: inputs, row: row) }
        }

        let finalRows = host.sessions.compactMap { finalRowsByID[$0.sessionID] }
        let repeatsSession = finalRowsByID.count != host.sessions.count
        // `finalRowsByID.count - added` previous rows are still here; scan only if some left.
        var removed: [SessionID] = []
        if let previous, previous.rows.count > finalRowsByID.count - added {
            for id in previous.rows.keys where finalRowsByID[id] == nil { removed.append(id) }
        }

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
                let made = makeWorkerTree(
                    anchorID: anchorID,
                    ids: lineage.workerIDsByAnchor[anchorID] ?? [],
                    host: host,
                    lineage: lineage,
                    rowsByID: finalRowsByID,
                    workerTokenTallies: workerTokenTallies,
                    retained: previous?.workerTemplates[anchorID])
                if made.built {
                    workerTreeConstructionObserver?(made.template.anchorSession)
                    counting?.workerTemplateBuilds += 1
                } else {
                    counting?.workerTemplateReuses += 1
                }
                workerTreeCache[anchorID] = made.template
                template = made.template
            }
            workerTrees[row.id] = template.projected(for: row.id)

            // A row that anchors its tree rolls up exactly that tree's workers: same ids, same
            // anchor, same tallies.
            let nodes: [NucleicWorkerNode]
            let progress: NucleicWorkerProgress
            let currentWaveProgress: NucleicWorkerProgress
            let tokens: NucleicWorkerTokenRollup?
            if anchorID == row.sessionID {
                nodes = template.workers
                progress = template.progress
                currentWaveProgress = template.currentWaveProgress
                tokens = template.tokenRollup
            } else {
                nodes = makeNodes(
                    ids: lineage.workerIDsByAnchor[row.sessionID] ?? [],
                    anchor: row.sessionID, host: host, lineage: lineage,
                    rowsByID: finalRowsByID)
                progress = NucleicWorkerProgress(workers: nodes)
                currentWaveProgress = NucleicWorkerProgress.currentWave(nodes)
                tokens = tokenRollup(nodes: nodes, tallies: workerTokenTallies)
            }
            let parts = rollupParts[row.sessionID]
            rollups[row.id] = NucleicSupervisorRollup(
                workerCount: nodes.count,
                workerApprovalCount: parts?.approvalCount ?? 0,
                workerQuestionCount: parts?.questionCount,
                workerAttentionCount: parts?.attentionCount ?? 0,
                progress: progress,
                currentWaveProgress: currentWaveProgress,
                tokens: tokens)
        }

        // Each project's pool in sidebar order. Through the memo, the previous pools with only the
        // rebuilt and removed rows moved (`touched` names the pools that changed); otherwise — the
        // reference path, a new host, a repeated session id — sorted in full.
        let pools: [ProjectID: [NucleicSessionRow]]
        var touched: Set<ProjectID>?
        if let previous, previous.poolsAreExact, !repeatsSession {
            let reordered = reorderedPools(
                previous: previous, rebuilt: rebuilt, removed: removed, counting: &counting)
            pools = reordered.pools
            touched = reordered.touched
        } else {
            var grouped: [ProjectID: [NucleicSessionRow]] = [:]
            for row in finalRows { grouped[row.projectID, default: []].append(row) }
            pools = grouped.mapValues { sortedPool($0, counting: &counting) }
        }

        var projectEntries: [ProjectID: HostRowState.ProjectEntry] = [:]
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
            // An untouched pool under the same project value and host-wide inputs projects the same.
            let projection: NucleicProjectProjection
            if rowsReusable, let touched, !touched.contains(project.id),
                let entry = previous?.projects[project.id], entry.project == project
            {
                projection = entry.projection
            } else {
                projection = NucleicProjectProjection(
                    project: project, facet: facet, hostID: host.id, hostLabel: host.hostLabel,
                    localHostID: localHostID, orderedSessionPool: pools[project.id] ?? [])
            }
            if remembered != nil {
                projectEntries[project.id] = HostRowState.ProjectEntry(
                    project: project, projection: projection)
            }
            return projection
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

        if remembered != nil {
            remembered?.next = HostRowState(
                hostLabel: host.hostLabel, localHostID: localHostID, rows: rowEntries,
                pools: pools, poolsAreExact: !repeatsSession, projects: projectEntries,
                workerTemplates: workerTreeCache)
            remembered?.delta = HostRowDelta(removed: removed, upserted: rebuilt)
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

    /// The previous pools with the `removed` rows, and the rebuilt rows whose project or sidebar
    /// key changed, taken out (one pass per touched pool); rebuilt rows with an unchanged key
    /// replaced where they stand; and the rest binary-inserted at their place. Each pool stays
    /// exactly the sorted pool (see `HostRowState`); a pool receiving many rows is re-sorted instead.
    private static func reorderedPools(
        previous: HostRowState,
        rebuilt: [NucleicSessionRow],
        removed: [SessionID],
        counting: inout NucleicProjectionFoldMemo.Instrumentation?
    ) -> (pools: [ProjectID: [NucleicSessionRow]], touched: Set<ProjectID>) {
        var leaving: [ProjectID: Set<SessionID>] = [:]
        var replacing: [ProjectID: [SessionID: NucleicSessionRow]] = [:]
        var arriving: [ProjectID: [NucleicSessionRow]] = [:]
        for id in removed {
            guard let old = previous.rows[id]?.row else { continue }
            leaving[old.projectID, default: []].insert(id)
        }
        for row in rebuilt {
            if let old = previous.rows[row.sessionID]?.row {
                if old.projectID == row.projectID,
                    NucleicProjectProjection.hasSameSidebarKey(old, row)
                {
                    replacing[row.projectID, default: [:]][row.sessionID] = row
                    continue
                }
                leaving[old.projectID, default: []].insert(row.sessionID)
            }
            arriving[row.projectID, default: []].append(row)
        }

        var pools = previous.pools
        let touched = Set(leaving.keys).union(replacing.keys).union(arriving.keys)
        for projectID in touched {
            var pool = pools.removeValue(forKey: projectID) ?? []
            let gone = leaving[projectID] ?? []
            let replacements = replacing[projectID] ?? [:]
            if !gone.isEmpty || !replacements.isEmpty {
                var kept: [NucleicSessionRow] = []
                kept.reserveCapacity(pool.count)
                for row in pool where !gone.contains(row.sessionID) {
                    kept.append(replacements[row.sessionID] ?? row)
                }
                pool = kept
            }
            let incoming = arriving[projectID] ?? []
            if incoming.count > max(8, pool.count / 8) {
                pool = sortedPool(pool + incoming, counting: &counting)
            } else {
                for row in incoming { insert(row, into: &pool, counting: &counting) }
            }
            if !pool.isEmpty { pools[projectID] = pool }
        }
        return (pools, touched)
    }

    /// Lower-bound binary insertion with the sidebar comparator: at most ⌈log₂(n + 1)⌉ comparisons.
    private static func insert(
        _ row: NucleicSessionRow,
        into pool: inout [NucleicSessionRow],
        counting: inout NucleicProjectionFoldMemo.Instrumentation?
    ) {
        var low = 0
        var high = pool.count
        while low < high {
            let mid = (low + high) / 2
            counting?.orderComparisons += 1
            if NucleicProjectProjection.sidebarOrder(pool[mid], row) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        pool.insert(row, at: low)
        counting?.reinsertions += 1
    }

    private static func sortedPool(
        _ pool: [NucleicSessionRow],
        counting: inout NucleicProjectionFoldMemo.Instrumentation?
    ) -> [NucleicSessionRow] {
        guard counting != nil else { return pool.sorted(by: NucleicProjectProjection.sidebarOrder) }
        var comparisons = 0
        let sorted = pool.sorted {
            comparisons += 1
            return NucleicProjectProjection.sidebarOrder($0, $1)
        }
        counting?.orderComparisons += comparisons
        counting?.poolSorts += 1
        return sorted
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

    /// One anchor's worker tree, shared by every row in that tree. Internal so a host's
    /// `HostRowState` can carry it to the next fold.
    ///
    /// **Retention key.** `groups`, `progress`, `currentWaveProgress` and `tokenRollup` are pure
    /// functions of `anchorSession`, `workers` and the token tallies, so a template is handed back
    /// across folds (arrays and all) exactly when, for the same anchor on the same host:
    ///
    /// - `workers` is equal — the same worker ids in the same lineage order, and for each worker
    ///   its whole `NucleicSessionRow` (status, disposition, pending approval and question counts,
    ///   worker rollup counts, autoship failure/conflict, `orchestraBatch` and `orchestraSequence`
    ///   placement with id, name, purpose, step and dependency, `createdAt`, `updatedAt`, title,
    ///   host label, every other row field), its `parentSessionID`, `depth`, `runState` and
    ///   `waitingOn` (the dependency's title); and
    /// - `tokenRollup` is equal — the worker count and the tally sum (nil when the fold had no
    ///   tallies).
    ///
    /// The key is the template's own inputs compared whole rather than a digest of them, so it
    /// can't omit a field the arrangement, the run states or the wave read.
    struct WorkerTreeTemplate {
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
        workerTokenTallies: [NucleicProjectionSessionKey: Int]?,
        retained: WorkerTreeTemplate?
    ) -> (template: WorkerTreeTemplate, built: Bool) {
        let nodes = makeNodes(
            ids: ids, anchor: anchorID, host: host, lineage: lineage, rowsByID: rowsByID)
        let tokens = tokenRollup(nodes: nodes, tallies: workerTokenTallies)
        if let retained, retained.workers == nodes, retained.tokenRollup == tokens {
            return (retained, false)
        }
        let template = WorkerTreeTemplate(
            anchorSession: NucleicProjectionSessionKey(
                hostID: host.id, sessionID: anchorID),
            workers: nodes,
            groups: NucleicWorkerGroup.arrange(nodes),
            progress: NucleicWorkerProgress(workers: nodes),
            currentWaveProgress: NucleicWorkerProgress.currentWave(nodes),
            tokenRollup: tokens)
        return (template, true)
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
