import Foundation
import HydrangeaCore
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

    /// Origin-qualified row identity (`SessionSummary.sidebarRowID`): a moved session's local
    /// tombstone and its live twin from the new owner share a raw `SessionID`.
    public internal(set) var rowID: String
    /// What the sidebar's `List` keys this row by: `rowID` (or `recentsRowID` in the Recents block)
    /// plus a generation that changes whenever the row would otherwise have *moved*, so SwiftUI
    /// never reports a move to AppKit (see ``MoveFreeListIdentity``). Assigned when the snapshot
    /// is published (``SidebarPresentationSnapshot/assigningListIdentities(after:nextGeneration:)``);
    /// generation 0 until then.
    public internal(set) var listID: SidebarListID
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
        "rowID", "listID", "sessionID", "hostID", "projectID", "project", "title", "keywords", "status",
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
        listID = SidebarListID(key: summary.sidebarRowID, generation: 0)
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
        guard lhs.rowID == rhs.rowID, lhs.listID == rhs.listID, lhs.sessionID == rhs.sessionID,
            lhs.hostID == rhs.hostID,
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
    /// What the sidebar's `List` keys this block by — `rowID` plus a generation that changes when
    /// the block would otherwise have moved (see ``SidebarSessionPresentation/listID``).
    public internal(set) var listID: SidebarListID
    public internal(set) var active: [SidebarSessionPresentation]
    /// The archived chats, newest activity first — **only when the sidebar draws them**: this
    /// project's "Archived" group is expanded, or a search is live (`SidebarArchiveDemand`).
    /// Otherwise empty, because a row nobody draws is a `SidebarSessionPresentation` built and a
    /// value compared for nothing, and a long-lived store archives thousands. The collapsed
    /// header's number is `archivedCount`.
    public internal(set) var archived: [SidebarSessionPresentation]
    /// How many archived chats the project holds, whether or not `archived` carries their rows.
    /// Equals `archived.count` whenever the rows are built.
    public let archivedCount: Int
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
        archived: [SidebarSessionPresentation], archivedCount: Int? = nil,
        isAnySessionRunning: Bool = false
    ) {
        self.project = project
        listID = SidebarListID(key: project.rowID, generation: 0)
        self.active = active
        self.archived = archived
        self.archivedCount = archivedCount ?? archived.count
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
        self.init(
            projects: projects,
            projectPools: { project in
                let pool = pools(project)
                return SidebarProjectPool(
                    active: pool.active, archivedCount: pool.archived.count,
                    archived: pool.archived)
            },
            recents: recents, recentCount: recentCount, projection: projection,
            localHostID: localHostID, resolveProject: resolveProject,
            arrivedByResuscitation: arrivedByResuscitation,
            isAnySessionRunning: isAnySessionRunning, windowContext: windowContext)
    }

    /// The same derivation over pools that say how many archived chats a project holds and carry
    /// their rows only when the caller wants them drawn (see ``SidebarProjectSection/archived``).
    public init(
        projects: [ProjectSummary],
        projectPools pools: (ProjectSummary) -> SidebarProjectPool,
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
                    archived: pool.archived.map(row), archivedCount: pool.archivedCount,
                    isAnySessionRunning: isAnySessionRunning(project))
            },
            recents: recents.map { summary in
                // Keyed in its own namespace: the same chat also has a row under its project in
                // this List (see `recentsRowID`).
                var recent = row(summary)
                recent.listID = SidebarListID(key: recent.recentsRowID, generation: 0)
                return recent
            },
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

/// The identity the Sessions tab's `List` keys a section or row by (see ``MoveFreeListIdentity``).
public typealias SidebarListID = MoveFreeListID<String>

extension SidebarPresentationSnapshot {
    /// This snapshot with every section and row keyed so that, against `previous` — the snapshot
    /// published before it — nothing has *moved*: a section or row that changed place relative to
    /// its siblings, or that is new to its list, gets a fresh ``SidebarListID``, and SwiftUI
    /// removes and re-inserts it instead of moving it (see ``MoveFreeListIdentity`` for the AppKit
    /// crash that rules moves out).
    ///
    /// Each ordered list is assigned on its own: the sections, each section's active and archived
    /// chats, and Recents. A section that is re-keyed starts its rows afresh as well, because its
    /// rows would otherwise move with it. `nextGeneration` is the publisher's counter; one counter
    /// for every list is what makes a chat that crosses from one list to another (archiving into
    /// an expanded Archived group) arrive under an identity it has never had.
    ///
    /// A snapshot whose lists are in the same order as `previous` keeps every identity, so the
    /// publication gate (`!=` against the published snapshot) is unaffected by this pass.
    public func assigningListIdentities(
        after previous: SidebarPresentationSnapshot, nextGeneration: inout UInt64
    ) -> SidebarPresentationSnapshot {
        let sectionIDs = MoveFreeListIdentity.assign(
            sections.map(\.rowID), previous: previous.sections.map(\.listID),
            nextGeneration: &nextGeneration)
        var previousSections: [SidebarListID: SidebarProjectSection] = [:]
        for section in previous.sections where previousSections[section.listID] == nil {
            previousSections[section.listID] = section
        }
        var assignedSections: [SidebarProjectSection] = []
        assignedSections.reserveCapacity(sections.count)
        for (section, id) in zip(sections, sectionIDs) {
            var section = section
            let before = previousSections[id]
            section.listID = id
            section.active = Self.keyed(
                section.active, previous: before?.active ?? [], key: \.rowID,
                nextGeneration: &nextGeneration)
            section.archived = Self.keyed(
                section.archived, previous: before?.archived ?? [], key: \.rowID,
                nextGeneration: &nextGeneration)
            assignedSections.append(section)
        }
        let assignedRecents = Self.keyed(
            recents, previous: previous.recents, key: \.recentsRowID,
            nextGeneration: &nextGeneration)
        return SidebarPresentationSnapshot(
            sections: assignedSections,
            recents: assignedRecents,
            recentsCaption: recentsCaption,
            updateRequired: updateRequired,
            windowContext: windowContext)
    }

    /// `rows` with their ``SidebarSessionPresentation/listID`` assigned against `previous`, the
    /// same list in the published snapshot, keyed by `key`.
    private static func keyed(
        _ rows: [SidebarSessionPresentation], previous: [SidebarSessionPresentation],
        key: (SidebarSessionPresentation) -> String, nextGeneration: inout UInt64
    ) -> [SidebarSessionPresentation] {
        let ids = MoveFreeListIdentity.assign(
            rows.map(key), previous: previous.map(\.listID), nextGeneration: &nextGeneration)
        var assigned = rows
        for index in assigned.indices { assigned[index].listID = ids[index] }
        return assigned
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
    /// B9: where this Mac keeps a read-only mirror of the peer chat's worktree ("Mirrored
    /// here"), or nil. Live state from the mirror report, not part of the presentation row.
    public let mirroredHerePath: String?

    public init(
        row: SidebarSessionPresentation, isSelected: Bool, isWaitingForLock: Bool,
        projectName: String?, movedToName: String?, arrivedFromName: String?,
        remoteHostName: String?, mirroredHerePath: String? = nil
    ) {
        self.mirroredHerePath = mirroredHerePath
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

// MARK: - Project pools, grouped once

/// One project's chats as `SidebarPresentationSnapshot` consumes them: the active pool in
/// `sidebarOrder`, how many archived chats there are, and those archived chats (newest activity
/// first) **only when the caller asked for them** — otherwise `archived` is empty and the count is
/// all that is known.
public struct SidebarProjectPool: Sendable {
    public var active: [SessionSummary]
    public var archivedCount: Int
    public var archived: [SessionSummary]

    public init(active: [SessionSummary], archivedCount: Int, archived: [SessionSummary]) {
        self.active = active
        self.archivedCount = archivedCount
        self.archived = archived
    }
}

/// Which projects' archived chats the Sessions tab draws: the ones whose "Archived" group the user
/// has expanded, and every project while a search is live (a search forces the group open).
/// `RootView` reports both through `AppStore.setSidebarArchiveExpanded` / `setSidebarSearchLive`;
/// the derivation builds archived rows for exactly these and keeps only a count for the rest.
public struct SidebarArchiveDemand: Sendable, Equatable {
    public var expanded: Set<ProjectID>
    public var searching: Bool

    public init(expanded: Set<ProjectID> = [], searching: Bool = false) {
        self.expanded = expanded
        self.searching = searching
    }

    /// Keyed by `ProjectID` alone, the way the view keys its expansion (`expandedArchive`).
    public func wants(_ project: ProjectSummary) -> Bool {
        searching || expanded.contains(project.id)
    }
}

/// The folded rows grouped once, so every project's pool is a lookup instead of a scan.
///
/// Each project used to rebuild its own pool from the whole projection — twice per derive, once for
/// the active chats and once for the archived — and a local project walked **every** peer row,
/// resolving each against the project list, so a derive cost projects × rows with a `SessionSummary`
/// built for every survivor and every sort swapping those whole values. Here one pass over the rows
/// buckets them by origin and, for a peer's rows, by the local project they fold under (each
/// distinct peer project resolved once); a project's pool is then its buckets, ordered by
/// lightweight keys (a flag and a date) and bridged to `SessionSummary` only for the rows kept.
///
/// Pool membership, ordering and tie-breaks are those of `AppStore.sessionPool(of:)` +
/// `summaries(for:)` / `archivedSummaries(for:)`; `SidebarPresentationSnapshotTests` holds a copy
/// of that algorithm and compares.
struct SidebarPoolIndex {
    private struct Origin: Hashable {
        let hostID: String
        let projectID: ProjectID
    }

    private struct PeerProject: Hashable {
        let hostID: String
        let projectID: ProjectID
        let name: String
    }

    /// One chat in a project's pool, reduced to what ordering and filtering read.
    private struct Entry {
        let favorite: Bool
        /// `lastUserMessageAt ?? createdAt`, the active pool's sort key.
        let orderDate: Date
        let updatedAt: Date
        let archived: Bool
        let isWorker: Bool
        /// Index into `rows`, or `-1` for a cloud-runner summary (`cloud` indexes the caller's).
        let row: Int
        let cloud: Int
        /// The peer a row is folded in from under a local project, whose label the row carries.
        let foldedHostID: String?
    }

    /// An archived chat as the archived pool reads it: the row and the host label it folds under.
    /// Equality is the cache's validity test — everything the bridged `SessionSummary` is built from.
    struct ArchivedCandidate: Equatable {
        let row: NucleicSessionRow
        let foldedHostLabel: String?
    }

    /// The memo `AppStore.archivedSummaries(for:candidates:)` keeps per project.
    struct ArchivedCacheEntry {
        let candidates: [ArchivedCandidate]
        let summaries: [SessionSummary]
    }

    private let rows: [NucleicSessionRow]
    private let localHostID: String
    private let byOrigin: [Origin: [Int]]
    private let peerRowsByLocalProject: [ProjectID: [Int]]
    private let hostLabels: [String: String]

    /// - Parameters:
    ///   - localProject: the local project a peer's row folds under, if any
    ///     (`AppStore.localProjectID(forPeerProject:on:named:)`); asked once per distinct
    ///     (host, project, name).
    ///   - hostLabel: the label a folded row carries (`AppStore.meshHostLabel`); asked once per host.
    init(
        rows: [NucleicSessionRow], localHostID: String,
        localProject: (NucleicSessionRow) -> ProjectID?, hostLabel: (String) -> String
    ) {
        var byOrigin: [Origin: [Int]] = [:]
        var peerRows: [ProjectID: [Int]] = [:]
        var labels: [String: String] = [:]
        var resolved: [PeerProject: ProjectID?] = [:]
        for (index, row) in rows.enumerated() {
            byOrigin[Origin(hostID: row.hostID, projectID: row.projectID), default: []]
                .append(index)
            guard row.hostID != localHostID else { continue }
            let key = PeerProject(
                hostID: row.hostID, projectID: row.projectID, name: row.projectName)
            let local: ProjectID?
            if let hit = resolved[key] {
                local = hit
            } else {
                local = localProject(row)
                resolved[key] = .some(local)
            }
            guard let local else { continue }
            peerRows[local, default: []].append(index)
            if labels[row.hostID] == nil { labels[row.hostID] = hostLabel(row.hostID) }
        }
        self.rows = rows
        self.localHostID = localHostID
        self.byOrigin = byOrigin
        self.peerRowsByLocalProject = peerRows
        self.hostLabels = labels
    }

    private func entry(row index: Int, foldedFrom hostID: String? = nil) -> Entry {
        let row = rows[index]
        return Entry(
            favorite: row.favorite, orderDate: row.lastUserMessageAt ?? row.createdAt,
            updatedAt: row.updatedAt, archived: row.archived, isWorker: row.isWorker,
            row: index, cloud: -1, foldedHostID: hostID)
    }

    /// A project's whole pool in pool order, the shape `projectionSessionPoolUncached` returns: a
    /// peer's project is that host's rows; a local one is this Mac's rows followed by what folds
    /// under it — the cloud-runner summaries, then the peers' rows, one per session id with the
    /// later origin winning.
    private func entries(for project: ProjectSummary, cloud: [SessionSummary]) -> [Entry] {
        if let hostID = project.hostID {
            return (byOrigin[Origin(hostID: hostID, projectID: project.id)] ?? [])
                .map { entry(row: $0) }
        }
        var pool = (byOrigin[Origin(hostID: localHostID, projectID: project.id)] ?? [])
            .map { entry(row: $0) }
        var slot: [SessionID: Int] = [:]
        var folded: [Entry] = []
        func fold(_ entry: Entry, id: SessionID) {
            if let at = slot[id] {
                folded[at] = entry
            } else {
                slot[id] = folded.count
                folded.append(entry)
            }
        }
        for (index, summary) in cloud.enumerated() {
            fold(
                Entry(
                    favorite: summary.favorite,
                    orderDate: summary.lastUserMessageAt ?? summary.createdAt,
                    updatedAt: summary.updatedAt, archived: summary.archived,
                    isWorker: summary.isWorker, row: -1, cloud: index, foldedHostID: nil),
                id: summary.id)
        }
        for index in peerRowsByLocalProject[project.id] ?? [] {
            fold(entry(row: index, foldedFrom: rows[index].hostID), id: rows[index].sessionID)
        }
        pool.append(contentsOf: folded)
        return pool
    }

    private func summary(_ entry: Entry, cloud: [SessionSummary]) -> SessionSummary {
        guard entry.row >= 0 else { return cloud[entry.cloud] }
        var summary = SessionSummary(row: rows[entry.row], localHostID: localHostID)
        if let host = entry.foldedHostID { summary.foldedHostLabel = hostLabels[host] }
        return summary
    }

    /// A project's chats split the way the sidebar draws them. Active chats are bridged and in
    /// `sidebarOrder` (favorites pinned, then the newest user message, falling back to creation;
    /// ties keep pool order). Archived chats are only counted, and gathered as candidates when
    /// `wantsArchivedRows`; `archivedSummaries(from:localHostID:)` bridges and orders them.
    ///
    /// Workers belong to neither. A cloud-runner summary is never archived
    /// (`AppStore.foldedCloudSessions` drops those), so the archived side reads rows only.
    func pool(
        for project: ProjectSummary, cloud: [SessionSummary], wantsArchivedRows: Bool
    ) -> (active: [SessionSummary], archivedCount: Int, candidates: [ArchivedCandidate]) {
        var active: [Entry] = []
        var archivedCount = 0
        var candidates: [ArchivedCandidate] = []
        for entry in entries(for: project, cloud: cloud) where !entry.isWorker {
            if !entry.archived {
                active.append(entry)
            } else if entry.row >= 0 {
                archivedCount += 1
                if wantsArchivedRows { candidates.append(candidate(entry)) }
            }
        }
        let keys = active.map { (favorite: $0.favorite, date: $0.orderDate) }
        let order = active.indices.sorted { lhs, rhs in
            if keys[lhs].favorite != keys[rhs].favorite { return keys[lhs].favorite }
            if keys[lhs].date != keys[rhs].date { return keys[lhs].date > keys[rhs].date }
            return lhs < rhs
        }
        return (order.map { summary(active[$0], cloud: cloud) }, archivedCount, candidates)
    }

    private func candidate(_ entry: Entry) -> ArchivedCandidate {
        ArchivedCandidate(
            row: rows[entry.row], foldedHostLabel: entry.foldedHostID.flatMap { hostLabels[$0] })
    }

    /// The archived rows of a project in pool order — `pool(for:)`'s candidates without the
    /// active side, for the standalone `archivedSummaries(for:)` read.
    func archivedCandidates(for project: ProjectSummary) -> [ArchivedCandidate] {
        entries(for: project, cloud: [])
            .filter { $0.archived && !$0.isWorker && $0.row >= 0 }
            .map(candidate)
    }

    /// Bridge candidates and order them newest activity first (ties keep pool order).
    static func archivedSummaries(
        from candidates: [ArchivedCandidate], localHostID: String
    ) -> [SessionSummary] {
        let dates = candidates.map(\.row.updatedAt)
        let order = candidates.indices.sorted { lhs, rhs in
            dates[lhs] != dates[rhs] ? dates[lhs] > dates[rhs] : lhs < rhs
        }
        return order.map { index in
            var summary = SessionSummary(row: candidates[index].row, localHostID: localHostID)
            if let label = candidates[index].foldedHostLabel { summary.foldedHostLabel = label }
            return summary
        }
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

        // Pools: once the projection answers, one pass over its rows serves every project (see
        // `SidebarPoolIndex`), and archived rows are built only for the projects the view draws
        // them for. Before the first fold the pre-fold derivation still answers, project by project.
        let demand = sidebarArchiveDemand
        let index = projectionAnswers ? sidebarPoolIndex() : nil
        let snapshot = SidebarPresentationSnapshot(
            projects: ordered,
            projectPools: { project in
                if let index { return self.sidebarProjectPool(project, index: index, demand: demand) }
                let archived = self.archivedSummaries(for: project)
                return SidebarProjectPool(
                    active: self.summaries(for: project), archivedCount: archived.count,
                    archived: demand.wants(project) ? archived : [])
            },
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

    /// The projection's rows grouped for the pool reads (see `SidebarPoolIndex`).
    func sidebarPoolIndex() -> SidebarPoolIndex {
        // Memory attribution (footprint-peak line): the index groups every session row.
        let indexTask = HydrangeaActiveTasks.shared.begin("sidebar-index")
        defer { HydrangeaActiveTasks.shared.end(indexTask) }
        return SidebarPoolIndex(
            rows: projection.sessionRows, localHostID: projectionLocalHostID,
            localProject: {
                self.localProjectID(
                    forPeerProject: $0.projectID, on: $0.hostID, named: $0.projectName)
            },
            hostLabel: { self.meshHostLabel($0) })
    }

    /// One project's pool from the shared index: active chats in order, the archived count, and the
    /// archived rows — through the per-project memo — only if `demand` has them drawn.
    func sidebarProjectPool(
        _ project: ProjectSummary, index: SidebarPoolIndex, demand: SidebarArchiveDemand
    ) -> SidebarProjectPool {
        let wantsArchived = demand.wants(project)
        let cloud = project.hostID == nil ? foldedCloudSessions(originProjectID: project.id) : []
        let pool = index.pool(for: project, cloud: cloud, wantsArchivedRows: wantsArchived)
        return SidebarProjectPool(
            active: pool.active, archivedCount: pool.archivedCount,
            archived: wantsArchived
                ? archivedSummaries(for: project, candidates: pool.candidates) : [])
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
        let started = ContinuousClock.now
        // The whole refresh is timed — derive, the equality gate and the assignment — because the
        // gate walks every row the derive built and is part of what the main actor pays.
        defer { sidebarLastDeriveDuration = ContinuousClock.now - started }
        let derived = deriveSidebarPresentation()
        sidebarPresentationDerived = true
        sidebarPresentationLastRefreshAt = ContinuousClock.now
        armSidebarPresentationTracking()
        if derived.lookups != projectionLookupsStorage { projectionLookups = derived.lookups }
        // Keyed against what is on screen, so the List never sees a row move (`MoveFreeListIdentity`).
        let snapshot = derived.snapshot.assigningListIdentities(
            after: sidebarPresentationStorage, nextGeneration: &sidebarListGeneration)
        guard snapshot != sidebarPresentationStorage else { return false }
        sidebarPresentationAssignments += 1
        sidebarPresentation = snapshot
        return true
    }

    /// The view expanded or collapsed a project's "Archived" group. Archived rows are derived only
    /// for expanded projects, so this re-derives **synchronously** — from the button's own action —
    /// and the rows are in the snapshot the very render the expansion triggers.
    public func setSidebarArchiveExpanded(_ expanded: Bool, for projectID: ProjectID) {
        var demand = sidebarArchiveDemand
        if expanded { demand.expanded.insert(projectID) } else { demand.expanded.remove(projectID) }
        applySidebarArchiveDemand(demand)
    }

    /// Whether the omnisearch has a live query: a search draws every project's matching archived
    /// chats, so the archived rows are derived for all projects while it lasts.
    public func setSidebarSearchLive(_ live: Bool) {
        var demand = sidebarArchiveDemand
        demand.searching = live
        applySidebarArchiveDemand(demand)
    }

    /// The window that reported the demand is gone: drop every expansion and the search flag so the
    /// derivation stops building archived rows nobody draws (and stops holding ids of groups that
    /// no longer exist). Re-derives only when something was set.
    public func resetSidebarArchiveDemand() {
        applySidebarArchiveDemand(SidebarArchiveDemand())
    }

    private func applySidebarArchiveDemand(_ demand: SidebarArchiveDemand) {
        guard demand != sidebarArchiveDemand else { return }
        sidebarArchiveDemand = demand
        // Before the first derivation there is nothing published to correct; the first read derives
        // with this demand.
        guard sidebarPresentationDerived else { return }
        refreshSidebarPresentation()
    }

    /// First read of `sidebarPresentation` / `projectionLookups`, before any publication or input
    /// change has derived them: derive in place, untracked, so a view that reads the property in
    /// its body neither mutates observed state nor inherits the derivation's dependencies.
    func deriveInitialSidebarPresentation() {
        sidebarPresentationDerived = true
        let derived = withObservationTracking({ self.deriveSidebarPresentation() }, onChange: {})
        sidebarPresentationStorage = derived.snapshot.assigningListIdentities(
            after: .empty, nextGeneration: &sidebarListGeneration)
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
