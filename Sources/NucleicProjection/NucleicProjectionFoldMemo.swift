import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

/// What `NucleicProjectionFold.fold(…, memo:)` remembers between folds, so a publish that changed
/// one host re-folds that host and reuses every other host's projects, rows, trees, rollups,
/// approvals and open sessions as they were. Pure memoization: every reuse is guarded by a key
/// covering everything `foldReadyHost` reads, so the output is the unmemoized fold's, exactly —
/// `NucleicProjectionFoldMemoTests` folds randomized meshes through both paths and compares.
///
/// Two levels, both bounded by the snapshot most recently folded:
///
/// - **Per host** — one entry per ready host, replaced when that host re-folds and dropped when
///   the host leaves the snapshot or stops being ready.
/// - **Decoded facets** — inside a host's entry, the session and project facets decoded on its
///   last fold, keyed by row id and validated by the stored `JSONValue`. A host that re-folds
///   (one streaming session bumped it) re-decodes only the facets that actually changed. The table
///   is rebuilt from scratch on every fold of the host, so it holds exactly the rows that host
///   last carried — a per-fold generation, never an accumulation.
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

    let lock = NSLock()
    private var hosts: [HydrangeaProjectionHostID: HostEntry] = [:]
    private var overlaySlices: OverlaySlices?
    private var tallySlices: TallySlices?
    private var stats = Statistics()

    public init() {}

    public var statistics: Statistics {
        lock.lock()
        defer { lock.unlock() }
        return stats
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

    func store(
        _ fold: NucleicProjectionFold.ReadyHostFold, for key: HostKey, decoder: FacetDecoder
    ) {
        stats.hostFolds += 1
        stats.facetHits += decoder.hits
        stats.facetMisses += decoder.misses
        hosts[key.host.id] = HostEntry(key: key, fold: fold, facets: decoder.next)
    }

    /// Drop every host the latest snapshot no longer folds as ready.
    func retain(only hostIDs: Set<HydrangeaProjectionHostID>) {
        guard hosts.count != hostIDs.count || !hosts.keys.allSatisfy(hostIDs.contains) else {
            return
        }
        hosts = hosts.filter { hostIDs.contains($0.key) }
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
