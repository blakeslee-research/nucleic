import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Observation

// MARK: - The sidebar's presentation of the published projection
//
// `AppStore.projection` is one observable value: every accepted fold replaces it, so everything
// that reads any part of it — the sidebar tree, the Recents block, the detail view's parent and
// Control lookups — was invalidated together, whether or not the fold had changed anything they
// draw. A streaming turn changes `lastSeq` and `updatedAt` on every event, and neither is drawn by
// a sidebar row, so the sidebar re-evaluated, re-sorted, re-filtered and re-diffed its whole List
// for output identical to what was already on screen.
//
// The sidebar now reads `AppStore.sidebarPresentation` instead: a `Sendable`, `Equatable` value
// holding exactly what the Sessions tab draws, selects on or acts on — the per-project active and
// archived pools already filtered and in order, the Recents block, the blocked-peer rows — derived
// at publication and assigned only when it differs from the one already published. The canonical
// `projection`, the wire summaries and the fold cadence are untouched; this is a second,
// narrower view of the same fold output.
//
// The rule that keeps it honest is per row, see `SidebarSessionPresentation`: **a field that
// changes per transcript event is not in the snapshot.** `lastSeq`, `updatedAt` (as a value — its
// *effect* on order is in the snapshot, because order is), token counts, queued messages and the
// transcript itself never appear, so an event that only appends prose leaves the snapshot, and so
// every view reading it, exactly where it was.

/// One chat row as the sidebar draws and acts on it: the origin-qualified identity, every field
/// the row renders or the project fold selects on, and the two source values the existing row
/// view and store verbs still consume.
///
/// **Equality is the contract**, and it is written out by hand rather than synthesised: the list
/// of compared fields is `comparedFields`, the two carried values are `carriedFields`, and a test
/// pins `Mirror(reflecting:)`'s stored properties to the union of the two. A new stored property
/// therefore fails a test until someone decides which side it belongs on — which is the decision
/// that matters (does it change per transcript event, or does the row draw it?).
public struct SidebarSessionPresentation: Sendable, Equatable, Identifiable {
    // MARK: Compared — identity and selection

    /// Origin-qualified list identity (`SessionSummary.sidebarRowID`): a moved session's local
    /// tombstone and its live twin from the new owner share a raw `SessionID`.
    public internal(set) var rowID: String
    public internal(set) var sessionID: SessionID
    /// `nil` for a chat on this Mac — the origin marker every id-addressed store verb keys on.
    public internal(set) var hostID: String?
    public internal(set) var projectID: ProjectID
    /// The chat's project resolved the way search and the Recents subtext resolve it.
    public internal(set) var project: ProjectSummary?

    // MARK: Compared — what the row draws

    public internal(set) var title: String
    /// Comma-joined search keywords; only the omnisearch reads them.
    public internal(set) var keywords: String?
    public internal(set) var status: SessionStatus
    public internal(set) var disposition: TurnDisposition?
    /// The status line, projected-row first (a peer's chat reads what its owner published).
    public internal(set) var statusLabel: String
    public internal(set) var favorite: Bool
    public internal(set) var archived: Bool
    public internal(set) var auto: Bool
    /// Orchestra in effect for this chat: selected *and* its project under Nucleic Control.
    public internal(set) var isOrchestraActive: Bool
    public internal(set) var diffStat: DiffStat?
    /// Non-nil ⇒ a moved-away tombstone (mesh P5); suppresses every other marker and mutation.
    public internal(set) var movedTo: MovedDestination?
    public internal(set) var arrivedFromDeviceID: String?
    public internal(set) var arrivedByResuscitation: Bool
    /// A chat running on another device folded under this Mac's section: the globe's label.
    public internal(set) var foldedHostLabel: String?
    public internal(set) var unseenCompletion: Bool
    /// Collapse protection reads it: a recently acknowledged Done chat stays visible.
    public internal(set) var completionAcknowledgedAt: Date?
    public internal(set) var needsAttention: Bool
    public internal(set) var blockingApprovalCount: Int
    public internal(set) var autoShipFailed: Bool
    public internal(set) var autoShipConflict: Bool
    public internal(set) var lastEventWasAutoship: Bool
    /// What a peer's owner published about its lock queue; `nil` ⇒ read this Mac's own queue.
    public internal(set) var waitingForAccess: Bool?
    /// Whether the projection had folded this chat. Decides which of two sources the row's marks
    /// read, so it is part of what the row draws.
    public internal(set) var hasProjectedRow: Bool

    // MARK: Carried — handed to the row view and the store verbs, never compared

    /// The bridged summary the existing row view and every id-addressed verb
    /// (`openSession`, `setSessionFavorite`, `transferSession`, …) still take. Only fields listed
    /// above are read from it, so a copy that is stale in the fields *not* listed — `updatedAt`,
    /// `effort`, token-ish counts — is never observable.
    public internal(set) var summary: SessionSummary
    /// The projected row behind `summary`, when the projection had folded it.
    public internal(set) var projected: NucleicSessionRow?

    public var id: String { rowID }

    /// List-row identity for the cross-project "Recents" section. The same session also has a row
    /// under its own project in the *same* `List`; keying both by the raw `SessionID` is a
    /// duplicate-ID bug (SwiftUI merges/reuses the rows). The "recents-" prefix keeps the Recents
    /// row distinct so its project-name subtext stays put and never leaks onto the in-project row.
    public var recentsRowID: String { "recents-\(sessionID.rawValue)" }

    /// Every stored property `==` compares. Keep in step with `==` and the tests.
    public static let comparedFields: [String] = [
        "rowID", "sessionID", "hostID", "projectID", "project", "title", "keywords", "status",
        "disposition", "statusLabel", "favorite", "archived", "auto", "isOrchestraActive",
        "diffStat", "movedTo", "arrivedFromDeviceID", "arrivedByResuscitation", "foldedHostLabel",
        "unseenCompletion", "completionAcknowledgedAt", "needsAttention", "blockingApprovalCount",
        "autoShipFailed", "autoShipConflict", "lastEventWasAutoship", "waitingForAccess",
        "hasProjectedRow",
    ]

    /// The stored properties `==` deliberately does not compare.
    public static let carriedFields: [String] = ["summary", "projected"]

    public init(
        summary: SessionSummary,
        projected: NucleicSessionRow?,
        project: ProjectSummary?,
        arrivedByResuscitation: Bool
    ) {
        rowID = summary.sidebarRowID
        sessionID = summary.id
        hostID = summary.hostID
        projectID = summary.projectID
        self.project = project
        title = summary.title
        keywords = summary.keywords
        status = summary.status
        disposition = summary.disposition
        statusLabel = projected?.statusLabel ?? summary.statusLabel
        favorite = summary.favorite
        archived = summary.archived
        auto = summary.auto
        // The raw mode lives on the projected row's explicit `orchestra` facet when there is one;
        // either way it counts only under Nucleic Control — the gate `AppStore.orchestraActive`
        // applies, which a viewer must not skip for a stray effort on an uncontrolled project.
        isOrchestraActive = (projected?.isOrchestra ?? summary.isOrchestra)
            && project?.isNucleicControlled == true
        diffStat = summary.diffStat
        movedTo = summary.movedTo
        arrivedFromDeviceID = summary.arrivedFromDeviceID
        self.arrivedByResuscitation = arrivedByResuscitation
        foldedHostLabel = summary.foldedHostLabel
        unseenCompletion = projected?.unseenCompletion ?? summary.unseenCompletion
        completionAcknowledgedAt = summary.completionAcknowledgedAt
        needsAttention = projected?.needsAttention ?? summary.needsAttention
        blockingApprovalCount = projected?.blockingApprovalCount ?? summary.blockingApprovalCount
        autoShipFailed = projected.map { $0.autoShipFailed == true } ?? summary.autoShipFailed
        autoShipConflict = projected.map { $0.autoShipConflict == true } ?? summary.autoShipConflict
        lastEventWasAutoship = projected.map { $0.lastEventWasAutoship == true }
            ?? summary.lastEventWasAutoship
        waitingForAccess = projected?.waitingForAccess
        hasProjectedRow = projected != nil
        self.summary = summary
        self.projected = projected
    }

    public static func == (lhs: SidebarSessionPresentation, rhs: SidebarSessionPresentation) -> Bool {
        guard lhs.rowID == rhs.rowID, lhs.sessionID == rhs.sessionID, lhs.hostID == rhs.hostID,
            lhs.projectID == rhs.projectID, lhs.project == rhs.project
        else { return false }
        guard lhs.title == rhs.title, lhs.keywords == rhs.keywords, lhs.status == rhs.status,
            lhs.disposition == rhs.disposition, lhs.statusLabel == rhs.statusLabel
        else { return false }
        guard lhs.favorite == rhs.favorite, lhs.archived == rhs.archived, lhs.auto == rhs.auto,
            lhs.isOrchestraActive == rhs.isOrchestraActive, lhs.diffStat == rhs.diffStat
        else { return false }
        guard lhs.movedTo == rhs.movedTo, lhs.arrivedFromDeviceID == rhs.arrivedFromDeviceID,
            lhs.arrivedByResuscitation == rhs.arrivedByResuscitation,
            lhs.foldedHostLabel == rhs.foldedHostLabel
        else { return false }
        guard lhs.unseenCompletion == rhs.unseenCompletion,
            lhs.completionAcknowledgedAt == rhs.completionAcknowledgedAt,
            lhs.needsAttention == rhs.needsAttention,
            lhs.blockingApprovalCount == rhs.blockingApprovalCount
        else { return false }
        return lhs.autoShipFailed == rhs.autoShipFailed
            && lhs.autoShipConflict == rhs.autoShipConflict
            && lhs.lastEventWasAutoship == rhs.lastEventWasAutoship
            && lhs.waitingForAccess == rhs.waitingForAccess
            && lhs.hasProjectedRow == rhs.hasProjectedRow
    }

    /// Whether the omnisearch keeps this chat: the same index `AppStore.sessionMatches` builds —
    /// title, cached keywords, project name — read from the snapshot instead of the store.
    public func matches(_ query: SearchQuery) -> Bool {
        guard !query.isEmpty else { return true }
        var hay = title
        if let keywords, !keywords.isEmpty { hay += " " + keywords }
        if let name = project?.name { hay += " " + name }
        return query.matches(hay)
    }

    /// Whether the agent is mid-turn — provisioning, running, or blocked on an approval.
    public var hasTurnInFlight: Bool { status.hasTurnInFlight }

    /// Mirrors `SessionSummary.isCompleted`.
    public var isCompleted: Bool {
        switch status {
        case .finished: return true
        case .awaitingInput: return disposition == .completed
        default: return false
        }
    }
}

/// One project's block of the Sessions tab: its header, and its chats already filtered and in the
/// order they are drawn — the active pool in `sidebarOrder` (favorites, then last user message),
/// the archived pool newest-activity first. The view assembles around this; it does not sort.
public struct SidebarProjectSection: Sendable, Equatable, Identifiable {
    public let project: ProjectSummary
    public let active: [SidebarSessionPresentation]
    public let archived: [SidebarSessionPresentation]
    /// Whether any non-archived chat in this project is mid-turn (`AppStore.isAnySessionRunning`),
    /// resolved when the snapshot is derived. Only an nvrsion project's Integrate button draws it,
    /// so it is `false` for every other project rather than a scan of `summaries` nobody reads.
    /// It lives here because the header used to ask the store from the view body, which subscribed
    /// the whole tree to `summaries` — rewritten on every transcript event.
    public let isAnySessionRunning: Bool

    public var id: String { project.rowID }
    public var rowID: String { project.rowID }

    public init(
        project: ProjectSummary, active: [SidebarSessionPresentation],
        archived: [SidebarSessionPresentation], isAnySessionRunning: Bool = false
    ) {
        self.project = project
        self.active = active
        self.archived = archived
        self.isAnySessionRunning = isAnySessionRunning
    }
}

/// What the window chrome takes from the open selection: the title, and whether the project the
/// user is working in is under Nucleic Control (the lavender accent).
///
/// `RootView` used to resolve both from `openSession?.projectID`, with `summaries` and
/// `projectSummary` behind it. `Session` carries `lastSeq`, so `openSession` is replaced on every
/// streamed turn event; `summaries` is rewritten per event too, and `projectSummary` reads the
/// whole `projection` for a project on a peer Mac. Any one of them re-ran the root view — and with
/// it the sidebar tree — for a title and a colour that had not changed. They are resolved here,
/// when the snapshot is derived (the selection and the project list are tracked inputs, a fold is
/// a publication), and the snapshot is assigned only when they differ.
public struct SidebarWindowContext: Sendable, Equatable {
    /// The window title: the project the open chat (or project page) belongs to, else "Nucleic".
    public let title: String
    /// Whether the project in context is a Nucleic Control project (`AppStore.contextProjectID`'s
    /// answer through `projectSummary`) — the global accent, not any one sidebar row's.
    public let contextIsControlled: Bool

    public static let `default` = SidebarWindowContext(title: "Nucleic", contextIsControlled: false)

    public init(title: String, contextIsControlled: Bool) {
        self.title = title
        self.contextIsControlled = contextIsControlled
    }
}

/// Everything the Sessions tab's List draws from the projection, as one comparable value.
public struct SidebarPresentationSnapshot: Sendable, Equatable {
    /// Every project block, in the Sessions tab's order (`AppStore.sessionsSidebarProjects`).
    public let sections: [SidebarProjectSection]
    /// The "Recent" block: the most recently active chats across the mesh, already capped.
    public let recents: [SidebarSessionPresentation]
    /// The Recent header's one-line rollup ("5 recent · 1 working · 1 needs you").
    public let recentsCaption: String
    /// Paired Macs too old to serve the unified projection, named by a row each.
    public let updateRequired: [NucleicUpdateRequiredEntry]
    /// The window title and accent the open selection implies (see ``SidebarWindowContext``).
    public let windowContext: SidebarWindowContext

    public static let empty = SidebarPresentationSnapshot(
        sections: [], recents: [], recentsCaption: "No recent chats", updateRequired: [])

    public init(
        sections: [SidebarProjectSection],
        recents: [SidebarSessionPresentation],
        recentsCaption: String,
        updateRequired: [NucleicUpdateRequiredEntry],
        windowContext: SidebarWindowContext = .default
    ) {
        self.sections = sections
        self.recents = recents
        self.recentsCaption = recentsCaption
        self.updateRequired = updateRequired
        self.windowContext = windowContext
    }

    /// Derive the snapshot from the fold output and the bridged pools the sidebar already read.
    ///
    /// Pure: the same arguments give the same value, and nothing here reads a store. The pools are
    /// supplied by closure because their *membership* (which peer's chat belongs under which local
    /// project, which cloud-runner rows fold in) is the store's naming state; what this adds is
    /// the per-row presentation, resolved from `projection`.
    public init(
        projects: [ProjectSummary],
        pools: (ProjectSummary) -> (active: [SessionSummary], archived: [SessionSummary]),
        recents: [SessionSummary],
        recentCount: Int,
        projection: NucleicProjection,
        localHostID: String,
        resolveProject: (ProjectID) -> ProjectSummary?,
        arrivedByResuscitation: (SessionID) -> Bool,
        isAnySessionRunning: (ProjectSummary) -> Bool = { _ in false },
        windowContext: SidebarWindowContext = .default
    ) {
        func row(_ summary: SessionSummary) -> SidebarSessionPresentation {
            SidebarSessionPresentation(
                summary: summary,
                projected: projection.sessionRow(
                    NucleicProjectionSessionKey(
                        hostID: summary.hostID ?? localHostID, sessionID: summary.id)),
                project: resolveProject(summary.projectID),
                arrivedByResuscitation: arrivedByResuscitation(summary.id))
        }
        self.init(
            sections: projects.map { project in
                let pool = pools(project)
                return SidebarProjectSection(
                    project: project, active: pool.active.map(row),
                    archived: pool.archived.map(row),
                    isAnySessionRunning: isAnySessionRunning(project))
            },
            recents: recents.map(row),
            recentsCaption: Self.recentsCaption(listed: recents, recentCount: recentCount),
            updateRequired: projection.updateRequiredEntries.filter(Self.isProvenByLiveConnection),
            windowContext: windowContext)
    }

    /// Whether an update-required entry rests on readiness evidence: metadata a live, authenticated
    /// connection delivered. The fold only emits such entries (`NucleicProjectionReadiness`'s
    /// `unknown` covers every other host); this keeps a disconnected Mac from ever drawing "Update
    /// Nucleic" should an entry for one reach the snapshot another way. Such a Mac is the status
    /// row's to explain (`SidebarMeshStatusRow`), as unreachable.
    static func isProvenByLiveConnection(_ entry: NucleicUpdateRequiredEntry) -> Bool {
        if case .connected = entry.connectivity { return true }
        return false
    }

    /// The Recent header's rollup, worded exactly as the sidebar always has: the count of chats
    /// touched in the last day (not just the listed ones), then the two states worth surfacing —
    /// how many are working and how many are waiting on the user.
    public static func recentsCaption(listed: [SessionSummary], recentCount: Int) -> String {
        guard !listed.isEmpty else { return "No recent chats" }
        let working = listed.filter { $0.status == .running || $0.status == .provisioning }.count
        let needsYou = listed.filter {
            $0.status == .awaitingApproval
                || ($0.status == .awaitingInput && $0.disposition == .awaitingInput)
                // A supervisor whose worker is blocked reads as working, but the answer has to
                // come from the user here — count it with the rest of the "needs you" rollup.
                || $0.workerAttentionCount > 0
        }.count
        var parts = ["\(recentCount) recent"]
        if working > 0 { parts.append("\(working) working") }
        if needsYou > 0 { parts.append("\(needsYou) need\(needsYou == 1 ? "s" : "") you") }
        return parts.joined(separator: " · ")
    }
}

/// Everything an `Equatable` sidebar row cell compares: the row, plus every flag the parent
/// resolves from live state that the row also draws or acts on. One value so the view's
/// `==` cannot forget one.
public struct SidebarSessionRowKey: Sendable, Equatable {
    public let row: SidebarSessionPresentation
    public let isSelected: Bool
    public let isWaitingForLock: Bool
    /// The Recents subtext; nil under a project header.
    public let projectName: String?
    public let movedToName: String?
    public let arrivedFromName: String?
    public let remoteHostName: String?

    public init(
        row: SidebarSessionPresentation, isSelected: Bool, isWaitingForLock: Bool,
        projectName: String?, movedToName: String?, arrivedFromName: String?,
        remoteHostName: String?
    ) {
        self.row = row
        self.isSelected = isSelected
        self.isWaitingForLock = isWaitingForLock
        self.projectName = projectName
        self.movedToName = movedToName
        self.arrivedFromName = arrivedFromName
        self.remoteHostName = remoteHostName
    }
}

// MARK: - Lookups for the detail view

/// The parent chat a worker's back button names. Equality is what the back button draws and
/// opens (`id`, origin, `title`); the carried summary is what `AppStore.openSession` takes.
public struct SidebarParentLink: Sendable, Equatable {
    public let summary: SessionSummary

    public init(summary: SessionSummary) { self.summary = summary }

    public static func == (lhs: SidebarParentLink, rhs: SidebarParentLink) -> Bool {
        lhs.summary.id == rhs.summary.id && lhs.summary.hostID == rhs.summary.hostID
            && lhs.summary.title == rhs.summary.title
    }
}

/// The two per-session answers `SessionDetailView` took from the whole projection — which
/// projects are under Nucleic Control, and which chat spawned a worker — as their own observable
/// value, so the detail view is invalidated by those changing and not by every fold.
public struct SidebarProjectionLookups: Sendable, Equatable {
    public let controlledProjectIDs: Set<ProjectID>
    /// Keyed by the *parent's* origin-qualified key: one worker's parent, found from the worker's
    /// own host and `spawnedBySessionID`. Only parents of workers the projection holds appear.
    public let workerParents: [NucleicProjectionSessionKey: SidebarParentLink]

    public static let empty = SidebarProjectionLookups(
        controlledProjectIDs: [], workerParents: [:])

    public init(
        controlledProjectIDs: Set<ProjectID>,
        workerParents: [NucleicProjectionSessionKey: SidebarParentLink]
    ) {
        self.controlledProjectIDs = controlledProjectIDs
        self.workerParents = workerParents
    }

    public init(
        projection: NucleicProjection, localHostID: String, controlledProjectIDs: Set<ProjectID>
    ) {
        var parents: [NucleicProjectionSessionKey: SidebarParentLink] = [:]
        for row in projection.sessionRows {
            guard let parentID = row.workerParentSessionID else { continue }
            let key = NucleicProjectionSessionKey(hostID: row.hostID, sessionID: parentID)
            guard parents[key] == nil, let parent = projection.sessionRow(key) else { continue }
            parents[key] = SidebarParentLink(
                summary: SessionSummary(row: parent, localHostID: localHostID))
        }
        self.init(controlledProjectIDs: controlledProjectIDs, workerParents: parents)
    }
}

// MARK: - Collapse protection over presentation rows

extension AppStore {
    /// `sidebarCollapsedRows` over presentation rows — the same rule, read from the snapshot: the
    /// top `limit` rows, plus every chat mid-turn, with an unseen completion, or whose Done was
    /// acknowledged inside the grace window, wherever it ranks.
    public static func sidebarCollapsedRows(
        _ list: [SidebarSessionPresentation], limit: Int, now: Date = Date()
    ) -> [SidebarSessionPresentation] {
        list.enumerated()
            .filter { item in
                guard item.offset >= limit else { return true }
                let row = item.element
                if row.hasTurnInFlight { return true }
                guard row.isCompleted else { return false }
                if row.unseenCompletion { return true }
                guard let acknowledgedAt = row.completionAcknowledgedAt else { return false }
                return now.timeIntervalSince(acknowledgedAt) < sidebarDoneAcknowledgementGrace
            }
            .map(\.element)
    }
}

// MARK: - Derivation, publication and refresh

extension AppStore {
    /// Streaming input changes (a peer's presence, a project edit) re-derive at most this often.
    static let sidebarPresentationInputInterval: Duration = .milliseconds(100)

    /// Re-derive from the store's current state. Reads the store's accessors, so call it outside
    /// any view's observation scope (or inside its own `withObservationTracking`).
    func deriveSidebarPresentation() -> (
        snapshot: SidebarPresentationSnapshot, lookups: SidebarProjectionLookups
    ) {
        let projection = self.projection
        let localHostID = projectionLocalHostID
        let ordered = sessionsSidebarProjects
        var resolved: [ProjectID: ProjectSummary?] = [:]
        func resolve(_ id: ProjectID) -> ProjectSummary? {
            if let hit = resolved[id] { return hit }
            let found = projectSummary(id)
            resolved[id] = .some(found)
            return found
        }

        let snapshot = SidebarPresentationSnapshot(
            projects: ordered,
            pools: { (self.summaries(for: $0), self.archivedSummaries(for: $0)) },
            recents: recentSummaries(),
            recentCount: recentCount(now: now()),
            projection: projection,
            localHostID: localHostID,
            resolveProject: resolve,
            arrivedByResuscitation: { self.sessionArrivedByResuscitation($0) },
            // Only an nvrsion project's Integrate button asks; scanning `summaries` for the rest
            // would be work no row reads.
            isAnySessionRunning: { $0.nvrsionActive && self.isAnySessionRunning(in: $0.id) },
            windowContext: deriveSidebarWindowContext(
                projection: projection, localHostID: localHostID, resolve: resolve))

        var candidates = Set(ordered.map(\.id))
        for project in self.projects { candidates.insert(project.id) }
        for project in projection.projects { candidates.insert(project.projectID) }
        let controlled = candidates.filter { resolve($0)?.isNucleicControlled == true }
        let lookups = SidebarProjectionLookups(
            projection: projection, localHostID: localHostID, controlledProjectIDs: controlled)
        return (snapshot, lookups)
    }

    /// The window title and accent for the current selection — `RootView.windowTitle` and
    /// `AppStore.contextProjectID` + `projectSummary`, evaluated here instead of in the view body.
    ///
    /// The open chat's project is `openSession?.projectID` first, as it always was — but only while
    /// that session *is* the open one, because this runs from a tracked-input callback and
    /// `openSession` is not itself tracked: a stale value from the chat just left must not name the
    /// window. The projection's row for the open chat (origin-qualified, so a peer's chat resolves)
    /// and `summaries` follow. Nothing here is observed: the inputs that matter to the answer — the
    /// selection, the project list, a fold — each re-derive the snapshot.
    func deriveSidebarWindowContext(
        projection: NucleicProjection, localHostID: String,
        resolve: (ProjectID) -> ProjectSummary?
    ) -> SidebarWindowContext {
        let chatProjectID: ProjectID?
        if let sessionID = openSessionID {
            let open = openSession.flatMap { session -> ProjectID? in
                session.id == sessionID ? session.projectID : nil
            }
            let projected = projection.sessionRow(NucleicProjectionSessionKey(
                hostID: openHostID ?? localHostID, sessionID: sessionID))?.projectID
            chatProjectID = open ?? projected
                ?? summaries.first(where: { $0.id == sessionID })?.projectID
        } else {
            chatProjectID = nil
        }
        // The title names whichever project is open; the accent skips the reserved ephemeral
        // project, which is not a real, taggable one (`contextProjectID`).
        let contextProjectID = openSessionID != nil ? chatProjectID : openProjectID
        let title = contextProjectID.flatMap { resolve($0)?.name } ?? "Nucleic"
        let controlled = contextProjectID.flatMap { id -> Bool? in
            id == Self.ephemeralProjectID ? nil : resolve(id)?.isNucleicControlled
        } ?? false
        return SidebarWindowContext(title: title, contextIsControlled: controlled)
    }

    /// Re-derive and publish what changed. Called from the publication path right after
    /// `projection` is assigned (so the two move in one main-actor turn) and when an input the
    /// fold does not carry changes. Each value is assigned only when it differs from the one
    /// published, so a fold that changed nothing the sidebar draws invalidates nothing.
    /// Returns whether the snapshot itself was assigned.
    @discardableResult
    func refreshSidebarPresentation() -> Bool {
        let derived = deriveSidebarPresentation()
        sidebarPresentationDerived = true
        sidebarPresentationLastRefreshAt = ContinuousClock.now
        armSidebarPresentationTracking()
        if derived.lookups != projectionLookupsStorage { projectionLookups = derived.lookups }
        guard derived.snapshot != sidebarPresentationStorage else { return false }
        sidebarPresentationAssignments += 1
        sidebarPresentation = derived.snapshot
        return true
    }

    /// First read of `sidebarPresentation` / `projectionLookups`, before any publication or input
    /// change has derived them: derive in place, untracked, so a view that reads the property in
    /// its body neither mutates observed state nor inherits the derivation's dependencies.
    func deriveInitialSidebarPresentation() {
        sidebarPresentationDerived = true
        let derived = withObservationTracking({ self.deriveSidebarPresentation() }, onChange: {})
        sidebarPresentationStorage = derived.snapshot
        projectionLookupsStorage = derived.lookups
        sidebarPresentationLastRefreshAt = ContinuousClock.now
        armSidebarPresentationTracking()
    }

    /// Watch the observable inputs of the derivation that are *not* the projection — the project
    /// list, the peer roster and presence cards, the cloud mirror, the project-order baseline —
    /// so the snapshot also follows changes that arrive between folds. The projection itself is
    /// handled synchronously by the publication path. One-shot: re-armed by the refresh it
    /// triggers, so there is never more than one live registration.
    ///
    /// `summaries` is watched only while the projection cannot answer yet (the pre-first-fold
    /// fallback derives from it); afterwards it changes on every transcript event and must not.
    func armSidebarPresentationTracking() {
        guard !sidebarPresentationTrackingArmed else { return }
        sidebarPresentationTrackingArmed = true
        withObservationTracking {
            _ = self.projects
            _ = self.meshPeers
            _ = self.hydrangeaMirrors
            _ = self.runnerPresenceByHost
            _ = self.projectDescriptorCache
            _ = self.syncHostName
            _ = self.sidebarProjectActivity
            _ = self.sidebarProjectOrder
            // The window title and accent follow the selection (`SidebarWindowContext`). These
            // change on a chat switch, never per transcript event — unlike `openSession`.
            _ = self.openSessionID
            _ = self.openHostID
            _ = self.openProjectID
            if !self.projectionAnswers { _ = self.summaries }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.sidebarPresentationInputsChanged() }
        }
    }

    private func sidebarPresentationInputsChanged() {
        sidebarPresentationTrackingArmed = false
        armSidebarPresentationTracking()
        let interval = Self.sidebarPresentationInputInterval
        let sinceLast = sidebarPresentationLastRefreshAt.map { ContinuousClock.now - $0 }
            ?? interval
        if sinceLast >= interval {
            refreshSidebarPresentation()
            return
        }
        // A trailing refresh is already waiting; it derives from the newest state when it runs.
        guard sidebarPresentationTrailingRefresh == nil else { return }
        sidebarPresentationTrailingRefresh = Task { [weak self] in
            try? await Task.sleep(for: interval - sinceLast)
            guard let self, !Task.isCancelled else { return }
            self.sidebarPresentationTrailingRefresh = nil
            self.refreshSidebarPresentation()
        }
    }

    // MARK: Reads for the detail view

    /// Whether a project is under Nucleic Control, resolved the way `projectSummary` resolves it
    /// (this Mac's list first, then the projection's mesh half). Reads `projectionLookups`, so a
    /// view calling it is invalidated by the set of controlled projects changing — not by a fold.
    public func isNucleicControlledProject(_ id: ProjectID) -> Bool {
        projectionLookups.controlledProjectIDs.contains(id)
    }

    /// The chat that spawned a worker, on the worker's own host. Nil when the projection does not
    /// hold that parent (yet).
    public func workerParentSummary(_ parent: SessionID, on hostID: String) -> SessionSummary? {
        projectionLookups.workerParents[
            NucleicProjectionSessionKey(hostID: hostID, sessionID: parent)]?.summary
    }
}

extension AppStore {
    /// The two publish counters `UIUpdateCounters` (the app's user-default-gated body counters) logs
    /// beside its body counts: folds published, and sidebar snapshot assignments. Read-only; the
    /// app layer cannot see the internal storage.
    public var uiCounterPublishState: (foldGeneration: Int, sidebarAssignments: Int) {
        (projectionFoldCount, sidebarPresentationAssignments)
    }
}
