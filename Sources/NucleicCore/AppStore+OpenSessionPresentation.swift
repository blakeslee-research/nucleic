import Foundation
import HydrangeaProtocol
import NucleicProjection
import Observation

// MARK: - The detail view's presentation of the published projection
//
// `AppStore.openProjection` reads the whole of `AppStore.projection`, and every accepted fold
// replaces that value — so every view that read the open chat's row, facets or worker tree through
// it (the detail view, the Workers / Pull Request panels, the header subtitles, the transcript's
// subagent plan cards) was invalidated together, once per fold, whether or not the fold had
// changed anything *that chat* draws. `AppStore+SidebarPresentation.swift` did this for the
// sidebar; this is the same cut for the chat on screen.
//
// Two values, both derived when a fold is published and assigned only when they differ from the
// ones already published (same main-actor turn as `projection`, same rule as the sidebar):
//
// - `AppStore.openSessionPresentation` — `OpenSessionPresentation`: what the detail view and its
//   panels draw or act on for the OPEN chat. The rule is the sidebar's, per field: **a field that
//   changes per transcript event is not in the snapshot.** `lastSeq`, `updatedAt`, token counts,
//   queued messages and the transcript never appear, so a turn that only streams prose leaves the
//   snapshot — and every view reading it — exactly where it was.
//
// - `AppStore.openSessionWorkers` — `OpenSessionWorkers`: the open chat's whole worker tree, for the
//   Workers panel alone. It is a separate value because the panel really does draw a worker row's
//   `updatedAt` ("Last activity 3s ago") and re-reads its lock trail when the row moves, so a worker
//   streaming *does* invalidate it — and must not invalidate the detail view. Equality is the tree's
//   own, which is cheap in the case that matters: the fold memo hands back the same
//   `WorkerTreeTemplate` (arrays and all) when no worker changed, and `Array ==` answers a shared
//   buffer by identity before it looks at an element.
//
// Both are keyed by the open chat's *identity as the store sees it* (`openSessionID`, `openHostID`),
// and the getters check it, so a reader never sees the previous chat's snapshot in the turn between
// `openSessionID` changing and the re-derivation that follows it.

/// What the detail view and its panels draw or act on for the open chat, as one comparable value.
///
/// **Equality is the contract**, written out by hand rather than synthesised: the compared fields
/// are `comparedFields`, and a test pins `Mirror(reflecting:)`'s stored properties to that list. A
/// new stored property therefore fails a test until someone decides whether it belongs here — the
/// decision that matters (does it change per transcript event, or does a view draw it?).
public struct OpenSessionPresentation: Sendable, Equatable {
    // MARK: Compared — which chat this is

    /// `AppStore.openSessionID` when this was derived; `nil` ⇒ nothing is open.
    public internal(set) var sessionID: SessionID?
    /// `AppStore.openHostID` when this was derived: the owner of a peer's chat, `nil` for one of
    /// this Mac's. Together with `sessionID` it is what the getter validates against.
    public internal(set) var remoteHostID: String?
    /// The chat's origin-qualified key in the projection — the one every `NucleicAppCommand` that
    /// addresses a peer's chat takes. `nil` ⇒ the projection holds no open projection for it (yet):
    /// before the first fold, or a stand-in the fold has not met.
    public internal(set) var key: NucleicProjectionSessionKey?
    public internal(set) var projectID: ProjectID?

    // MARK: Compared — the open row

    public internal(set) var title: String?
    public internal(set) var status: SessionStatus?
    public internal(set) var disposition: TurnDisposition?
    public internal(set) var pendingApprovalCount: Int = 0
    public internal(set) var pendingQuestionCount: Int?
    public internal(set) var workerApprovalCount: Int = 0
    public internal(set) var workerQuestionCount: Int?
    public internal(set) var workerAttentionCount: Int = 0
    public internal(set) var isAutoShipEnabled: Bool = false
    public internal(set) var autoShipFailed: Bool = false
    public internal(set) var autoShipConflict: Bool = false
    public internal(set) var lastEventWasAutoship: Bool = false

    // MARK: Compared — the lock queue

    /// What the owner published about its lock queue; `nil` ⇒ the owner predates the field.
    public internal(set) var waitingForAccess: Bool?
    public internal(set) var lockWait: NucleicLockWaitFacet?

    // MARK: Compared — pull request and project

    public internal(set) var pullRequest: NucleicPullRequestFacet?
    public internal(set) var pullRequestBase: String?
    /// The two fields of the chat's project the pull-request sheet reads.
    public internal(set) var projectShipBase: String?
    public internal(set) var projectNvrsionActive: Bool?

    // MARK: Compared — the owner's composer cards

    public internal(set) var contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public internal(set) var projectMisroute: NucleicProjectMisrouteFacet?
    public internal(set) var autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?

    // MARK: Compared — the worker tree, as far as the detail view draws it

    /// Workers in the open chat's lineage (the anchored tree: a worker's own tree is its root's).
    public internal(set) var workerCount: Int = 0
    public internal(set) var workerTokenRollup: NucleicWorkerTokenRollup?
    public internal(set) var currentWaveProgress: NucleicWorkerProgress?
    /// Each worker's run state — what a subagent plan card in the transcript draws per worker.
    public internal(set) var workerRunStates: [SessionID: NucleicWorkerRunState] = [:]
    /// For each presented request raised by one of the lineage's workers, that worker's title: the
    /// "From worker: …" attribution above a fanned-out permission gate or question.
    public internal(set) var workerTitleByApprovalID: [ApprovalID: String] = [:]

    // MARK: Compared — the spawning parent

    /// The chat that spawned this one, when the open chat is a worker and the projection holds the
    /// parent. The back button's destination.
    public internal(set) var workerParent: SidebarParentLink?

    /// Every stored property `==` compares. Keep in step with `==` and the tests.
    public static let comparedFields: [String] = [
        "sessionID", "remoteHostID", "key", "projectID", "title", "status", "disposition",
        "pendingApprovalCount", "pendingQuestionCount", "workerApprovalCount",
        "workerQuestionCount", "workerAttentionCount", "isAutoShipEnabled", "autoShipFailed",
        "autoShipConflict", "lastEventWasAutoship", "waitingForAccess", "lockWait", "pullRequest",
        "pullRequestBase", "projectShipBase", "projectNvrsionActive", "contextSwitchOffer",
        "projectMisroute", "autoshipPRSuggestion", "workerCount", "workerTokenRollup",
        "currentWaveProgress", "workerRunStates", "workerTitleByApprovalID", "workerParent",
    ]

    public static let empty = OpenSessionPresentation(sessionID: nil, remoteHostID: nil)

    /// A chat is open but the projection holds nothing for it: every field reads as "no row".
    public init(sessionID: SessionID?, remoteHostID: String?) {
        self.sessionID = sessionID
        self.remoteHostID = remoteHostID
    }

    /// Derive from the open chat's folded projection. Pure: the same arguments give the same
    /// value, and nothing here reads a store.
    public init(
        sessionID: SessionID?, remoteHostID: String?, open: NucleicOpenSessionProjection,
        projection: NucleicProjection, localHostID: String
    ) {
        self.init(sessionID: sessionID, remoteHostID: remoteHostID)
        let row = open.row
        key = open.key
        projectID = row.projectID
        title = row.title
        status = row.status
        disposition = row.disposition
        pendingApprovalCount = row.pendingApprovalCount
        pendingQuestionCount = row.pendingQuestionCount
        workerApprovalCount = row.workerApprovalCount
        workerQuestionCount = row.workerQuestionCount
        workerAttentionCount = row.workerAttentionCount
        isAutoShipEnabled = row.isAutoShipEnabled
        autoShipFailed = row.autoShipFailed == true
        autoShipConflict = row.autoShipConflict == true
        lastEventWasAutoship = row.lastEventWasAutoship == true
        waitingForAccess = row.waitingForAccess
        lockWait = row.facet?.lockWait
        pullRequest = row.facet?.pullRequest
        pullRequestBase = row.facet?.pullRequestBase
        projectShipBase = open.project?.shipBase
        projectNvrsionActive = open.project?.nvrsionActive
        contextSwitchOffer = open.contextSwitchOffer
        projectMisroute = open.projectMisroute
        autoshipPRSuggestion = open.autoshipPRSuggestion

        let tree = open.workerTree
        workerCount = tree.workers.count
        workerTokenRollup = tree.tokenRollup
        currentWaveProgress = tree.currentWaveProgress
        // Last wins, as the plan card's own loop over the tree always resolved a repeat.
        workerRunStates = Dictionary(
            tree.workers.map { ($0.row.sessionID, $0.runState) }, uniquingKeysWith: { _, last in last })
        // First wins, as `presentedWorkerTitle` always resolved a request presented twice.
        workerTitleByApprovalID = Dictionary(
            open.presentedApprovals.compactMap { presented in
                presented.worker.map { (presented.approval.id, $0.title) }
            }, uniquingKeysWith: { first, _ in first })

        if let parentID = row.workerParentSessionID,
            let parent = projection.sessionRow(
                NucleicProjectionSessionKey(hostID: row.hostID, sessionID: parentID))
        {
            workerParent = SidebarParentLink(
                summary: SessionSummary(row: parent, localHostID: localHostID))
        }
    }

    public static func == (lhs: OpenSessionPresentation, rhs: OpenSessionPresentation) -> Bool {
        guard lhs.sessionID == rhs.sessionID, lhs.remoteHostID == rhs.remoteHostID,
            lhs.key == rhs.key, lhs.projectID == rhs.projectID
        else { return false }
        guard lhs.title == rhs.title, lhs.status == rhs.status,
            lhs.disposition == rhs.disposition
        else { return false }
        guard lhs.pendingApprovalCount == rhs.pendingApprovalCount,
            lhs.pendingQuestionCount == rhs.pendingQuestionCount,
            lhs.workerApprovalCount == rhs.workerApprovalCount,
            lhs.workerQuestionCount == rhs.workerQuestionCount,
            lhs.workerAttentionCount == rhs.workerAttentionCount
        else { return false }
        guard lhs.isAutoShipEnabled == rhs.isAutoShipEnabled,
            lhs.autoShipFailed == rhs.autoShipFailed,
            lhs.autoShipConflict == rhs.autoShipConflict,
            lhs.lastEventWasAutoship == rhs.lastEventWasAutoship
        else { return false }
        guard lhs.waitingForAccess == rhs.waitingForAccess, lhs.lockWait == rhs.lockWait,
            lhs.pullRequest == rhs.pullRequest, lhs.pullRequestBase == rhs.pullRequestBase,
            lhs.projectShipBase == rhs.projectShipBase,
            lhs.projectNvrsionActive == rhs.projectNvrsionActive
        else { return false }
        guard lhs.contextSwitchOffer == rhs.contextSwitchOffer,
            lhs.projectMisroute == rhs.projectMisroute,
            lhs.autoshipPRSuggestion == rhs.autoshipPRSuggestion
        else { return false }
        return lhs.workerCount == rhs.workerCount
            && lhs.workerTokenRollup == rhs.workerTokenRollup
            && lhs.currentWaveProgress == rhs.currentWaveProgress
            && lhs.workerRunStates == rhs.workerRunStates
            && lhs.workerTitleByApprovalID == rhs.workerTitleByApprovalID
            && lhs.workerParent == rhs.workerParent
    }

    // MARK: Reads

    /// Whether the projection holds the open chat. When it does not, every view falls back to the
    /// local record it read before the projection answered.
    public var isProjected: Bool { key != nil }

    /// Whether this was derived for exactly this open chat. The getters use it to refuse a
    /// snapshot of the chat that was open a moment ago.
    public func isFor(sessionID: SessionID?, remoteHostID: String?) -> Bool {
        self.sessionID == sessionID && self.remoteHostID == remoteHostID
    }

    /// The chat is parked on a background watch it is keeping: the same status/disposition pair
    /// the sidebar label reads, for either origin.
    public var isMonitoring: Bool {
        status == .awaitingInput && disposition == .waitingBackground
    }

    /// What a peer-owned chat is blocked on in the owner's lock queue. An owner that predates the
    /// detailed facet still sets `waitingForAccess`, which gets the card's generic copy rather
    /// than no card at all.
    public var publishedLockWait: NucleicLockWaitFacet? {
        guard isProjected else { return nil }
        if let lockWait { return lockWait }
        return waitingForAccess == true
            ? NucleicLockWaitFacet(files: [], holders: [], sinceMs: 0) : nil
    }

    /// The pull request the open chat's owner published, when the open chat is `sessionID`.
    public func publishedPullRequest(for sessionID: SessionID) -> NucleicPullRequestFacet? {
        key?.sessionID == sessionID ? pullRequest : nil
    }
}

/// The open chat's worker tree — the Workers panel's list, grouped and counted — and the chat at
/// the root of the lineage when the open chat is itself one of its workers.
///
/// Separate from `OpenSessionPresentation` on purpose, see the file header: the panel draws a
/// worker's `updatedAt`, so a worker streaming changes this value; the detail view does not.
public struct OpenSessionWorkers: Sendable, Equatable {
    public internal(set) var sessionID: SessionID?
    public internal(set) var remoteHostID: String?
    /// `nil` ⇒ the projection holds no open projection for the chat (yet).
    public internal(set) var tree: NucleicWorkerTree?
    /// The lineage root, when the open chat is one of its workers (`tree.anchorSession` is not the
    /// open chat). The back bar draws its title and opens it.
    public internal(set) var lineageParent: SidebarParentLink?

    public static let empty = OpenSessionWorkers(sessionID: nil, remoteHostID: nil)

    public init(sessionID: SessionID?, remoteHostID: String?) {
        self.sessionID = sessionID
        self.remoteHostID = remoteHostID
    }

    public init(
        sessionID: SessionID?, remoteHostID: String?, open: NucleicOpenSessionProjection,
        projection: NucleicProjection, localHostID: String
    ) {
        self.init(sessionID: sessionID, remoteHostID: remoteHostID)
        let tree = open.workerTree
        self.tree = tree
        if tree.anchorSession != tree.requestedSession,
            let anchor = projection.sessionRow(tree.anchorSession)
        {
            lineageParent = SidebarParentLink(
                summary: SessionSummary(row: anchor, localHostID: localHostID))
        }
    }

    public func isFor(sessionID: SessionID?, remoteHostID: String?) -> Bool {
        self.sessionID == sessionID && self.remoteHostID == remoteHostID
    }
}

// MARK: - Derivation, publication and refresh

extension AppStore {
    /// Re-derive both values from the store's current state. Reads the store's accessors, so call
    /// it outside any view's observation scope (or inside its own `withObservationTracking`).
    func deriveOpenSessionPresentation() -> (
        presentation: OpenSessionPresentation, workers: OpenSessionWorkers
    ) {
        guard let sessionID = openSessionID else { return (.empty, .empty) }
        let remoteHostID = openHostID
        guard let open = openProjection else {
            return (
                OpenSessionPresentation(sessionID: sessionID, remoteHostID: remoteHostID),
                OpenSessionWorkers(sessionID: sessionID, remoteHostID: remoteHostID)
            )
        }
        let projection = self.projection
        let localHostID = projectionLocalHostID
        return (
            OpenSessionPresentation(
                sessionID: sessionID, remoteHostID: remoteHostID, open: open,
                projection: projection, localHostID: localHostID),
            OpenSessionWorkers(
                sessionID: sessionID, remoteHostID: remoteHostID, open: open,
                projection: projection, localHostID: localHostID)
        )
    }

    /// `deriveOpenSessionPresentation()` for a read that must not register the derivation's
    /// dependencies with the caller — a view body that meets a snapshot of a chat that is no longer
    /// open. The registrations land on a scope whose handler does nothing.
    func deriveOpenSessionPresentationUntracked() -> (
        presentation: OpenSessionPresentation, workers: OpenSessionWorkers
    ) {
        withObservationTracking({ self.deriveOpenSessionPresentation() }, onChange: {})
    }

    /// Re-derive and publish what changed. Called from the publication path right after
    /// `projection` is assigned (so the two move in one main-actor turn) and when the open chat
    /// changes. Each value is assigned only when it differs from the one already published, so a
    /// fold that changed nothing the open chat draws invalidates nothing. Returns whether the
    /// presentation itself was assigned.
    @discardableResult
    func refreshOpenSessionPresentation() -> Bool {
        openSessionPresentationDerived = true
        armOpenSessionPresentationTracking()
        let derived = deriveOpenSessionPresentation()
        if derived.workers != openSessionWorkersStorage {
            openSessionWorkersAssignments += 1
            openSessionWorkers = derived.workers
        }
        guard derived.presentation != openSessionPresentationStorage else { return false }
        openSessionPresentationAssignments += 1
        openSessionPresentation = derived.presentation
        return true
    }

    /// First read of either value, before any publication or selection change has derived them:
    /// derive in place, untracked, so a view that reads the property in its body neither mutates
    /// observed state nor inherits the derivation's dependencies.
    func deriveInitialOpenSessionPresentation() {
        openSessionPresentationDerived = true
        let derived = deriveOpenSessionPresentationUntracked()
        openSessionPresentationStorage = derived.presentation
        openSessionWorkersStorage = derived.workers
        armOpenSessionPresentationTracking()
    }

    /// Watch which chat is open, so the values also follow a selection change that arrives between
    /// folds (the fold itself is handled synchronously by the publication path). One-shot:
    /// re-armed by the refresh it triggers, so there is never more than one live registration.
    ///
    /// `onChange` runs before the new value is applied, so the refresh is a main-actor hop away —
    /// which is why the getters validate identity instead of trusting the stored value.
    func armOpenSessionPresentationTracking() {
        guard !openSessionPresentationTrackingArmed else { return }
        openSessionPresentationTrackingArmed = true
        withObservationTracking {
            _ = self.openSessionID
            _ = self.openHostID
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.openSessionIdentityChanged() }
        }
    }

    private func openSessionIdentityChanged() {
        openSessionPresentationTrackingArmed = false
        refreshOpenSessionPresentation()
    }

    /// The assignment counts `UIUpdateCounters` can log beside its body counts. Read-only; the app
    /// layer cannot see the internal storage.
    public var uiCounterOpenSessionState: (presentationAssignments: Int, workersAssignments: Int) {
        (openSessionPresentationAssignments, openSessionWorkersAssignments)
    }
}
