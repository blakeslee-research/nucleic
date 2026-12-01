import Foundation
import HydrangeaProtocol
import HydrangeaMesh

// Tenancy T4 (plan §7.2): the in-process node view layer. It answers, for one node, what that node may see of the hosts
// it dials, for hydrangead's `mesh*` control commands and (later) the external agent gateway's read-only tools.
//
// Rules this file keeps (plan §7.2.5, part V-B):
// - It never reads `HydrangeaNode.events` (that stream has one reader). It reads the peer snapshot and the runner cards
//   through package accessors (`HydrangeaNode+View.swift`) and parks on `HydrangeaNode.viewChanges`.
// - It serves only what the Macs serve this device over its live connections: nothing from local stores, mirrors,
//   durability shards or heads. The serving Mac's tenancy T3 checks stay the only source of truth.
// - Sessions are served only for a host that is connected and whose session list arrived on the current connection;
//   anything read from the dashboard (projects, `repoKey`) only when the dashboard arrived on it too.
// - Scope is checked on every read. Every answer is bounded; the session list is paged.

/// What a caller may see. nil means no narrowing.
package struct HydrangeaNodeViewScope: Sendable, Equatable {
    /// Device IDs of hosts.
    package var hosts: Set<String>?
    /// Repo identities (`SharedProjectIdentity.key`, the strings `GuestGrant.projects` holds). Only a guest's dashboard carries
    /// `repoKey` (Q2 (A)), so this narrows a guest's view only: on a member's view every project is outside a non-nil set.
    /// A project whose host sent no `repoKey` is outside every non-nil set (fail closed).
    package var projectKeys: Set<String>?
    package init(hosts: Set<String>? = nil, projectKeys: Set<String>? = nil) {
        self.hosts = hosts
        self.projectKeys = projectKeys
    }
    package static let everything = HydrangeaNodeViewScope()

    func admits(host deviceID: String) -> Bool {
        hosts?.contains(deviceID) ?? true
    }

    func admits(project: WireProject) -> Bool {
        guard let projectKeys else { return true }
        guard let key = project.repoKey else { return false }
        return projectKeys.contains(key)
    }
}

package struct HydrangeaNodeViewLimits: Sendable, Equatable {
    package var maxFollows: Int            // 32 followed (host, session) pairs per node
    package var maxFollowsPerHolder: Int   // 8 per holder (a control client, or one gateway connector)
    package var followBufferEvents: Int    // 1,024 events kept per follow
    package var followBufferBytes: Int     // 1 MiB per follow (encoded size)
    package var followIdle: Duration       // 60 s without a reader closes a follow
    package var maxWait: Duration          // 60 s, as `sessionEvents`
    package var maxPageEvents: Int         // 512 transcript events
    package var maxPageSessions: Int       // 1,000 sessions; default 200
    package var maxPageBytes: Int          // 1 MiB, a quarter of the control socket's 4 MiB frame; default 256 KiB
    package var diffTimeout: Duration      // 15 s
    package static let standard = HydrangeaNodeViewLimits()

    package init(
        maxFollows: Int = 32,
        maxFollowsPerHolder: Int = 8,
        followBufferEvents: Int = 1_024,
        followBufferBytes: Int = 1 << 20,
        followIdle: Duration = .seconds(60),
        maxWait: Duration = .seconds(60),
        maxPageEvents: Int = 512,
        maxPageSessions: Int = 1_000,
        maxPageBytes: Int = 1 << 20,
        diffTimeout: Duration = .seconds(15)
    ) {
        self.maxFollows = maxFollows
        self.maxFollowsPerHolder = maxFollowsPerHolder
        self.followBufferEvents = followBufferEvents
        self.followBufferBytes = followBufferBytes
        self.followIdle = followIdle
        self.maxWait = maxWait
        self.maxPageEvents = maxPageEvents
        self.maxPageSessions = maxPageSessions
        self.maxPageBytes = maxPageBytes
        self.diffTimeout = diffTimeout
    }

    /// Sessions per page when the caller names none.
    package static let defaultPageSessions = 200
    /// Bytes per answer when the caller names none (256 KiB).
    package static let defaultPageBytes = 256 * 1_024

    /// How long a fetched diff is served again (3 s), keyed by (host, session). Only to a caller that passed the scope and
    /// host-list pre-check first, never across a change of the client generation or of the host's connection, and never
    /// after the session's summary changed or the session left the host's list (`HydrangeaNodeView.diff`).
    static let diffCacheLifetime: Duration = .seconds(3)
    /// Diffs kept at once (8), each cut to `maxPageBytes` before it is kept.
    static let diffCacheEntries = 8
    /// Answers of `sessions` remembered (4), so a caller whose cursor is a few feed bumps old but whose view did not change
    /// still parks instead of being answered at once with the same view.
    static let rememberedAnswers = 4

    // Worst-case memory of the layer with the standard limits, in counted JSON (the `JSONEncoder` size of each event or
    // diff; Swift values in memory are larger by a constant factor):
    // - follow buffers: 32 follows x 1 MiB (`followBufferBytes`, at most 1,024 events) = 32 MiB; a snapshot or a batch is
    //   cut to both limits before it is appended, so the buffer never holds more, even for a moment;
    // - gap fills: one per follow, in flight or kept for the next page, each at most 512 events (`maxPageEvents`) and
    //   1 MiB (`followBufferBytes`; the first event of a fill is always kept so a fill advances) = 32 MiB, plus the one
    //   chunk the host is sending when a fill stops;
    // - the diff cache: 8 x 1 MiB (`maxPageBytes`) = 8 MiB;
    // - remembered `sessions` answers: 4 copies of a caller's served view (session summaries and projects).
    // In all about 72 MiB plus four served views.
}

/// Cursor over the node's view. `epoch` is random per `HydrangeaNodeView` instance, because generation IDs
/// (`nextGenerationID`) and the change feed start at 0 in every process: a cursor from another epoch is answered at once with
/// the current state, never parked.
package struct HydrangeaNodeViewCursor: Sendable, Equatable, Codable {
    package let epoch: UInt64
    package let generation: UInt64
    package let sequence: UInt64

    package init(epoch: UInt64, generation: UInt64, sequence: UInt64) {
        self.epoch = epoch
        self.generation = generation
        self.sequence = sequence
    }
}

/// Who holds a follow, for `maxFollowsPerHolder`: `control/<client id>` (`HydrangeadClientRecord.id`) or, for gateway G3,
/// `gateway/<connector id>`, so each connector counts on its own. A holder counts every follow it is a reader of.
package struct HydrangeaNodeViewHolder: Sendable, Hashable {
    package let id: String
    package init(_ id: String) { self.id = id }
}

/// One page request. `limit` and `maxBytes` are capped at the limits; a page always holds at least one entry, so paging advances.
package struct HydrangeaNodeViewPage: Sendable, Equatable {
    package var limit: Int?        // sessions per page; nil is 200
    package var maxBytes: Int?     // nil is 256 KiB
    package var token: String?     // `nextPage` of the previous answer; opaque
    package init(limit: Int? = nil, maxBytes: Int? = nil, token: String? = nil) {
        self.limit = limit
        self.maxBytes = maxBytes
        self.token = token
    }
}

package struct HydrangeaNodeViewHost: Sendable, Equatable {
    package let deviceID: String
    package let label: String
    package let kind: PeerKind
    package let connected: Bool
    package let transport: SyncTransportHint?
    /// The scope the host granted this node (`MeshPeer.grantedScope`).
    package let grantedScope: DeviceScope?
    package let dialFailure: PeerDialFailure?
    /// False until the host's session list arrived on the current connection; sessions are served only after it.
    package let sessionListReceived: Bool
    /// The host serves transcript fetches (`canSyncTranscripts`); false answers `unsupported`, not `hostNotConnected`.
    package let servesTranscripts: Bool

    package init(
        deviceID: String, label: String, kind: PeerKind, connected: Bool, transport: SyncTransportHint?,
        grantedScope: DeviceScope?, dialFailure: PeerDialFailure?, sessionListReceived: Bool, servesTranscripts: Bool
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.transport = transport
        self.grantedScope = grantedScope
        self.dialFailure = dialFailure
        self.sessionListReceived = sessionListReceived
        self.servesTranscripts = servesTranscripts
    }

    init(_ peer: MeshPeer) {
        self.init(
            deviceID: peer.deviceID,
            label: peer.label,
            kind: peer.kind,
            connected: peer.connected,
            transport: peer.transport,
            grantedScope: peer.grantedScope,
            dialFailure: peer.dialFailure,
            sessionListReceived: peer.connected && peer.sessionListReceived,
            servesTranscripts: peer.canSyncTranscripts)
    }
}

package struct HydrangeaNodeViewHostSessions: Sendable, Equatable {
    package let host: HydrangeaNodeViewHost
    /// The host's dashboard projects in scope (a guest receives its granted ones only); empty until `dashboardReceived`.
    package let projects: [WireProject]
    package let sessions: [WireSessionSummary]

    package init(host: HydrangeaNodeViewHost, projects: [WireProject], sessions: [WireSessionSummary]) {
        self.host = host
        self.projects = projects
        self.sessions = sessions
    }
}

package struct HydrangeaNodeViewSessions: Sendable, Equatable {
    package let cursor: HydrangeaNodeViewCursor
    package let hosts: [HydrangeaNodeViewHostSessions]
    /// Set when the answer stopped at `limit` or `maxBytes`; pass it as the next `page.token`.
    package let nextPage: String?
    package let truncated: Bool

    package init(
        cursor: HydrangeaNodeViewCursor, hosts: [HydrangeaNodeViewHostSessions], nextPage: String?, truncated: Bool
    ) {
        self.cursor = cursor
        self.hosts = hosts
        self.nextPage = nextPage
        self.truncated = truncated
    }
}

package enum HydrangeaNodeViewEnd: String, Sendable, Equatable {
    case disconnected   // the host's connection closed (revocation, revision, network)
    case refused        // the host's current list no longer holds the session (no longer visible to this node)
    case reverted       // the owner reverted the session; read again from `after: nil`
}

package struct HydrangeaNodeViewTranscriptPage: Sendable, Equatable {
    package let hostID: String
    package let sessionID: SessionID
    /// Oldest first, each with its `seq`.
    package let events: [AgentEvent]
    /// The `seq` to pass as the next `after`.
    package let next: UInt64
    /// Events between `after` and the first one returned could not be read (the host's transcript no longer holds them).
    package let missed: Bool
    /// nil while the session is followed live.
    package let ended: HydrangeaNodeViewEnd?

    package init(
        hostID: String, sessionID: SessionID, events: [AgentEvent], next: UInt64, missed: Bool,
        ended: HydrangeaNodeViewEnd?
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.events = events
        self.next = next
        self.missed = missed
        self.ended = ended
    }
}

package enum HydrangeaNodeViewError: Error, Sendable, Equatable {
    case hostNotConnected(String)
    /// Outside the caller's scope, not in the host's current list, unknown, or refused by the host: one answer, so existence is
    /// not disclosed.
    case outOfScope
    /// The host's build does not serve it (no `canSyncTranscripts`).
    case unsupported(String)
    /// `maxFollows` or `maxFollowsPerHolder` reached.
    case busy
    case timedOut
}

/// What one host contributes to the view under one scope (and an optional project), read from one snapshot.
struct HydrangeaNodeViewServedHost {
    let peer: MeshPeer
    let host: HydrangeaNodeViewHost
    let projects: [WireProject]
    /// Sorted by session ID, one per ID.
    let sessions: [WireSessionSummary]

    /// The hold-over rule (plan §7.2.2 table A): sessions only with `connected && sessionListReceived`, and anything
    /// read from the dashboard only when `dashboardReceived` is also true. With `projectKeys` set, a session is kept
    /// only when its project is a kept dashboard project, so no session is served for such a scope before the
    /// dashboard of the current connection has arrived (fail closed).
    init(_ peer: MeshPeer, scope: HydrangeaNodeViewScope, project: String?) {
        let listed = peer.connected && peer.sessionListReceived
        let dashboardHeld = listed && peer.dashboardReceived
        var projects = dashboardHeld ? (peer.dashboard?.projects ?? []) : []
        projects = projects.filter { scope.admits(project: $0) }
        var sessions = listed ? peer.sessions : []
        if scope.projectKeys != nil {
            let kept = Set(projects.map(\.id.rawValue))
            sessions = sessions.filter { kept.contains($0.projectID) }
        }
        if let project {
            let matching = Set(
                projects.filter { $0.repoKey == project || $0.id.rawValue == project }.map(\.id.rawValue))
            projects = projects.filter { matching.contains($0.id.rawValue) }
            sessions = sessions.filter { $0.projectID == project || matching.contains($0.projectID) }
        }
        var seen: Set<String> = []
        sessions = sessions
            .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
            .filter { seen.insert($0.sessionID.rawValue).inserted }
        self.peer = peer
        self.host = HydrangeaNodeViewHost(peer)
        self.projects = projects
        self.sessions = sessions
    }

    func session(_ id: SessionID) -> WireSessionSummary? {
        sessions.first { $0.sessionID == id }
    }
}

package actor HydrangeaNodeView {
    let node: HydrangeaNode
    let limits: HydrangeaNodeViewLimits
    /// Random per instance; see `HydrangeaNodeViewCursor`.
    let epoch: UInt64
    let log: @Sendable (String) -> Void
    /// Bumped by the view itself (`stop()`), so a caller parked on the node's feed also wakes when the view stops.
    nonisolated let wake = HydrangeaNodeViewChangeFeed()
    let clock = ContinuousClock()
    let encoder = JSONEncoder()
    var stopped = false

    /// One follow per (host, session) (`HydrangeaNodeViewFollows.swift`).
    var follows: [HydrangeaNodeViewFollowKey: HydrangeaNodeViewFollow] = [:]
    /// The task that ends follows from the host's list and the snapshot, closes idle follows, and writes the
    /// per-connection lines (V3, V4). Started on first use, ended by `stop()`.
    var watcher: Task<Void, Never>?
    /// Per-host bookkeeping for V3 and V4, keyed by device ID.
    var connectionMarks: [String: HydrangeaNodeViewConnectionMarks] = [:]
    /// When each V5 line was last written (at most once a minute each).
    var busyLogged: [String: ContinuousClock.Instant] = [:]

    /// Per holder with a `transcript` call in progress: the feed `releaseHolder` bumps, and how many calls use it.
    var holderCalls: [HydrangeaNodeViewHolder: HydrangeaNodeViewHolderCalls] = [:]
    /// Calls waiting for an ending follow's close before they open a new one (a test reads it).
    var waitingForClose = 0
    /// Readers that joined a gap fill another reader had in flight (a test reads it).
    var gapFillJoins = 0
    /// Each parked `sessions` call and the feed value it waits past (a test reads it).
    var sessionWaitMarks: [UUID: UInt64] = [:]
    /// The last `sessions` answers, newest last, at most `HydrangeaNodeViewLimits.rememberedAnswers`.
    var rememberedAnswers: [HydrangeaNodeViewRememberedAnswer] = []
    /// Fetched diffs by (host, session), at most `HydrangeaNodeViewLimits.diffCacheEntries`.
    var diffCache: [HydrangeaNodeViewFollowKey: HydrangeaNodeViewCachedDiff] = [:]
    /// The one diff request in flight per (host, session), shared by every caller that needs it.
    var diffInFlight: [HydrangeaNodeViewFollowKey: (id: UUID, task: Task<PeerDiffResult, Never>)] = [:]
    /// Per host, bumped every time the view sees it not connected, without its list on the current connection, or gone
    /// from the snapshot; a cached diff is served only under the mark it was fetched under.
    var hostConnectionMarks: [String: UInt64] = [:]

    package init(node: HydrangeaNode, limits: HydrangeaNodeViewLimits = .standard) {
        self.node = node
        self.limits = limits
        self.epoch = UInt64.random(in: 1...UInt64.max)
        self.log = node.viewLogSink()
    }

    // MARK: hosts

    /// Cut at `maxBytes` (capped at `limits.maxPageBytes`) with `truncated` set; narrow by `scope.hosts` to read the rest.
    package func hosts(
        scope: HydrangeaNodeViewScope, maxBytes: Int?
    ) async -> (cursor: HydrangeaNodeViewCursor, hosts: [HydrangeaNodeViewHost], truncated: Bool) {
        ensureWatcher()
        let (cursor, snapshot) = await currentState()
        let hosts = (snapshot?.peers ?? []).filter { scope.admits(host: $0.deviceID) }.map(HydrangeaNodeViewHost.init)
        let budget = HydrangeaNodeViewPaging.clamp(
            maxBytes, fallback: HydrangeaNodeViewLimits.defaultPageBytes, cap: limits.maxPageBytes)
        let cut = HydrangeaNodeViewPaging.cut(
            hosts, limit: hosts.count, maxBytes: budget, hardCap: limits.maxPageBytes,
            size: { HydrangeaNodeViewPaging.size(of: HydrangeaNodeViewPaging.HostSizing($0), encoder: encoder) })
        return (cursor, cut.taken, cut.truncated)
    }

    // MARK: sessions

    /// `project` matches a project's `repoKey` or its host-local `id`. With `after` and `wait`, parks until the view changed
    /// past `after` or `wait` (capped at `limits.maxWait`) passed. Sorted by host device ID, then session ID; a page token
    /// continues after the last (host, session) returned, in the current view.
    ///
    /// The wait ends early only for a change in what this caller would be served (V8): the node's feed bumps on every
    /// peer snapshot and runner card change, and a wake that leaves this caller's served hosts, projects and sessions
    /// unchanged parks again until the same deadline. A real change is answered at the wake that shows it, with no delay.
    package func sessions(
        scope: HydrangeaNodeViewScope, project: String?, after: HydrangeaNodeViewCursor?, wait: Duration?,
        page: HydrangeaNodeViewPage
    ) async -> HydrangeaNodeViewSessions {
        ensureWatcher()
        var (cursor, snapshot) = await currentState()
        var served = serve(snapshot, scope: scope, project: project)
        // Only a cursor this instance issued parks: the current one, or an older one of the same generation whose
        // remembered answer equals what would be served now. Any other (another epoch, another generation, a sequence
        // this feed never reached, an answer no longer remembered) is answered at once with the current state.
        if let after, let wait, wait > .zero, !stopped,
           parks(after, current: cursor, scope: scope, project: project, served: served) {
            let seen = Self.content(served)
            let deadline = clock.now.advanced(by: min(wait, limits.maxWait))
            let waitID = UUID()
            defer { sessionWaitMarks[waitID] = nil }
            var mark = cursor
            while !stopped {
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                sessionWaitMarks[waitID] = mark.sequence
                await waitForViewChange(after: mark.sequence, timeout: remaining)
                guard !stopped else { break }
                (cursor, snapshot) = await currentState()
                served = serve(snapshot, scope: scope, project: project)
                // Nothing new (the wait ran out), or a new client generation: answer. Otherwise answer only when what
                // this caller is served changed; else park again past the new mark.
                if cursor.sequence == mark.sequence || cursor.generation != mark.generation { break }
                if Self.content(served) != seen { break }
                mark = cursor
            }
        }
        noteServed(served)
        remember(cursor, scope: scope, project: project, content: Self.content(served))
        let paged = HydrangeaNodeViewPaging.pageSessions(
            served,
            token: page.token,
            limit: HydrangeaNodeViewPaging.clamp(
                page.limit, fallback: HydrangeaNodeViewLimits.defaultPageSessions, cap: limits.maxPageSessions),
            maxBytes: HydrangeaNodeViewPaging.clamp(
                page.maxBytes, fallback: HydrangeaNodeViewLimits.defaultPageBytes, cap: limits.maxPageBytes),
            hardCap: limits.maxPageBytes,
            encoder: encoder)
        return HydrangeaNodeViewSessions(
            cursor: cursor, hosts: paged.hosts, nextPage: paged.nextPage, truncated: paged.truncated)
    }

    // MARK: session

    package func session(
        _ id: SessionID, on hostID: String, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> WireSessionSummary {
        ensureWatcher()
        let served = try await listedSession(id, on: hostID, scope: scope)
        guard let summary = served.session(id) else { throw .outOfScope }
        return summary
    }

    // MARK: diff

    /// The host's diff, cut to `maxBytes` (capped at `limits.maxPageBytes`) as a whole: the file list and then the patch
    /// are cut with `truncated` set, `stat` is kept whole (`HydrangeaNodeViewPaging.cutDiff`).
    ///
    /// One diff request per (host, session) is in flight at a time, shared by every caller that needs it, and a fetched
    /// diff is served again for `HydrangeaNodeViewLimits.diffCacheLifetime`. The cache is consulted only after this
    /// caller's scope and the host's list passed the pre-check, so it never widens what a caller sees; an entry is served
    /// only under the client generation, the host connection mark and the session summary it was fetched under.
    package func diff(
        _ id: SessionID, on hostID: String, maxBytes: Int?, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> WireSessionDiff {
        ensureWatcher()
        if stopped { throw .hostNotConnected(hostID) }
        // The session must be in the host's list on the current connection, under this scope, before anything is sent
        // and before the cache is read.
        let (listed, generation) = try await listedSessionAndGeneration(id, on: hostID, scope: scope)
        let summary = listed.session(id)
        let key = HydrangeaNodeViewFollowKey(hostID: hostID, sessionID: id)
        let tag = "\(id.rawValue.prefix(8)) on \(hostID.prefix(8))"
        let budget = HydrangeaNodeViewPaging.clamp(
            maxBytes, fallback: HydrangeaNodeViewLimits.defaultPageBytes, cap: limits.maxPageBytes)
        let connectionMark = hostConnectionMarks[hostID, default: 0]
        if let entry = diffCache[key] {
            if entry.fetchedAt.duration(to: clock.now) < HydrangeaNodeViewLimits.diffCacheLifetime,
               entry.generationID == generation, entry.connectionMark == connectionMark, entry.summary == summary {
                let cut = HydrangeaNodeViewPaging.cutDiff(entry.diff, maxBytes: budget, encoder: encoder)
                log("view: diff for \(tag): \(cut.files.count) file(s), \(cut.patch.utf8.count) B patch (cached)"
                    + (cut.truncated ? ", truncated" : ""))
                return cut
            }
            diffCache[key] = nil
        }
        hostConnectionMarks[hostID] = connectionMark
        let result = await sharedDiffFetch(key)
        switch result {
        case .diff(let diff):
            // Scope and the host's list are read again after the wait: a session that left either while the diff was
            // in flight is not served.
            let (again, generationAfter) = try await listedSessionAndGeneration(id, on: hostID, scope: scope)
            guard diff.sessionID == id else {
                log("view: diff for \(tag) unavailable: refused")
                throw .outOfScope
            }
            // Kept cut to the largest answer any caller may get; each caller's cut of it equals the cut of the original.
            let kept = HydrangeaNodeViewPaging.cutDiff(diff, maxBytes: limits.maxPageBytes, encoder: encoder)
            if generationAfter == generation, hostConnectionMarks[hostID, default: 0] == connectionMark,
               let summaryNow = again.session(id), summaryNow == summary {
                storeDiff(kept, key: key, summary: summaryNow, generationID: generation, connectionMark: connectionMark)
            }
            let cut = HydrangeaNodeViewPaging.cutDiff(kept, maxBytes: budget, encoder: encoder)
            log("view: diff for \(tag): \(cut.files.count) file(s), \(cut.patch.utf8.count) B patch"
                + (cut.truncated ? ", truncated" : ""))
            return cut
        case .refused:
            log("view: diff for \(tag) unavailable: refused")
            throw .outOfScope
        case .notConnected:
            log("view: diff for \(tag) unavailable: not connected")
            throw .hostNotConnected(hostID)
        case .timedOut:
            log("view: diff for \(tag) unavailable: timed out")
            throw .timedOut
        }
    }

    // MARK: presence

    /// Runner cards by host ID (cards are shown whole, decision 3; only `scope.hosts` narrows), cut at `maxBytes` as `hosts`.
    package func presence(
        scope: HydrangeaNodeViewScope, maxBytes: Int?
    ) async -> (cards: [String: RunnerPresence], truncated: Bool) {
        ensureWatcher()
        let cards = await node.viewRunnerPresences()
            .filter { scope.admits(host: $0.key) }
            .sorted { $0.key < $1.key }
        let budget = HydrangeaNodeViewPaging.clamp(
            maxBytes, fallback: HydrangeaNodeViewLimits.defaultPageBytes, cap: limits.maxPageBytes)
        let cut = HydrangeaNodeViewPaging.cut(
            cards, limit: cards.count, maxBytes: budget, hardCap: limits.maxPageBytes,
            size: { HydrangeaNodeViewPaging.size(of: $0.value, encoder: encoder) })
        var answer: [String: RunnerPresence] = [:]
        for (hostID, card) in cut.taken { answer[hostID] = card }
        return (answer, cut.truncated)
    }

    // MARK: stop

    /// Ends every follow and wakes every parked caller.
    package func stop() async {
        guard !stopped else { return }
        stopped = true
        watcher?.cancel()
        watcher = nil
        for key in Array(follows.keys) {
            await endFollow(key, .stopped)
        }
        wake.bump()
    }

    // MARK: shared reads

    /// The cursor for the state about to be read, then the snapshot. The feed is read first, so a change landing between
    /// the two reads leaves the cursor older than the snapshot (the next wait returns at once) and never newer.
    func currentState() async -> (HydrangeaNodeViewCursor, HydrangeaPeerSnapshot?) {
        let sequence = node.viewChanges.current
        let snapshot = await node.viewPeerSnapshot()
        observeConnections(snapshot)
        let cursor = HydrangeaNodeViewCursor(
            epoch: epoch, generation: snapshot?.generationID ?? 0, sequence: sequence)
        return (cursor, snapshot)
    }

    /// What every host in `scope` contributes to the view, read from one snapshot.
    func serve(
        _ snapshot: HydrangeaPeerSnapshot?, scope: HydrangeaNodeViewScope, project: String?
    ) -> [HydrangeaNodeViewServedHost] {
        (snapshot?.peers ?? [])
            .filter { scope.admits(host: $0.deviceID) }
            .map { HydrangeaNodeViewServedHost($0, scope: scope, project: project) }
    }

    /// The part of `served` a `sessions` page is made from (a page is a function of it, the token and the caps).
    static func content(_ served: [HydrangeaNodeViewServedHost]) -> [HydrangeaNodeViewHostSessions] {
        served.map { HydrangeaNodeViewHostSessions(host: $0.host, projects: $0.projects, sessions: $0.sessions) }
    }

    /// Whether a `sessions` call with cursor `after` parks (V8): the current cursor does; so does an older cursor of
    /// this epoch and generation whose remembered answer for the same scope and project is what would be served now.
    func parks(
        _ after: HydrangeaNodeViewCursor, current: HydrangeaNodeViewCursor, scope: HydrangeaNodeViewScope,
        project: String?, served: [HydrangeaNodeViewServedHost]
    ) -> Bool {
        if after == current { return true }
        guard after.epoch == epoch, after.generation == current.generation, after.sequence < current.sequence,
              let remembered = rememberedAnswers.last(where: {
                  $0.cursor == after && $0.scope == scope && $0.project == project
              })
        else { return false }
        return remembered.content == Self.content(served)
    }

    func remember(
        _ cursor: HydrangeaNodeViewCursor, scope: HydrangeaNodeViewScope, project: String?,
        content: [HydrangeaNodeViewHostSessions]
    ) {
        rememberedAnswers.removeAll { $0.cursor == cursor && $0.scope == scope && $0.project == project }
        rememberedAnswers.append(
            HydrangeaNodeViewRememberedAnswer(cursor: cursor, scope: scope, project: project, content: content))
        let excess = rememberedAnswers.count - HydrangeaNodeViewLimits.rememberedAnswers
        if excess > 0 { rememberedAnswers.removeFirst(excess) }
    }

    /// Bumps the connection mark of every host the snapshot shows not connected, without its list on the current
    /// connection, or not at all, and drops every cached diff that may no longer be served: its host not live, its
    /// session gone from the host's list, its client generation or its host's connection mark changed.
    func observeConnections(_ snapshot: HydrangeaPeerSnapshot?) {
        var live: [String: MeshPeer] = [:]
        for peer in snapshot?.peers ?? [] {
            if peer.connected && peer.sessionListReceived {
                if live[peer.deviceID] == nil { live[peer.deviceID] = peer }
            } else {
                hostConnectionMarks[peer.deviceID, default: 0] &+= 1
            }
        }
        for deviceID in Array(hostConnectionMarks.keys)
        where !(snapshot?.peers ?? []).contains(where: { $0.deviceID == deviceID }) {
            hostConnectionMarks[deviceID, default: 0] &+= 1
        }
        guard !diffCache.isEmpty else { return }
        let generation = snapshot?.generationID
        diffCache = diffCache.filter { key, entry in
            guard let peer = live[key.hostID] else { return false }
            return entry.generationID == generation
                && entry.connectionMark == hostConnectionMarks[key.hostID, default: 0]
                && peer.sessions.contains(where: { $0.sessionID == key.sessionID })
        }
    }

    /// The pre-check `session`, `transcript` and `diff` share (plan §7.2.5): the host must be in scope, connected, its
    /// list received on the current connection, and the session in that list under the caller's scope. Nothing is sent
    /// to the host before this passes. A host out of scope, unknown, or not holding the session answers `outOfScope`.
    func listedSession(
        _ id: SessionID, on hostID: String, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> HydrangeaNodeViewServedHost {
        try await listedSessionAndGeneration(id, on: hostID, scope: scope).served
    }

    /// `listedSession`, with the client generation of the snapshot it read.
    func listedSessionAndGeneration(
        _ id: SessionID, on hostID: String, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> (served: HydrangeaNodeViewServedHost, generationID: UInt64?) {
        guard scope.admits(host: hostID) else { throw .outOfScope }
        let snapshot = await node.viewPeerSnapshot()
        observeConnections(snapshot)
        guard let peer = snapshot?.peers.first(where: { $0.deviceID == hostID }) else { throw .outOfScope }
        guard peer.connected else { throw .hostNotConnected(hostID) }
        let served = HydrangeaNodeViewServedHost(peer, scope: scope, project: nil)
        guard served.session(id) != nil else { throw .outOfScope }
        return (served, snapshot?.generationID)
    }

    /// The diff request in flight for `key`, or a new one; every caller that needs the diff meanwhile waits on it.
    func sharedDiffFetch(_ key: HydrangeaNodeViewFollowKey) async -> PeerDiffResult {
        if let inFlight = diffInFlight[key] { return await inFlight.task.value }
        let node = self.node
        let timeout = limits.diffTimeout
        let id = UUID()
        let task = Task.detached { await node.viewFetchDiff(key.sessionID, on: key.hostID, timeout: timeout) }
        diffInFlight[key] = (id, task)
        let result = await task.value
        if diffInFlight[key]?.id == id { diffInFlight[key] = nil }
        return result
    }

    func storeDiff(
        _ diff: WireSessionDiff, key: HydrangeaNodeViewFollowKey, summary: WireSessionSummary, generationID: UInt64?,
        connectionMark: UInt64
    ) {
        let now = clock.now
        diffCache = diffCache.filter { $0.value.fetchedAt.duration(to: now) < HydrangeaNodeViewLimits.diffCacheLifetime }
        while diffCache.count >= HydrangeaNodeViewLimits.diffCacheEntries,
              let oldest = diffCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            diffCache[oldest] = nil
        }
        diffCache[key] = HydrangeaNodeViewCachedDiff(
            diff: diff, summary: summary, generationID: generationID, connectionMark: connectionMark, fetchedAt: now)
    }

    /// Parks until the node's feed passes `after`, the view stops, or `timeout` passes.
    func waitForViewChange(after: UInt64, timeout: Duration) async {
        let feed = node.viewChanges
        let wake = self.wake
        let wakeAfter = wake.current
        // `stop()` sets `stopped` before it bumps `wake`: re-checked after the capture, a stop is either seen here or
        // bumps past `wakeAfter`, whatever suspension came between the caller's own check and this capture.
        if stopped { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await feed.wait(after: after, timeout: timeout) }
            group.addTask { _ = await wake.wait(after: wakeAfter, timeout: timeout) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// V4: once per connection, a host whose list (or dashboard) has not arrived yet is named when it is first served
    /// without sessions (or projects).
    func noteServed(_ served: [HydrangeaNodeViewServedHost]) {
        for entry in served where entry.peer.connected {
            var marks = connectionMarks[entry.peer.deviceID] ?? HydrangeaNodeViewConnectionMarks()
            let short = entry.peer.deviceID.prefix(8)
            if !entry.peer.sessionListReceived, !marks.loggedNoList {
                marks.loggedNoList = true
                log("view: \(short) session list not yet received on this connection: serving no sessions for it")
            }
            if !(entry.peer.sessionListReceived && entry.peer.dashboardReceived), !marks.loggedNoDashboard {
                marks.loggedNoDashboard = true
                log("view: \(short) dashboard not yet received on this connection: serving no projects for it")
            }
            connectionMarks[entry.peer.deviceID] = marks
        }
    }

    /// V5, at most once a minute per line.
    func logBusy(_ key: String, _ line: @autoclosure () -> String) {
        let now = clock.now
        if let last = busyLogged[key], last.duration(to: now) < .seconds(60) { return }
        busyLogged[key] = now
        log(line())
    }

    // MARK: observation for tests (internal; nothing here changes state)

    /// Readers parked on the live follow of (host, session) right now, priming waits included.
    func parkedReaderCount(_ id: SessionID, on hostID: String) -> Int {
        guard let follow = follows[HydrangeaNodeViewFollowKey(hostID: hostID, sessionID: id)], follow.ended == nil
        else { return 0 }
        return follow.parked.values.reduce(0, +)
    }

    /// The feed values parked `sessions` calls wait past.
    func parkedSessionMarks() -> [UInt64] {
        Array(sessionWaitMarks.values)
    }

    /// How many live follows count toward `holder`'s share of `maxFollowsPerHolder`.
    func countedFollows(of holder: HydrangeaNodeViewHolder) -> Int {
        follows.values.filter { $0.ended == nil && $0.counts(holder) }.count
    }
}

/// The `transcript` calls in progress for one holder, and the feed `releaseHolder` bumps to end their parked reads.
struct HydrangeaNodeViewHolderCalls {
    let released = HydrangeaNodeViewChangeFeed()
    var calls = 0
}

/// One `sessions` answer as served, for V8.
struct HydrangeaNodeViewRememberedAnswer {
    let cursor: HydrangeaNodeViewCursor
    let scope: HydrangeaNodeViewScope
    let project: String?
    let content: [HydrangeaNodeViewHostSessions]
}

/// One fetched diff and what it was fetched under, for V6.
struct HydrangeaNodeViewCachedDiff {
    /// Cut to `maxPageBytes`.
    let diff: WireSessionDiff
    let summary: WireSessionSummary
    let generationID: UInt64?
    let connectionMark: UInt64
    let fetchedAt: ContinuousClock.Instant
}

/// What the view remembers about one host's current connection, for V3 and V4.
struct HydrangeaNodeViewConnectionMarks {
    /// The host was last seen connected.
    var connected = false
    /// How many sessions the host had in its list on this connection (V3 names it on a disconnect).
    var sessions = 0
    var loggedNoList = false
    var loggedNoDashboard = false
}
