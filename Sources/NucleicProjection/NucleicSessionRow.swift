import Foundation
import HydrangeaProtocol

/// The origin-qualified row consumed by every Nucleic list and worker surface.
public struct NucleicSessionRow: Identifiable, Sendable, Equatable {
    public let id: NucleicProjectionSessionKey
    public var key: NucleicProjectionSessionKey { id }
    public let hostID: String
    public let sessionID: SessionID
    public let projectID: ProjectID
    public let projectName: String
    public var projectKey: NucleicProjectionProjectKey {
        NucleicProjectionProjectKey(hostID: hostID, projectID: projectID)
    }

    public let backend: BackendID
    public let title: String
    public let status: SessionStatus
    public let disposition: TurnDisposition?
    public let lastSeq: UInt64
    public let revertEpoch: UInt64?
    public let diffStat: DiffStat?
    public let pendingApprovalCount: Int
    public let pendingQuestionCount: Int?
    public let firstApprovalID: ApprovalID?
    public let firstApprovalIsHighRisk: Bool?
    public let favorite: Bool
    public let archived: Bool
    public let queuedMessage: String?
    public let queuedMessages: [QueuedMessage]
    public let auto: Bool
    public let model: String?
    public let effort: String?
    public let contextInputTokens: Int?
    public let updatedAt: Date
    public let createdAt: Date
    public let lastUserMessageAt: Date?
    public let movedTo: MovedDestination?
    public let arrivedFrom: ArrivedFrom?
    public let worktreePath: String?
    public let branch: String
    public let parentRef: String?
    public let workerParentSessionID: SessionID?
    public let workerRootSessionID: SessionID?
    public let dependencyParentSessionID: SessionID?
    public let orchestra: Bool?
    public let orchestraBatch: NucleicOrchestraBatchFacet?
    public let orchestraSequence: NucleicOrchestraSequenceFacet?
    public let autoShip: Bool?
    public let shipBranch: String?
    public let routedLevel: Int?
    public let routedPurpose: String?
    public let autoShipFailed: Bool?
    public let autoShipConflict: Bool?
    public let lastEventWasAutoship: Bool?
    public let hostLabel: String
    public let foldedHostLabel: String?
    public let unseenCompletion: Bool
    public let completionAcknowledgedAt: Date?
    public let keywords: [String]
    public let workerApprovalCount: Int
    public let workerQuestionCount: Int?
    public let workerAttentionCount: Int
    public let contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public let projectMisroute: NucleicProjectMisrouteFacet?
    public let autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?
    public let facet: NucleicSessionFacet?

    /// The owner reports this chat parked in its lock queue. `nil` when the owner predates the
    /// field, so a viewer can fall back to its own mesh fold.
    public var waitingForAccess: Bool? { facet?.waitingForAccess }

    public var isWorker: Bool { workerParentSessionID != nil }
    public var isOrchestra: Bool { orchestra == true }
    public var isAutoShipEnabled: Bool { autoShip == true }

    public var statusLabel: String {
        if let pendingQuestionCount {
            return pendingQuestionCount > 1 ? "Questions Asked" : "Question Asked"
        }
        if !needsOwnAttention, workerApprovalCount > 0 {
            if let workerQuestionCount {
                return workerQuestionCount > 1 ? "Subagent Questions" : "Subagent Question"
            }
            return workerApprovalCount > 1 ? "Subagents Need Approval" : "Subagent Needs Approval"
        }
        if !needsOwnAttention, workerAttentionCount > 0 {
            return workerAttentionCount > 1 ? "Subagents Need You" : "Subagent Needs You"
        }
        if status == .awaitingInput, disposition == .completed { return "Done" }
        if status == .awaitingInput, disposition == .waitingBackground { return "Monitoring…" }
        return status.displayName
    }

    public var isCompleted: Bool {
        switch status {
        case .finished: true
        case .awaitingInput: disposition == .completed
        default: false
        }
    }

    public var blockingApprovalCount: Int { pendingApprovalCount + workerApprovalCount }

    public var needsOwnAttention: Bool {
        if pendingApprovalCount > 0 || autoShipFailed == true || autoShipConflict == true {
            return true
        }
        switch status {
        case .awaitingApproval: return true
        case .awaitingInput:
            return disposition != .completed && disposition != .waitingBackground
        default: return false
        }
    }

    public var needsAttention: Bool {
        needsOwnAttention || workerApprovalCount > 0 || workerAttentionCount > 0
    }

    /// Facet-first construction. The one-release legacy fallback is used only when the namespace
    /// is absent; a present-but-malformed facet stays unknown instead of silently becoming legacy.
    public init(
        summary: SessionSummary,
        hostID: String,
        hostLabel: String,
        localHostID: String,
        overlay: NucleicViewerSessionOverlay? = nil,
        workerApprovalCount: Int = 0,
        workerQuestionCount: Int? = nil,
        workerAttentionCount: Int = 0
    ) {
        self.init(
            summary: summary, facet: summary.nucleicFacet(legacyFallback: true),
            hostID: hostID, hostLabel: hostLabel,
            localHostID: localHostID, overlay: overlay,
            workerApprovalCount: workerApprovalCount,
            workerQuestionCount: workerQuestionCount,
            workerAttentionCount: workerAttentionCount)
    }

    init(
        summary: SessionSummary,
        facet: NucleicSessionFacet?,
        hostID: String,
        hostLabel: String,
        localHostID: String,
        overlay: NucleicViewerSessionOverlay?,
        workerApprovalCount: Int,
        workerQuestionCount: Int?,
        workerAttentionCount: Int
    ) {
        let key = NucleicProjectionSessionKey(hostID: hostID, sessionID: summary.sessionID)
        id = key
        self.hostID = hostID
        sessionID = summary.sessionID
        projectID = ProjectID(rawValue: summary.projectID)
        projectName = summary.projectName
        backend = summary.backend
        title = summary.title
        status = summary.status
        disposition = summary.disposition
        lastSeq = summary.lastSeq
        revertEpoch = summary.revertEpoch
        diffStat = summary.diffStat
        pendingApprovalCount = summary.pendingApprovalCount
        pendingQuestionCount = summary.pendingQuestionCount
        firstApprovalID = summary.firstApprovalID
        firstApprovalIsHighRisk = summary.firstApprovalIsHighRisk
        favorite = summary.favorite
        archived = summary.archived
        queuedMessage = summary.queuedMessage
        queuedMessages = summary.queuedMessages
        auto = summary.auto
        model = summary.model
        effort = summary.effort
        contextInputTokens = summary.contextInputTokens
        updatedAt = summary.updatedAt
        createdAt = summary.createdAt ?? summary.updatedAt
        lastUserMessageAt = summary.lastUserMessageAt
        movedTo = summary.movedTo
        arrivedFrom = summary.arrivedFrom
        worktreePath = summary.worktreePath
        branch = summary.branch
        parentRef = summary.parentRef
        workerParentSessionID = summary.workerParentSessionID
        workerRootSessionID = summary.workerRootSessionID
        dependencyParentSessionID = summary.dependencyParentSessionID
        orchestra = facet?.orchestra
        orchestraBatch = facet?.orchestraBatch
        orchestraSequence = facet?.orchestraSequence
        autoShip = facet?.autoShip
        shipBranch = summary.shipBranch
        routedLevel = facet?.routedLevel
        routedPurpose = facet?.routedPurpose
        autoShipFailed = facet?.autoShipFailed
        autoShipConflict = facet?.autoShipConflict
        lastEventWasAutoship = facet?.lastEventWasAutoship
        self.hostLabel = hostLabel
        // Origin is carried by the key, never by changing the row's display payload. Keeping the
        // folded label identical is what makes equal local/remote DTOs project identically.
        _ = localHostID
        foldedHostLabel = hostLabel
        unseenCompletion = overlay?.unseenCompletion ?? false
        completionAcknowledgedAt = overlay?.completionAcknowledgedAt
        keywords = overlay?.keywords ?? []
        self.workerApprovalCount = workerApprovalCount
        self.workerQuestionCount = workerQuestionCount
        self.workerAttentionCount = workerAttentionCount
        contextSwitchOffer = facet?.contextSwitchOffer
        projectMisroute = facet?.projectMisroute
        autoshipPRSuggestion = facet?.autoshipPRSuggestion
        self.facet = facet
    }
}

/// Design-document spelling retained for Phase 3 consumers.
public typealias NucleicSessionRowProjection = NucleicSessionRow
