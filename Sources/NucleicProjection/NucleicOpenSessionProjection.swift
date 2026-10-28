import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

public struct NucleicPresentedApprovalID: Hashable, Sendable {
    public let presentedFor: NucleicProjectionSessionKey
    public let approvalID: ApprovalID

    public init(presentedFor: NucleicProjectionSessionKey, approvalID: ApprovalID) {
        self.presentedFor = presentedFor
        self.approvalID = approvalID
    }
}

public struct NucleicPresentedApproval: Identifiable, Sendable, Equatable {
    public let id: NucleicPresentedApprovalID
    public let presentedFor: NucleicProjectionSessionKey
    public let approval: ApprovalRequest
    public let fromWorker: Bool
    public let worker: NucleicSessionRow?

    public init(
        presentedFor: NucleicProjectionSessionKey,
        approval: ApprovalRequest,
        worker: NucleicSessionRow?
    ) {
        id = NucleicPresentedApprovalID(
            presentedFor: presentedFor, approvalID: approval.id)
        self.presentedFor = presentedFor
        self.approval = approval
        fromWorker = worker != nil
        self.worker = worker
    }
}

public struct NucleicOpenSessionProjection: Sendable, Equatable {
    public let key: NucleicProjectionSessionKey
    public let row: NucleicSessionRow
    public let project: NucleicProjectProjection?
    public let workerTree: NucleicWorkerTree
    public let presentedApprovals: [NucleicPresentedApproval]
    public let contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public let projectMisroute: NucleicProjectMisrouteFacet?
    public let autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?
    public let readiness: NucleicProjectionReadiness.Readiness

    public init(
        row: NucleicSessionRow,
        project: NucleicProjectProjection?,
        workerTree: NucleicWorkerTree,
        presentedApprovals: [NucleicPresentedApproval],
        readiness: NucleicProjectionReadiness.Readiness
    ) {
        key = row.id
        self.row = row
        self.project = project
        self.workerTree = workerTree
        self.presentedApprovals = presentedApprovals
        contextSwitchOffer = row.contextSwitchOffer
        projectMisroute = row.projectMisroute
        autoshipPRSuggestion = row.autoshipPRSuggestion
        self.readiness = readiness
    }
}

public struct NucleicSessionContentProjection: Sendable, Equatable {
    public let key: NucleicProjectionSessionKey
    public let version: UInt64
    public let events: [AgentEvent]
    public let cursor: UInt64
    public let revertEpoch: UInt64
    public let toolSummaries: [String: String]
    public let historyReady: Bool

    public init(key: NucleicProjectionSessionKey, content: HydrangeaSessionContent) {
        self.key = key
        version = content.version
        events = content.events
        cursor = content.cursor
        revertEpoch = content.revertEpoch
        toolSummaries = content.toolSummaries
        historyReady = content.historyReady
    }
}

/// Stateful only for its caches — the content-version cache and the per-host fold memo; row
/// folding remains a pure function, and the memo returns exactly what it would.
public struct NucleicProjectionEngine: Sendable {
    private let contentCache: ContentCache
    /// Carried across every `fold(store:…)`, so a publish re-folds only the hosts that changed.
    public let foldMemo = NucleicProjectionFoldMemo()

    /// `contentFoldObserver` is a test/metrics hook invoked only on an actual content fold.
    public init(contentFoldObserver: (@Sendable () -> Void)? = nil) {
        contentCache = ContentCache(observer: contentFoldObserver)
    }

    /// Folds through `foldMemo`, so it must have one caller at a time in one order: in the app that
    /// is `NucleicProjectionFoldActor`, off the main actor. `workerTreeConstructionObserver` fires
    /// once per worker tree actually built (never for a memo hit), on the folding thread.
    public func fold(
        store: HydrangeaProjectionSnapshot,
        localHostID: String,
        overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
        workerTokenTallies: [NucleicProjectionSessionKey: Int]? = nil,
        workerTreeConstructionObserver: (@Sendable (NucleicProjectionSessionKey) -> Void)? = nil
    ) -> NucleicProjection {
        NucleicProjectionFold.fold(
            rows: store, localHostID: localHostID, overlays: overlays,
            workerTokenTallies: workerTokenTallies, memo: foldMemo,
            workerTreeConstructionObserver: workerTreeConstructionObserver)
    }

    public func applying(
        _ change: HydrangeaProjectionChange,
        to previous: NucleicProjection,
        localHostID: String,
        overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
        workerTokenTallies: [NucleicProjectionSessionKey: Int]? = nil
    ) -> NucleicProjection {
        NucleicProjectionFold.applying(
            change, to: previous, localHostID: localHostID, overlays: overlays,
            workerTokenTallies: workerTokenTallies)
    }

    /// Cached solely by origin-qualified key and `HydrangeaSessionContent.version`.
    public func foldContent(
        _ content: HydrangeaSessionContent,
        for key: NucleicProjectionSessionKey
    ) -> NucleicSessionContentProjection {
        contentCache.fold(content, for: key)
    }

    /// Handles the content store's update/clear protocol and invalidates a reopened key safely.
    public func foldContent(
        _ event: HydrangeaSessionContentEvent
    ) -> NucleicSessionContentProjection? {
        switch event.change {
        case .updated(let key, let content):
            return foldContent(
                content,
                for: NucleicProjectionSessionKey(
                    hostID: key.hostID, sessionID: key.sessionID))
        case .cleared(let key):
            contentCache.remove(
                NucleicProjectionSessionKey(hostID: key.hostID, sessionID: key.sessionID))
            return nil
        }
    }

    public func removeContent(for key: NucleicProjectionSessionKey) {
        contentCache.remove(key)
    }

    public func removeAllContent() {
        contentCache.removeAll()
    }

    public var contentFoldCount: UInt64 { contentCache.foldCount }
}

private final class ContentCache: @unchecked Sendable {
    private struct Entry {
        let version: UInt64
        let projection: NucleicSessionContentProjection
    }

    private let lock = NSLock()
    private let observer: (@Sendable () -> Void)?
    private var entries: [NucleicProjectionSessionKey: Entry] = [:]
    private var count: UInt64 = 0

    init(observer: (@Sendable () -> Void)?) {
        self.observer = observer
    }

    func fold(
        _ content: HydrangeaSessionContent,
        for key: NucleicProjectionSessionKey
    ) -> NucleicSessionContentProjection {
        lock.lock()
        if let entry = entries[key], entry.version == content.version {
            lock.unlock()
            return entry.projection
        }
        let projection = NucleicSessionContentProjection(key: key, content: content)
        entries[key] = Entry(version: content.version, projection: projection)
        count &+= 1
        lock.unlock()
        observer?()
        return projection
    }

    func remove(_ key: NucleicProjectionSessionKey) {
        lock.lock()
        entries.removeValue(forKey: key)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    var foldCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
