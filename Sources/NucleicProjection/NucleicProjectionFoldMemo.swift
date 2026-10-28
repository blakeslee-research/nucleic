import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

/// What `NucleicProjectionFold.fold(…, memo:)` remembers between folds, so a publish that changed
/// one host re-folds that host and reuses every other host's projects, rows, trees, rollups,
/// approvals and open sessions as they were. Pure memoization: every reuse is guarded by a key
/// covering everything `foldReadyHost` reads, so the output is the unmemoized fold's, exactly —
/// `NucleicProjectionFoldMemoTests` folds randomized meshes through both paths and compares.
///
/// Levels, all bounded by the snapshot most recently folded:
///
/// - **Per host** — one entry per ready host, replaced when that host re-folds and dropped when
///   the host leaves the snapshot or stops being ready.
/// - **Decoded facets** — inside a host's entry, the session and project facets decoded on its
///   last fold, keyed by row id and validated by the stored `JSONValue`. A host that re-folds
///   (one streaming session bumped it) re-decodes only the facets that actually changed. The table
///   is rebuilt from scratch on every fold of the host, so it holds exactly the rows that host
///   last carried — a per-fold generation, never an accumulation.
/// - **Rows, pools and worker templates** — inside a host's entry, a `HostRowState`: each row with
///   the inputs it was built from, every project's pool in sidebar order, the project projections,
///   and the worker-tree templates by anchor. A re-folded host rebuilds only rows whose inputs
///   changed and moves only those rows within the ordered pools (binary search with the exact
///   sidebar comparator); a worker template whose complete key is unchanged is handed back as it
///   was, arrays and all. Also a per-fold generation.
/// - **Merged tables** — the cross-host `sessionRowsByID`, worker trees, rollups, approvals and
///   open sessions, kept equal to the union of the host entries' folds. A re-folded host rewrites
///   only its own keys; a reused host costs nothing; a dropped host's keys leave with its entry.
///
/// Locked for the whole fold, like the engine's content cache, so the one owning store and a test
/// can't interleave two folds through one memo.
public final class NucleicProjectionFoldMemo: @unchecked Sendable {
    /// Running totals since `init` (or `removeAll`). Test and metrics accounting only.
    public struct Statistics: Sendable, Equatable {
        /// Ready hosts actually folded through the memo (a miss).
        public var hostFolds = 0
        /// Ready hosts whose previous fold was reused (a hit).
        public var hostReuses = 0
        /// Facet decodes answered from the previous fold of the same host.
        public var facetHits = 0
        /// Facet decodes performed, each then remembered.
        public var facetMisses = 0

        public init() {}
    }

    /// Test-only complexity accounting for the incremental fold — never a production metric or log
    /// field. Recorded only while `testInstrumentation` is non-nil (one optional check per site).
    public struct Instrumentation: Sendable, Equatable {
        /// `NucleicSessionRow` initialisations (each changed row once; unchanged rows are reused).
        public var rowConstructions = 0
        /// Sidebar-comparator calls made while ordering project pools (binary search or sort).
        public var orderComparisons = 0
        /// Rows binary-inserted into a pool: new, moved between projects, or with a new sort key.
        public var reinsertions = 0
        /// Pools ordered by a full sort instead (first fold, a reset, or a large change).
        public var poolSorts = 0
        /// Writes (removals included) to the merged `sessionRowsByID` index.
        public var indexWrites = 0
        /// Worker-tree templates built (the construction observer fires for each).
        public var workerTemplateBuilds = 0
        /// Worker-tree templates handed back from the previous fold of a re-folded host.
        public var workerTemplateReuses = 0

        public init() {}
    }

    let lock = NSLock()
    private var hosts: [HydrangeaProjectionHostID: HostEntry] = [:]
    private var overlaySlices: OverlaySlices?
    private var tallySlices: TallySlices?
    private var stats = Statistics()
    /// The union of the host entries' folds, or nil until the next fold rebuilds it.
    private var merged: MergedTables?
    /// Fold-time counters; nil (the default) records nothing. Caller holds `lock`.
    var counting: Instrumentation?

    public init() {}

    public var statistics: Statistics {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }

    /// Test-only: nil (the default) records nothing; assign `Instrumentation()` to start counting
    /// from zero, read it back after the folds of interest.
    public var testInstrumentation: Instrumentation? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return counting
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            counting = newValue
        }
    }

    /// Hosts remembered — at most the ready hosts of the last snapshot folded.
    public var hostEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hosts.count
    }

    /// Decoded facets remembered across every host — at most the rows those hosts carried.
    public var facetEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hosts.values.reduce(into: 0) {
            $0 += $1.facets.sessions.count + $1.facets.projects.count
        }
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        hosts = [:]
        overlaySlices = nil
        tallySlices = nil
        stats = Statistics()
        merged = nil
    }

    // MARK: - Fold-time access (caller holds `lock`)

    /// Everything that can change one ready host's `ReadyHostFold`:
    ///
    /// - `host` — the whole `HydrangeaHostProjection`: id, label, capabilities and peer facets
    ///   (readiness), connectivity, revision, projects, sessions (titles, status, archived,
    ///   app facets…), approval buckets, lineage tree, per-project pools. Its revision is compared
    ///   first, as the cheap miss; the full value is compared after it because a revision alone
    ///   is not an identity — a forgotten host that reconnects restarts its revision at 1 with
    ///   different rows. For an unchanged host the store hands back the same published value, so
    ///   that comparison short-circuits on shared array and dictionary storage.
    /// - `localHostID` — decides `isRemote` on the host and each row and project.
    /// - `overlays` — this host's slice of the viewer overlays (unseen, keywords, answered
    ///   approvals); the fold reads overlays only under this host's keys.
    /// - `workerTokenTallies` — this host's slice, or nil when the fold had none at all (nil and
    ///   empty differ: nil suppresses token rollups, empty rolls up zero).
    ///
    /// Nothing else reaches `foldReadyHost`: no clock, locale or global state. Sidebar-only
    /// inputs — mesh naming generation, the summaries generation, archived-row filtering — are
    /// applied by `AppStore`'s bridged reads after the fold, not inside it.
    struct HostKey: Equatable {
        let host: HydrangeaHostProjection
        let localHostID: String
        let overlays: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]
        let workerTokenTallies: [NucleicProjectionSessionKey: Int]?

        static func == (lhs: HostKey, rhs: HostKey) -> Bool {
            lhs.host.revision == rhs.host.revision
                && lhs.host.id == rhs.host.id
                && lhs.localHostID == rhs.localHostID
                && lhs.host == rhs.host
                && lhs.overlays == rhs.overlays
                && lhs.workerTokenTallies == rhs.workerTokenTallies
        }
    }

    private struct HostEntry {
        let key: HostKey
        let fold: NucleicProjectionFold.ReadyHostFold
        let facets: FacetTable
        let rows: HostRowState
    }

    /// The previous fold of this host if its key still matches, else nil.
    func reusableFold(for key: HostKey) -> NucleicProjectionFold.ReadyHostFold? {
        guard let entry = hosts[key.host.id], entry.key == key else { return nil }
        stats.hostReuses += 1
        return entry.fold
    }

    /// The facets the host's previous fold decoded, to seed this fold's decoder.
    func previousFacets(for hostID: HydrangeaProjectionHostID) -> FacetTable {
        hosts[hostID]?.facets ?? FacetTable()
    }

    /// The rows, ordered pools and worker templates of the host's previous fold, to diff against.
    func previousRows(for hostID: HydrangeaProjectionHostID) -> HostRowState? {
        hosts[hostID]?.rows
    }

    /// Remember a re-folded host and carry its change into the merged tables: its removed rows'
    /// keys leave, its changed rows enter the index, and its other tables are rewritten — the
    /// reused hosts' keys are untouched.
    func store(
        _ fold: NucleicProjectionFold.ReadyHostFold, for key: HostKey, decoder: FacetDecoder,
        rows: HostRowState, delta: HostRowDelta
    ) {
        stats.hostFolds += 1
        stats.facetHits += decoder.hits
        stats.facetMisses += decoder.misses
        hosts[key.host.id] = HostEntry(key: key, fold: fold, facets: decoder.next, rows: rows)
        guard var tables = merged else { return }
        merged = nil  // Drop the memo's reference so in-place writes don't copy twice.
        tables.remove(delta.removed.map { .init(hostID: key.host.id, sessionID: $0) })
        for row in delta.upserted { tables.sessionRowsByID[row.id] = row }
        tables.merge(fold)
        counting?.indexWrites += delta.removed.count + delta.upserted.count
        merged = tables
    }

    /// Drop every host the latest snapshot no longer folds as ready, and its merged keys.
    func retain(only hostIDs: Set<HydrangeaProjectionHostID>) {
        guard hosts.count != hostIDs.count || !hosts.keys.allSatisfy(hostIDs.contains) else {
            return
        }
        if var tables = merged {
            merged = nil
            for (hostID, entry) in hosts where !hostIDs.contains(hostID) {
                tables.remove(entry.fold.rows.map(\.id))
                counting?.indexWrites += entry.fold.rows.count
            }
            merged = tables
        }
        hosts = hosts.filter { hostIDs.contains($0.key) }
    }

    /// The merged tables for this fold. Maintained incrementally by `store` and `retain`; built from
    /// `folds` (the ready hosts in fold order) when there are none yet. `exact` is false when the
    /// snapshot repeated a ready host id — the per-host entries can't then account for every key,
    /// so the tables are built for this fold and forgotten.
    func mergedTables(
        folds: [NucleicProjectionFold.ReadyHostFold], exact: Bool
    ) -> MergedTables {
        if exact, let merged { return merged }
        var tables = MergedTables()
        for fold in folds {
            for row in fold.rows { tables.sessionRowsByID[row.id] = row }
            counting?.indexWrites += fold.rows.count
            tables.merge(fold)
        }
        merged = exact ? tables : nil
        return tables
    }

    // MARK: Per-host input slices

    private struct OverlaySlices {
        let source: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]
        let byHost: [String: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]]
    }

    private struct TallySlices {
        let source: [NucleicProjectionSessionKey: Int]
        let byHost: [String: [NucleicProjectionSessionKey: Int]]
    }

    /// The overlays split by host. Re-split only when the overlays changed; an unchanged table is
    /// usually the very same storage (the store memoises its overlay snapshot), so the check is
    /// O(1) and the slices handed back are the ones the previous keys hold, compared just as fast.
    func overlaySlices(
        _ overlays: NucleicViewerOverlays
    ) -> [String: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]] {
        if let cached = overlaySlices, cached.source == overlays.sessions { return cached.byHost }
        var byHost: [String: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]] = [:]
        for (key, overlay) in overlays.sessions { byHost[key.hostID, default: [:]][key] = overlay }
        overlaySlices = OverlaySlices(source: overlays.sessions, byHost: byHost)
        return byHost
    }

    func tallySlices(
        _ tallies: [NucleicProjectionSessionKey: Int]?
    ) -> [String: [NucleicProjectionSessionKey: Int]]? {
        guard let tallies else { return nil }
        if let cached = tallySlices, cached.source == tallies { return cached.byHost }
        var byHost: [String: [NucleicProjectionSessionKey: Int]] = [:]
        for (key, tokens) in tallies { byHost[key.hostID, default: [:]][key] = tokens }
        tallySlices = TallySlices(source: tallies, byHost: byHost)
        return byHost
    }
}

// MARK: - Merged tables

/// The cross-host tables of a `NucleicProjection`. Every key is host-qualified and each host's
/// tables are keyed by exactly its rows' ids, so a host's share can be replaced without touching
/// another's — the merge order the reference fold uses can't matter.
struct MergedTables {
    var sessionRowsByID: [NucleicProjectionSessionKey: NucleicSessionRow] = [:]
    var workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTree] = [:]
    var rollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup] = [:]
    var approvalsBySession: [NucleicProjectionSessionKey: [NucleicPresentedApproval]] = [:]
    var openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection] = [:]

    /// Everything but `sessionRowsByID`, whose writes the callers count and scope themselves.
    mutating func merge(_ fold: NucleicProjectionFold.ReadyHostFold) {
        workerTrees.merge(fold.workerTrees) { _, new in new }
        rollups.merge(fold.rollups) { _, new in new }
        approvalsBySession.merge(fold.approvalsBySession) { _, new in new }
        openSessions.merge(fold.openSessions) { _, new in new }
    }

    mutating func remove(_ keys: [NucleicProjectionSessionKey]) {
        for key in keys {
            sessionRowsByID.removeValue(forKey: key)
            workerTrees.removeValue(forKey: key)
            rollups.removeValue(forKey: key)
            approvalsBySession.removeValue(forKey: key)
            openSessions.removeValue(forKey: key)
        }
    }
}

// MARK: - Rows, ordered pools and worker templates

/// Everything one `NucleicSessionRow` is built from beyond its host: the summary (its facet is
/// decoded from the summary's own `appFacets`, and every sidebar-order field — `favorite`,
/// `lastUserMessageAt`, `createdAt`, the id — is a summary field), this viewer's overlay for it,
/// and the rollup counts its workers contribute. The host-wide inputs — host id, `hostLabel`,
/// `localHostID` — are checked once per host on `HostRowState`. Equal inputs build an equal row.
struct RowInputs: Equatable {
    let summary: SessionSummary
    let overlay: NucleicViewerSessionOverlay?
    let workerApprovalCount: Int
    let workerQuestionCount: Int?
    let workerAttentionCount: Int
}

/// One host's rows as its last fold left them, so the next fold of that host can diff instead of
/// rebuild. Invariants, each established by a full rebuild and preserved by every incremental step:
///
/// - `rows` holds every row the fold produced, each with the inputs it was built from.
/// - When `poolsAreExact`, `pools[p]` is exactly the rows whose `projectID` is `p`, sorted by
///   `NucleicProjectProjection.sidebarOrder`. That comparator is a strict total order over one
///   host's rows (the session id breaks every tie and is unique per host), so the sorted pool is
///   unique: whatever reaches it — a full sort or the previous pool with changed rows removed and
///   binary-inserted — is the reference fold's pool. A host whose sessions repeat an id isn't
///   exact; its next fold sorts in full.
/// - `projects` holds each listed project's projection with the `WireProject` it came from.
/// - `workerTemplates` holds each anchor's worker-tree template, reusable under its complete key
///   (see `NucleicProjectionFold.WorkerTreeTemplate`).
struct HostRowState {
    struct RowEntry {
        let inputs: RowInputs
        let row: NucleicSessionRow
    }

    struct ProjectEntry {
        let project: WireProject
        let projection: NucleicProjectProjection
    }

    /// Rows are reusable only under the same host-wide inputs.
    let hostLabel: String
    let localHostID: String
    let rows: [SessionID: RowEntry]
    let pools: [ProjectID: [NucleicSessionRow]]
    let poolsAreExact: Bool
    let projects: [ProjectID: ProjectEntry]
    let workerTemplates: [SessionID: NucleicProjectionFold.WorkerTreeTemplate]
}

/// What a re-folded host changed relative to its previous entry (or to nothing, for a new entry):
/// the ids it no longer carries and the rows it rebuilt. Rows it reused are equal to the ones the
/// merged index already holds.
struct HostRowDelta {
    let removed: [SessionID]
    let upserted: [NucleicSessionRow]
}

/// A memoized host fold's in-out: the previous state in, the next state and its delta out.
struct RememberedRows {
    let previous: HostRowState?
    var next: HostRowState?
    var delta: HostRowDelta?

    init(previous: HostRowState?) {
        self.previous = previous
    }
}

// MARK: - Decoded-facet cache

/// One host's decoded facets, by row id. `raw` is the namespace's stored `JSONValue`; a decode is
/// a pure function of it plus the host id and row id that key the table (both appear only in the
/// diagnostic), so an equal `raw` under the same key is an equal result.
struct FacetTable {
    struct Entry<Value> {
        let raw: JSONValue
        let value: Value?
        let diagnostic: NucleicFacetDiagnostic?
    }

    var sessions: [SessionID: Entry<NucleicSessionFacet>] = [:]
    var projects: [ProjectID: Entry<NucleicProjectFacet>] = [:]
}

/// The facet decodes of one host fold: answers from `previous` when the stored value is unchanged,
/// decodes otherwise, and records every answer it gave in `next` — which replaces `previous`.
struct FacetDecoder {
    let hostID: String
    let previous: FacetTable
    private(set) var next = FacetTable()
    private(set) var hits = 0
    private(set) var misses = 0

    init(hostID: String, previous: FacetTable) {
        self.hostID = hostID
        self.previous = previous
    }

    mutating func session(
        _ summary: SessionSummary
    ) -> (value: NucleicSessionFacet?, diagnostic: NucleicFacetDiagnostic?) {
        let id = summary.sessionID
        // Absent namespace: the codec answers (nil, nil) without decoding; nothing to remember.
        guard let raw = summary.appFacets?[NucleicFacetNamespace.session] else { return (nil, nil) }
        if let cached = previous.sessions[id], cached.raw == raw {
            hits += 1
            next.sessions[id] = cached
            return (cached.value, cached.diagnostic)
        }
        misses += 1
        let decoded: (value: NucleicSessionFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: summary.appFacets, namespace: NucleicFacetNamespace.session,
                hostID: hostID, key: id.rawValue)
        next.sessions[id] = FacetTable.Entry(
            raw: raw, value: decoded.value, diagnostic: decoded.diagnostic)
        return decoded
    }

    mutating func project(
        _ project: WireProject
    ) -> (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) {
        let id = project.id
        guard let raw = project.appFacets?[NucleicFacetNamespace.project] else { return (nil, nil) }
        if let cached = previous.projects[id], cached.raw == raw {
            hits += 1
            next.projects[id] = cached
            return (cached.value, cached.diagnostic)
        }
        misses += 1
        let decoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: project.appFacets, namespace: NucleicFacetNamespace.project,
                hostID: hostID, key: id.rawValue)
        next.projects[id] = FacetTable.Entry(
            raw: raw, value: decoded.value, diagnostic: decoded.diagnostic)
        return decoded
    }
}
