import Foundation
import HydrangeaProtocol

/// Reverse-DNS namespaces owned or reserved by Nucleic's projection layer.
public enum NucleicFacetNamespace {
    public static let session = "com.nucleic.session"
    public static let project = "com.nucleic.project"
    public static let peer = "com.nucleic.peer"
    public static let projection = "com.nucleic.projection"
    public static let command = "com.nucleic.command"
}

public struct NucleicOrchestraBatchFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?

    public init(id: String, name: String, purpose: String? = nil) {
        self.id = id
        self.name = name
        self.purpose = purpose
    }

    private enum CodingKeys: String, CodingKey { case id, name, purpose }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        purpose = container.decodeLenient(String.self, forKey: .purpose)
    }
}

public struct NucleicOrchestraSequenceFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?
    public let step: Int
    public let count: Int
    public let dependsOnWorkerID: SessionID?

    public init(
        id: String,
        name: String,
        purpose: String? = nil,
        step: Int,
        count: Int,
        dependsOnWorkerID: SessionID? = nil
    ) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.step = step
        self.count = count
        self.dependsOnWorkerID = dependsOnWorkerID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, purpose, step, count, dependsOnWorkerID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        purpose = container.decodeLenient(String.self, forKey: .purpose)
        step = try container.decode(Int.self, forKey: .step)
        count = try container.decode(Int.self, forKey: .count)
        dependsOnWorkerID = container.decodeLenient(SessionID.self, forKey: .dependsOnWorkerID)
    }
}

/// The owner's Context Switch card. Everything after `rationale` is what the card itself shows, so
/// a viewer renders the same card the owner does; an older owner sends only the id and rationale,
/// and a viewer falls back to a card built from those.
public struct NucleicContextSwitchOfferFacet: Sendable, Codable, Equatable {
    public let offerID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?
    /// `offered`, `preparing` or `failed`. An unknown phase reads as `offered`.
    public let phase: String?
    /// Why a `failed` card failed.
    public let failureMessage: String?
    /// Display names of the purpose the chat was routed for, the one its work now reads as, and
    /// the Intelligence level the handover targets.
    public let fromPurpose: String?
    public let toPurpose: String?
    public let level: String?
    /// The raw model id and effort the handover lands on; a viewer names them from its own catalog.
    public let targetModel: String?
    public let targetEffort: String?
    /// `draft` or `turnEnd` — what the classifier read.
    public let trigger: String?
    /// Text the user sent while the handover was running, held on the owner until it lands.
    public let stashedDraft: String?

    public init(
        offerID: String,
        suggestedProjectID: ProjectID? = nil,
        suggestedProjectName: String? = nil,
        rationale: String? = nil,
        phase: String? = nil,
        failureMessage: String? = nil,
        fromPurpose: String? = nil,
        toPurpose: String? = nil,
        level: String? = nil,
        targetModel: String? = nil,
        targetEffort: String? = nil,
        trigger: String? = nil,
        stashedDraft: String? = nil
    ) {
        self.offerID = offerID
        self.suggestedProjectID = suggestedProjectID
        self.suggestedProjectName = suggestedProjectName
        self.rationale = rationale
        self.phase = phase
        self.failureMessage = failureMessage
        self.fromPurpose = fromPurpose
        self.toPurpose = toPurpose
        self.level = level
        self.targetModel = targetModel
        self.targetEffort = targetEffort
        self.trigger = trigger
        self.stashedDraft = stashedDraft
    }

    private enum CodingKeys: String, CodingKey {
        case offerID, suggestedProjectID, suggestedProjectName, rationale
        case phase, failureMessage, fromPurpose, toPurpose, level
        case targetModel, targetEffort, trigger, stashedDraft
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        offerID = try container.decode(String.self, forKey: .offerID)
        suggestedProjectID = container.decodeLenient(ProjectID.self, forKey: .suggestedProjectID)
        suggestedProjectName = container.decodeLenient(String.self, forKey: .suggestedProjectName)
        rationale = container.decodeLenient(String.self, forKey: .rationale)
        phase = container.decodeLenient(String.self, forKey: .phase)
        failureMessage = container.decodeLenient(String.self, forKey: .failureMessage)
        fromPurpose = container.decodeLenient(String.self, forKey: .fromPurpose)
        toPurpose = container.decodeLenient(String.self, forKey: .toPurpose)
        level = container.decodeLenient(String.self, forKey: .level)
        targetModel = container.decodeLenient(String.self, forKey: .targetModel)
        targetEffort = container.decodeLenient(String.self, forKey: .targetEffort)
        trigger = container.decodeLenient(String.self, forKey: .trigger)
        stashedDraft = container.decodeLenient(String.self, forKey: .stashedDraft)
    }
}

/// The owner's wrong-project card. As with the Context Switch facet, the fields after `rationale`
/// are the card's own content and are absent from an older owner.
public struct NucleicProjectMisrouteFacet: Sendable, Codable, Equatable {
    public let alertID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?
    /// `offered`, `restarting` or `failed`. An unknown phase reads as `offered`.
    public let phase: String?
    public let failureMessage: String?
    /// The project the chat is running in.
    public let fromProjectName: String?
    /// The path that gave the misroute away, and how: `toolAccess` or `promptKnowledge`.
    public let evidencePath: String?
    public let evidence: String?
    /// Whether the chat has uncommitted changes the restart could carry over.
    public let canCarryChanges: Bool?

    public init(
        alertID: String,
        suggestedProjectID: ProjectID? = nil,
        suggestedProjectName: String? = nil,
        rationale: String? = nil,
        phase: String? = nil,
        failureMessage: String? = nil,
        fromProjectName: String? = nil,
        evidencePath: String? = nil,
        evidence: String? = nil,
        canCarryChanges: Bool? = nil
    ) {
        self.alertID = alertID
        self.suggestedProjectID = suggestedProjectID
        self.suggestedProjectName = suggestedProjectName
        self.rationale = rationale
        self.phase = phase
        self.failureMessage = failureMessage
        self.fromProjectName = fromProjectName
        self.evidencePath = evidencePath
        self.evidence = evidence
        self.canCarryChanges = canCarryChanges
    }

    private enum CodingKeys: String, CodingKey {
        case alertID, suggestedProjectID, suggestedProjectName, rationale
        case phase, failureMessage, fromProjectName, evidencePath, evidence, canCarryChanges
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        alertID = try container.decode(String.self, forKey: .alertID)
        suggestedProjectID = container.decodeLenient(ProjectID.self, forKey: .suggestedProjectID)
        suggestedProjectName = container.decodeLenient(String.self, forKey: .suggestedProjectName)
        rationale = container.decodeLenient(String.self, forKey: .rationale)
        phase = container.decodeLenient(String.self, forKey: .phase)
        failureMessage = container.decodeLenient(String.self, forKey: .failureMessage)
        fromProjectName = container.decodeLenient(String.self, forKey: .fromProjectName)
        evidencePath = container.decodeLenient(String.self, forKey: .evidencePath)
        evidence = container.decodeLenient(String.self, forKey: .evidence)
        canCarryChanges = container.decodeLenient(Bool.self, forKey: .canCarryChanges)
    }
}

public struct NucleicAutoshipPRSuggestionFacet: Sendable, Codable, Equatable {
    public let suggestionID: String
    public let branch: String?
    public let title: String?
    /// The remote the branch was pushed to, the pushed commit, and the base branch the owner would
    /// open the pull request against. Absent from an older owner.
    public let remote: String?
    public let commit: String?
    public let proposedBase: String?

    public init(
        suggestionID: String, branch: String? = nil, title: String? = nil,
        remote: String? = nil, commit: String? = nil, proposedBase: String? = nil
    ) {
        self.suggestionID = suggestionID
        self.branch = branch
        self.title = title
        self.remote = remote
        self.commit = commit
        self.proposedBase = proposedBase
    }

    private enum CodingKeys: String, CodingKey {
        case suggestionID, branch, title, remote, commit, proposedBase
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        suggestionID = try container.decode(String.self, forKey: .suggestionID)
        branch = container.decodeLenient(String.self, forKey: .branch)
        title = container.decodeLenient(String.self, forKey: .title)
        remote = container.decodeLenient(String.self, forKey: .remote)
        commit = container.decodeLenient(String.self, forKey: .commit)
        proposedBase = container.decodeLenient(String.self, forKey: .proposedBase)
    }
}

/// What a chat parked in the owner's lock queue is waiting for — `AppStore.LockWaitInfo`, published
/// so a viewer shows the same contention card rather than a bare hourglass.
public struct NucleicLockWaitFacet: Sendable, Codable, Equatable {
    public let files: [String]
    /// Titles of the chats holding those files.
    public let holders: [String]
    /// When the wait started, in milliseconds since 1970.
    public let sinceMs: Int64
    /// The wait is part of a cycle the queue can't clear on its own.
    public let deadlocked: Bool?
    /// Holders that are chats on a Mac the lock authority can't reach. Their locks release on
    /// their own at `releasesAtMs`; until then the card names the Mac and offers a take-over.
    /// Absent from owners that predate it.
    public let unreachableHolders: [UnreachableHolder]?
    /// Set while the chat is waiting on a lock authority it cannot reach (the wait is on the
    /// authority, not on a holder). Absent from owners that predate it, and when the wait is the
    /// ordinary queue.
    public let authorityWait: AuthorityWait?

    /// A wait on an unreachable lock authority: who, since when, how many tries, and why not.
    public struct AuthorityWait: Sendable, Codable, Equatable {
        /// The authority's display name.
        public let hostLabel: String
        public let hostID: String
        /// When the wait began, in milliseconds since 1970; the card derives elapsed time from it.
        public let sinceMs: Int64
        public let attempts: Int
        /// The last failure, e.g. "dial refused (192.168.1.4:43763)"; absent before the first.
        public let lastError: String?
        /// The bound has passed with no answer: the card offers "Keep waiting" / "Cancel". Without
        /// a choice the wait just continues.
        public let decisionDue: Bool

        public init(
            hostLabel: String, hostID: String, sinceMs: Int64, attempts: Int,
            lastError: String? = nil, decisionDue: Bool = false
        ) {
            self.hostLabel = hostLabel
            self.hostID = hostID
            self.sinceMs = sinceMs
            self.attempts = attempts
            self.lastError = lastError
            self.decisionDue = decisionDue
        }

        private enum CodingKeys: String, CodingKey {
            case hostLabel, hostID, sinceMs, attempts, lastError, decisionDue
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hostID = try container.decode(String.self, forKey: .hostID)
            hostLabel = container.decodeLenient(String.self, forKey: .hostLabel) ?? hostID
            sinceMs = container.decodeLenient(Int64.self, forKey: .sinceMs) ?? 0
            attempts = container.decodeLenient(Int.self, forKey: .attempts) ?? 0
            lastError = container.decodeLenient(String.self, forKey: .lastError)
            decisionDue = container.decodeLenient(Bool.self, forKey: .decisionDue) ?? false
        }
    }

    public struct UnreachableHolder: Sendable, Codable, Equatable {
        public let sessionID: String
        public let title: String
        /// The unreachable Mac's display name.
        public let host: String
        public let sinceMs: Int64
        public let releasesAtMs: Int64

        public init(
            sessionID: String, title: String, host: String, sinceMs: Int64, releasesAtMs: Int64
        ) {
            self.sessionID = sessionID
            self.title = title
            self.host = host
            self.sinceMs = sinceMs
            self.releasesAtMs = releasesAtMs
        }
    }

    public init(
        files: [String], holders: [String], sinceMs: Int64, deadlocked: Bool? = nil,
        unreachableHolders: [UnreachableHolder]? = nil, authorityWait: AuthorityWait? = nil
    ) {
        self.files = files
        self.holders = holders
        self.sinceMs = sinceMs
        self.deadlocked = deadlocked
        self.unreachableHolders = unreachableHolders
        self.authorityWait = authorityWait
    }

    private enum CodingKeys: String, CodingKey {
        case files, holders, sinceMs, deadlocked, unreachableHolders, authorityWait
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        files = try container.decode([String].self, forKey: .files)
        holders = container.decodeLenient([String].self, forKey: .holders) ?? []
        sinceMs = container.decodeLenient(Int64.self, forKey: .sinceMs) ?? 0
        deadlocked = container.decodeLenient(Bool.self, forKey: .deadlocked)
        unreachableHolders = container.decodeLenient(
            [UnreachableHolder].self, forKey: .unreachableHolders)
        authorityWait = container.decodeLenient(AuthorityWait.self, forKey: .authorityWait)
    }
}

/// What a worker is doing right now — the owner's `SessionActivity`, published so a peer's Workers
/// panel and the phone can show the same live line the owner's does (docs/REMOTE_LIVE_VIEWS.md §9).
/// Rides the `sessionUpdated` the owner already broadcasts per event batch, so it costs a few
/// dozen bytes on a frame that was going out anyway, and nothing new streams.
public struct NucleicWorkerActivityFacet: Sendable, Codable, Equatable {
    /// `tool`, `thinking`, `responding` or `working`. An unknown kind reads as `working`.
    public let kind: String
    public let verb: String
    public let detail: String?
    public let toolName: String?
    /// When this reading started, in milliseconds since 1970 — an integer rather than a `Date`, so
    /// it means the same thing to every decoder that reads the facet tree.
    public let sinceMs: Int64

    public init(kind: String, verb: String, detail: String? = nil, toolName: String? = nil, sinceMs: Int64) {
        self.kind = kind
        self.verb = verb
        self.detail = detail
        self.toolName = toolName
        self.sinceMs = sinceMs
    }

    private enum CodingKeys: String, CodingKey { case kind, verb, detail, toolName, sinceMs }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        verb = try container.decode(String.self, forKey: .verb)
        detail = container.decodeLenient(String.self, forKey: .detail)
        toolName = container.decodeLenient(String.self, forKey: .toolName)
        sinceMs = try container.decode(Int64.self, forKey: .sinceMs)
    }
}

/// One lock moment in a worker's trail — `NoteLock`'s shape. The supervisor holds the ledger's
/// actual locks, so the ledger fold can't attribute them to a worker. The owner publishes each
/// worker's own recent trail instead, capped at ``NucleicSessionFacet/workerLockLimit`` moments.
public struct NucleicWorkerLockFacet: Sendable, Codable, Equatable {
    /// `waiting`, `acquired` or `released`.
    public let state: String
    public let paths: [String]

    public init(state: String, paths: [String]) {
        self.state = state
        self.paths = paths
    }
}

/// The pull request a chat is on, resolved on the owner (docs/REMOTE_LIVE_VIEWS.md §9). A viewer
/// shows a summary from this. A peer Mac with a checkout of the same repo opens the full detail
/// through its own GitHub access. The PR's diff and discussion are never proxied through the owner.
public struct NucleicPullRequestFacet: Sendable, Codable, Equatable {
    public let number: Int
    public let title: String?
    /// `open`, `draft`, `merged` or `closed`. Nil when the owner knows the number but not the PR's
    /// live state (a closed PR drops out of its poll).
    public let state: String?
    /// `pass`, `fail` or `pending`. Nil when checks weren't fetched or none ran.
    public let checks: String?
    public let url: String?
    /// `owner/name` on `host` — what a peer matches against its own projects' remotes.
    public let repo: String?
    public let host: String?

    public init(
        number: Int, title: String? = nil, state: String? = nil, checks: String? = nil,
        url: String? = nil, repo: String? = nil, host: String? = nil
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.checks = checks
        self.url = url
        self.repo = repo
        self.host = host
    }

    private enum CodingKeys: String, CodingKey { case number, title, state, checks, url, repo, host }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        number = try container.decode(Int.self, forKey: .number)
        title = container.decodeLenient(String.self, forKey: .title)
        state = container.decodeLenient(String.self, forKey: .state)
        checks = container.decodeLenient(String.self, forKey: .checks)
        url = container.decodeLenient(String.self, forKey: .url)
        repo = container.decodeLenient(String.self, forKey: .repo)
        host = container.decodeLenient(String.self, forKey: .host)
    }
}

public struct NucleicSessionFacet: Sendable, Codable, Equatable {
    /// The most lock moments a worker's published trail carries — the newest ones. The panel folds
    /// a trail to one summary line anyway, and the cap keeps a worker that touched hundreds of
    /// files from inflating every summary it rides on.
    public static let workerLockLimit = 16

    public let version: Int
    public let orchestra: Bool?
    public let orchestraBatch: NucleicOrchestraBatchFacet?
    public let orchestraSequence: NucleicOrchestraSequenceFacet?
    public let autoShip: Bool?
    public let routedLevel: Int?
    public let routedPurpose: String?
    public let autoShipFailed: Bool?
    public let autoShipConflict: Bool?
    public let lastEventWasAutoship: Bool?
    public let contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public let projectMisroute: NucleicProjectMisrouteFacet?
    public let autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?
    public let workerActivity: NucleicWorkerActivityFacet?
    public let workerLocks: [NucleicWorkerLockFacet]?
    public let pullRequest: NucleicPullRequestFacet?
    /// The owner's lock queue holds this chat — the sidebar's hourglass. Published so a viewer
    /// mirrors it without needing the project's lock ledger locally. Absent from an older owner.
    public let waitingForAccess: Bool?
    /// What the queued chat is waiting for, while `waitingForAccess` holds — the contention card.
    public let lockWait: NucleicLockWaitFacet?
    /// The branch the owner would open this chat's pull request against by default.
    public let pullRequestBase: String?
    /// Claude's fast mode is on for this chat. Absent from an older owner.
    public let fastMode: Bool?

    public init(
        version: Int = 1,
        orchestra: Bool? = nil,
        orchestraBatch: NucleicOrchestraBatchFacet? = nil,
        orchestraSequence: NucleicOrchestraSequenceFacet? = nil,
        autoShip: Bool? = nil,
        routedLevel: Int? = nil,
        routedPurpose: String? = nil,
        autoShipFailed: Bool? = nil,
        autoShipConflict: Bool? = nil,
        lastEventWasAutoship: Bool? = nil,
        contextSwitchOffer: NucleicContextSwitchOfferFacet? = nil,
        projectMisroute: NucleicProjectMisrouteFacet? = nil,
        autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet? = nil,
        workerActivity: NucleicWorkerActivityFacet? = nil,
        workerLocks: [NucleicWorkerLockFacet]? = nil,
        pullRequest: NucleicPullRequestFacet? = nil,
        waitingForAccess: Bool? = nil,
        lockWait: NucleicLockWaitFacet? = nil,
        pullRequestBase: String? = nil,
        fastMode: Bool? = nil
    ) {
        self.version = version
        self.orchestra = orchestra
        self.orchestraBatch = orchestraBatch
        self.orchestraSequence = orchestraSequence
        self.autoShip = autoShip
        self.routedLevel = routedLevel
        self.routedPurpose = routedPurpose
        self.autoShipFailed = autoShipFailed
        self.autoShipConflict = autoShipConflict
        self.lastEventWasAutoship = lastEventWasAutoship
        self.contextSwitchOffer = contextSwitchOffer
        self.projectMisroute = projectMisroute
        self.autoshipPRSuggestion = autoshipPRSuggestion
        self.workerActivity = workerActivity
        self.workerLocks = workerLocks
        self.pullRequest = pullRequest
        self.waitingForAccess = waitingForAccess
        self.lockWait = lockWait
        self.pullRequestBase = pullRequestBase
        self.fastMode = fastMode
    }

    private enum CodingKeys: String, CodingKey {
        case version, orchestra, orchestraBatch, orchestraSequence, autoShip
        case routedLevel, routedPurpose, autoShipFailed, autoShipConflict, lastEventWasAutoship
        case contextSwitchOffer, projectMisroute, autoshipPRSuggestion
        case workerActivity, workerLocks, pullRequest, waitingForAccess, lockWait, pullRequestBase
        case fastMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        orchestra = container.decodeLenient(Bool.self, forKey: .orchestra)
        orchestraBatch = container.decodeLenient(
            NucleicOrchestraBatchFacet.self, forKey: .orchestraBatch)
        orchestraSequence = container.decodeLenient(
            NucleicOrchestraSequenceFacet.self, forKey: .orchestraSequence)
        autoShip = container.decodeLenient(Bool.self, forKey: .autoShip)
        routedLevel = container.decodeLenient(Int.self, forKey: .routedLevel)
        routedPurpose = container.decodeLenient(String.self, forKey: .routedPurpose)
        autoShipFailed = container.decodeLenient(Bool.self, forKey: .autoShipFailed)
        autoShipConflict = container.decodeLenient(Bool.self, forKey: .autoShipConflict)
        lastEventWasAutoship = container.decodeLenient(Bool.self, forKey: .lastEventWasAutoship)
        contextSwitchOffer = container.decodeLenient(
            NucleicContextSwitchOfferFacet.self, forKey: .contextSwitchOffer)
        projectMisroute = container.decodeLenient(
            NucleicProjectMisrouteFacet.self, forKey: .projectMisroute)
        autoshipPRSuggestion = container.decodeLenient(
            NucleicAutoshipPRSuggestionFacet.self, forKey: .autoshipPRSuggestion)
        workerActivity = container.decodeLenient(
            NucleicWorkerActivityFacet.self, forKey: .workerActivity)
        workerLocks = container.decodeLenient([NucleicWorkerLockFacet].self, forKey: .workerLocks)
        pullRequest = container.decodeLenient(NucleicPullRequestFacet.self, forKey: .pullRequest)
        waitingForAccess = container.decodeLenient(Bool.self, forKey: .waitingForAccess)
        lockWait = container.decodeLenient(NucleicLockWaitFacet.self, forKey: .lockWait)
        pullRequestBase = container.decodeLenient(String.self, forKey: .pullRequestBase)
        fastMode = container.decodeLenient(Bool.self, forKey: .fastMode)
    }
}

public struct NucleicNvrsionTrunkFacet: Sendable, Codable, Equatable {
    public let branch: String
    public let baseBranch: String
    public let hasPendingChanges: Bool
    public let integrationFailure: String?

    public init(
        branch: String,
        baseBranch: String,
        hasPendingChanges: Bool,
        integrationFailure: String? = nil
    ) {
        self.branch = branch
        self.baseBranch = baseBranch
        self.hasPendingChanges = hasPendingChanges
        self.integrationFailure = integrationFailure
    }

    private enum CodingKeys: String, CodingKey {
        case branch, baseBranch, hasPendingChanges, integrationFailure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        branch = try container.decode(String.self, forKey: .branch)
        baseBranch = try container.decode(String.self, forKey: .baseBranch)
        hasPendingChanges = try container.decode(Bool.self, forKey: .hasPendingChanges)
        integrationFailure = container.decodeLenient(String.self, forKey: .integrationFailure)
    }
}

public struct NucleicBuildRunFacet: Sendable, Codable, Equatable {
    public let buildAvailable: Bool?
    public let runAvailable: Bool?

    public init(buildAvailable: Bool? = nil, runAvailable: Bool? = nil) {
        self.buildAvailable = buildAvailable
        self.runAvailable = runAvailable
    }

    private enum CodingKeys: String, CodingKey {
        case buildAvailable, runAvailable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        buildAvailable = container.decodeLenient(Bool.self, forKey: .buildAvailable)
        runAvailable = container.decodeLenient(Bool.self, forKey: .runAvailable)
    }
}

public struct NucleicProjectFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let isNucleicControlled: Bool?
    public let nvrsionActive: Bool?
    public let nvrsionTrunk: NucleicNvrsionTrunkFacet?
    public let knowledgeGraphAvailable: Bool?
    public let buildRun: NucleicBuildRunFacet?
    public let autoShipBranch: String?

    public init(
        version: Int = 1,
        isNucleicControlled: Bool? = nil,
        nvrsionActive: Bool? = nil,
        nvrsionTrunk: NucleicNvrsionTrunkFacet? = nil,
        knowledgeGraphAvailable: Bool? = nil,
        buildRun: NucleicBuildRunFacet? = nil,
        autoShipBranch: String? = nil
    ) {
        self.version = version
        self.isNucleicControlled = isNucleicControlled
        self.nvrsionActive = nvrsionActive
        self.nvrsionTrunk = nvrsionTrunk
        self.knowledgeGraphAvailable = knowledgeGraphAvailable
        self.buildRun = buildRun
        self.autoShipBranch = autoShipBranch
    }

    private enum CodingKeys: String, CodingKey {
        case version, isNucleicControlled, nvrsionActive, nvrsionTrunk
        case knowledgeGraphAvailable, buildRun, autoShipBranch
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        isNucleicControlled = container.decodeLenient(Bool.self, forKey: .isNucleicControlled)
        nvrsionActive = container.decodeLenient(Bool.self, forKey: .nvrsionActive)
        nvrsionTrunk = container.decodeLenient(NucleicNvrsionTrunkFacet.self, forKey: .nvrsionTrunk)
        knowledgeGraphAvailable = container.decodeLenient(
            Bool.self, forKey: .knowledgeGraphAvailable)
        buildRun = container.decodeLenient(NucleicBuildRunFacet.self, forKey: .buildRun)
        autoShipBranch = container.decodeLenient(String.self, forKey: .autoShipBranch)
    }
}

extension KeyedDecodingContainer {
    fileprivate func decodeLenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}
