import Foundation

// SessionStatus and TurnDisposition moved to NucleicProtocol/CoreIdentifiers.swift (shared
// with the iOS client). The event-driven `transition(_:on:)` state machine stays here.

extension SessionStatus {
    /// Pure state-machine transition from an ingested event (RUNTIME §2). Terminal
    /// states are sticky within a run — a fresh `start`/`resume` resets status
    /// explicitly rather than relying on an event to un-terminal it.
    public static func transition(_ current: SessionStatus, on kind: AgentEvent.Kind) -> SessionStatus {
        if current.isTerminal { return current }
        switch kind {
        case .sessionStarted:
            return .running
        case .approvalRequested:
            return .awaitingApproval
        case .approvalResolved:
            return .running
        case .turnCompleted:
            return .awaitingInput
        case .runFinished(let finished):
            switch finished.outcome {
            case .completed, .maxTurns: return .finished
            case .interrupted: return .interrupted
            case .errored: return .error
            }
        case .error(let err):
            return err.recoverable ? current : .error
        case .usage, .rateLimit, .codexUsage, .note:
            // Pure telemetry / injected log lines — never change the lifecycle state.
            return current
        case .stepStarted, .stepCompleted:
            // A4 step markers are runtime bookkeeping; a pause ends the run without a terminal
            // event, and the host, not this transition, decides what a paused session shows.
            return current
        case .userText:
            // The user submitted a turn; the agent is about to work.
            return .running
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta,
             .toolCallCompleted, .toolResult, .fileChange, .raw:
            // Any work event implies the agent is running (also covers resuming from
            // awaitingInput/awaitingApproval if a stray event arrives).
            return .running
        }
    }
}

/// One agent run. Metadata mirror of the `session` table (RUNTIME §4); event
/// bodies live in the JSONL transcript, not here.
public struct Session: Identifiable, Sendable, Codable, Equatable {
    public let id: SessionID
    public let projectID: ProjectID
    /// The backend currently driving this chat. Chats normally keep their creation-time backend,
    /// but an accepted Context Switch replaces it between turns. The setter stays private so the
    /// controller remains the session's single writer; ``setBackendFromController(_:)`` is the
    /// deliberately narrow mutation seam used by `SessionController.switchEngine`.
    public private(set) var backend: BackendID
    public var backendSessionID: String?
    public var title: String
    public var status: SessionStatus
    public var worktreePath: String?
    public var branch: String?
    public var baseSHA: String?
    /// The branch this session merges into and **releases its locks against** — its release
    /// target + update-on-grant source (LOCKING §3, §4.4). A project branch ("dev") for a
    /// top-level session, or a parent session's branch ("nucleic/<slug>") for a nested child.
    /// Cascade rewrites it to the grandparent. For a worktree-less session it is the branch it
    /// edits — "landing in the parent" means committing to that branch.
    public var parentRef: String?
    /// The top-level project branch this session's lineage flows to — its **lock domain**
    /// (LOCKING §2). All sessions sharing a `rootRef` contend on files; different roots don't.
    /// Invariant under cascade (a child re-targets `parentRef`, never `rootRef`).
    public var rootRef: String?
    /// Set when `parentRef` is another session's branch — the parent session's id. Drives the
    /// dependency tree and cascade (LOCKING §5). nil when the parent is a project branch.
    public var parentSessionID: SessionID?
    /// Set when this session was spawned as a *worker* by another session's MCP `nucleic_worker`
    /// tool (Orchestra) — the value is the spawning (parent) session's id. Distinct from
    /// `parentSessionID`, which also marks ordinary nested forks and is `nil` for nvrsion sessions:
    /// this field means *only* "machine-spawned worker of session X". Drives hiding the worker from
    /// the sidebar and listing it under its parent's Workers panel. `nil` for a user-started chat.
    public var spawnedBySessionID: SessionID?
    /// The *root* of this worker's spawn lineage — the top-level (user-started) chat every worker
    /// in the tree ultimately descends from. A worker may itself spawn workers (Orchestra
    /// nesting): `spawnedBySessionID` records the *direct* spawner, while this records the topmost
    /// supervisor, so the whole descendant tree — however deep — rolls up under the one root chat's
    /// Workers panel and tag. Set at spawn by inheriting the parent's root (or, for a direct
    /// worker of a top-level chat, the parent's id). For a direct worker it equals
    /// `spawnedBySessionID`; for a deeper worker the two diverge. `nil` iff `spawnedBySessionID` is
    /// (a user-started chat is its own root, not a worker). Never `nil` while `spawnedBySessionID`
    /// is set. Both ride the wire as `workerParentSessionID`/`workerRootSessionID`, so a peer-owned
    /// worker's mirrored `Session` carries them too (`AppStore.remoteSession(from:)`).
    public var rootSpawnedBySessionID: SessionID?
    /// Placement inside an Orchestra delegation-plan sequence. Nil for ordinary workers and chats.
    /// Kept on the worker session (rather than only in the supervisor's tool result) so the
    /// Workers panel can render durable connected chains after a relaunch.
    public var orchestraSequence: OrchestraSequencePlacement?
    /// Placement inside an independent Orchestra delegation-plan batch. Nil for ordinary workers,
    /// direct worker spawns, and sequence steps.
    public var orchestraBatch: OrchestraBatchPlacement?
    /// The exact task label an Orchestra worker was dispatched with, recorded at spawn and never
    /// rewritten. It is the worker's identity: `AppStore.rebindOrchestraWorker` re-binds a
    /// persisted worker chat only when the incoming `task` matches this, so a supervisor cannot
    /// recycle a worker's accumulated context for a second, merely-related task (LOCKING §11.6).
    /// Persisted rather than derived from `title` because the title is a display concern the user
    /// may edit, while this is a contract. `nil` for user-started chats and non-Orchestra sessions.
    public var orchestraTask: String?
    /// Model alias or full id passed via `--model` (nil = CLI default).
    public var model: String?
    /// Reasoning effort passed via `--effort` (low/medium/high/xhigh/max; nil = default).
    public var effort: String?
    /// Intelligence-routing provenance: the classified purpose (`PromptPurpose` raw value)
    /// the router picked `model`/`effort` from. `nil` when the user chose manually — the
    /// three `routed*` fields travel together and exist purely for transparency (session
    /// info's "why this model" note); they never influence a run.
    public var routedPurpose: String?
    /// The Intelligence slider level (`IntelligenceLevel` raw value) behind the routed pick.
    public var routedLevel: Int?
    /// The router's human-readable one-liner ("Backend implementation · Deep — …").
    public var routedReason: String?
    /// Per-chat opt-out for Context Switch offers. Unlike an identity-specific decline cooldown,
    /// this is durable and suppresses every future offer for the chat until explicitly cleared.
    public var contextSwitchMuted: Bool
    /// Handover brief written by the outgoing agent of an accepted Context Switch, held until the
    /// user's next message. An accepted switch swaps the engine and stops: nothing runs, and the
    /// brief never enters the transcript. `SessionController.startConversationalTurn` folds this
    /// into the backend-bound prompt of the next turn and clears it. Durable so quitting between
    /// the switch and that message doesn't leave the new model with no context.
    public var pendingHandover: String?
    public var lastSeq: UInt64
    /// Monotonic count of transcript reverts (undo) this session has performed. Bumped by
    /// `SessionController.revert` alongside the seq-counter reset and stamped into the
    /// transcript header, so devices holding a copy can tell "the transcript was rewritten and
    /// these seqs were reissued" apart from ordinary growth (SessionSummary.revertEpoch carries
    /// it on the wire; mirrors/caches heal on mismatch). 0 = never reverted.
    public var revertEpoch: UInt64
    public var transcriptPath: String
    public var nativeTranscriptPath: String?
    public var diffStat: DiffStat?
    public var ahead: Int?
    public var behind: Int?
    /// Auto-approval mode: use the selected backend's native classifier when available
    /// (Claude permission auto mode or Codex approval auto-review).
    public var auto: Bool
    /// Autoship mode: when the agent finishes its work (turn classified `.completed`),
    /// the session's branch is squash-merged into the project's default branch via the
    /// merge queue. Implies `auto` (an agent can't ship if every tool call blocks on a
    /// human). A merge *conflict* no longer clears this flag — autoship stays armed and the
    /// conflict is surfaced via `autoShipConflict` (so it retries on the next merge). A hard
    /// merge *error* still disables autoship via `autoShipFailed`.
    public var autoShip: Bool
    /// Claude's fast mode for this chat: up to 2.5x faster at a higher price. Read at each launch, so a
    /// change applies from the next turn, and inherited by every worker the chat spawns. A stored
    /// preference: it stays set on a chat whose current model has no fast tier (see `FastMode`).
    public var fastMode: Bool
    /// Per-session override for where autoship sends this session's work: a branch name to merge
    /// into, or `ShipDestination.pushToken` to push this session's own branch to its default
    /// upstream instead of merging. `nil` → inherit the project's `resolvedAutoShipBranch` (which
    /// itself defaults to the project root repo's default branch). See `shipDestination(in:)`.
    public var shipBranch: String?
    public var favorite: Bool
    public var archived: Bool
    /// When this session was archived, or nil while it's active. Set the moment a chat is
    /// archived and cleared on unarchive. Drives the archived-worktree cleanup sweep, which
    /// reclaims the worktree checkout once a chat has stayed archived past the configured
    /// interval — using a dedicated stamp rather than `updatedAt` (which bumps on unrelated
    /// activity) so the "archived for longer than X" test is exact.
    public var archivedAt: Date?
    /// Session transfer tombstone (mesh P5): the `HostID` of the Mac this session was moved to,
    /// set the instant the source durably tombstones (before sending `transferCommit`). A moved
    /// session is also `archived = true`, so it rides the existing archived read/sweep path — it
    /// is NOT a new `SessionStatus` case (which would break shipped iPhones' strict list decode).
    /// `nil` for a session that lives here.
    public var movedToDeviceID: String?
    /// When the session was moved away; nil unless `movedToDeviceID` is set.
    public var movedAt: Date?
    /// Session transfer provenance (mesh P5): the `HostID` of the Mac this session *arrived from*
    /// when it was transferred here, set by the importer at staging. Drives a subtle "Arrived from
    /// <Mac>" note on the destination. `nil` for a session created here.
    public var arrivedFromDeviceID: String?
    /// When the session arrived here; nil unless `arrivedFromDeviceID` is set.
    public var arrivedAt: Date?
    /// Whether the session arrived by resuscitation (AGENT_RESUSCITATION) rather than a
    /// cooperative transfer: the source was gone, so the destination says "Resuscitated from
    /// <Mac>" instead of "Arrived from". False unless `arrivedFromDeviceID` is set.
    public var arrivedByResuscitation: Bool
    /// Hydrangea (mesh work queue): the device this chat was dispatched from via the composer's
    /// "Hydrangea" run target. Non-nil ⇒ the session is *Hydrangea-managed* — between turns the owning
    /// host re-ranks the mesh and moves the session to a strictly better host when one opens
    /// (`HydrangeaNode`'s rebalance sweep), and the origin device itself is never a destination
    /// ("Hydrangea" means "anywhere on the mesh but the device it was issued from"). Carried across
    /// transfers so the new owner keeps managing it. `nil` for an ordinary session.
    public var hydrangeaOriginDeviceID: String?
    /// The chat reached a completed state (see `SessionSummary.isCompleted`) that the
    /// local user hasn't opened yet — drives the sidebar's "unread" dot. Set when a
    /// turn finishes while the chat isn't the open one; cleared when the user opens it.
    public var unseenCompletion: Bool
    /// When the user acknowledged the current completed state by having this chat open.
    /// The sidebar keeps an acknowledged Done row outside a collapsed project's fold for a
    /// short grace period measured from this stamp. Nil while completion is unseen, while a
    /// turn is active, and for sessions created before acknowledgement timing was tracked.
    public var completionAcknowledgedAt: Date?
    /// Whether the most recent thing to happen in this session was a *successful*
    /// autoship merge (the merge-queue's "merged" note). Set/cleared by the event
    /// pipeline as transcript events arrive; drives the sidebar's shipped-package icon.
    /// A later user message, agent turn, or even a subsequent failed/conflict autoship
    /// note clears it — the marker tracks the latest outcome, not merely that autoship
    /// ran. See `NoteEvent.autoshipShipped`.
    public var lastEventWasAutoship: Bool
    /// Whether autoship disabled itself on a failure (merge conflict or merge error)
    /// and the user hasn't yet seen the failure — drives a distinct "autoship needs
    /// attention" sidebar icon. Sticky (unlike `lastEventWasAutoship`): set when the
    /// merge queue aborts and turns autoship off, cleared when the user re-enables
    /// autoship or opens the chat (seeing the failure note in the transcript). A clean
    /// user-initiated toggle-off does *not* set it.
    public var autoShipFailed: Bool
    /// Whether an autoship merge hit a *conflict* while autoship stayed ARMED — a sticky
    /// "needs attention" marker, distinct from `autoShipFailed` (which disarms on a hard
    /// error). Set when the merge queue reports a conflict; the branch is left intact and
    /// autoship keeps trying. Cleared when the work finally lands (the queue's next merge or
    /// the agent's own merge, observed in-container) or when the user re-arms autoship. Drives
    /// the same sidebar "needs attention" icon as `autoShipFailed`, but never implies "off".
    public var autoShipConflict: Bool
    /// The GitHub pull request opened for this session's work, if any (`AppStore.openPullRequest`).
    /// Set once the PR is created; never cleared automatically (a merged/closed PR still shows its
    /// link). `nil` for a session that hasn't opened a PR.
    public var pullRequestURL: String?
    /// The opened PR's number, when known. `nil` on a `gh`-CLI fallback create (no structured
    /// response) even though `pullRequestURL` is set.
    public var pullRequestNumber: Int?
    /// The base branch the PR targets, recorded alongside the URL so the UI can show it without
    /// re-deriving `shipDestination(in:)` (which may have since changed).
    public var pullRequestBase: String?
    /// The pull request this chat was *opened for*, when it was — "New Chat → Review This PR" and
    /// "Address in chat…" both hand the chat a `PullRequestHandoff`, and this is where it's kept
    /// once the opening message has been sent. Distinct from `pullRequestNumber`, which records a
    /// PR this chat's own work *opened*: a review chat has a handoff and no PR of its own, and a
    /// working chat is usually the reverse.
    ///
    /// Persisted because it is read on every turn, not just the first: it gates the review tool and
    /// supplies the per-turn system-prompt paragraph telling the agent what this chat is for.
    /// `nil` for an ordinary chat.
    public var pullRequestHandoff: PullRequestHandoff?
    /// Cached model-generated summary so it isn't regenerated on every open.
    public var summary: String?
    /// Cached search keywords for the session index — the chat's title distilled into a
    /// handful of concrete terms (files, components, features, error text) by the
    /// intelligence provider, so a sidebar search matches on more than the literal title.
    /// Comma-joined and persisted so it survives relaunch (the AFM queue only re-extracts
    /// when it's missing or the chat's work changes). `nil` = not yet extracted, `""` =
    /// extracted but nothing distinct — the same nil/empty convention `summary` uses.
    public var keywords: String?
    /// How the last turn ended (asking vs. done), refining `.awaitingInput` for the
    /// sidebar. `nil` until the Intelligence provider classifies the turn; cleared
    /// when a new turn starts. See `TurnDisposition`.
    public var lastTurnDisposition: TurnDisposition?
    /// A newline-joined summary of the follow-up message(s) the user submitted while a turn was
    /// still in flight, held by the `SessionController` to send the instant the current turn
    /// finishes. `nil` = nothing queued. Purely transient live state — never persisted (no
    /// `SessionRow` column), so it resets to `nil` on reload. Retained as a plain string for the
    /// wire `SessionSummary` / iOS remote; the macOS composer drives its per-message queued
    /// indicator off `queuedMessages` instead.
    public var queuedMessage: String?
    /// The follow-up messages the user queued while a turn was in flight, held per-message so the
    /// composer can show and cancel each one (with its attachments) individually. They still send
    /// as a single combined turn when the current one finishes. Transient like `queuedMessage` —
    /// never persisted, resets on reload.
    public var queuedMessages: [QueuedMessage]
    /// When the local user last submitted a message in this chat. Drives the sidebar's
    /// session ordering (most-recently-messaged first), distinct from `updatedAt`, which
    /// bumps on *any* activity (agent output, diff refresh, autoship notes). `nil` for a
    /// chat that's never received a user message (and for sessions created before this
    /// was tracked — they fall back to `updatedAt` when sorting).
    public var lastUserMessageAt: Date?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: SessionID,
        projectID: ProjectID,
        backend: BackendID,
        backendSessionID: String? = nil,
        title: String,
        status: SessionStatus = .idle,
        worktreePath: String? = nil,
        branch: String? = nil,
        baseSHA: String? = nil,
        parentRef: String? = nil,
        rootRef: String? = nil,
        parentSessionID: SessionID? = nil,
        spawnedBySessionID: SessionID? = nil,
        rootSpawnedBySessionID: SessionID? = nil,
        orchestraSequence: OrchestraSequencePlacement? = nil,
        orchestraBatch: OrchestraBatchPlacement? = nil,
        orchestraTask: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        routedPurpose: String? = nil,
        routedLevel: Int? = nil,
        routedReason: String? = nil,
        contextSwitchMuted: Bool = false,
        pendingHandover: String? = nil,
        lastSeq: UInt64 = 0,
        revertEpoch: UInt64 = 0,
        transcriptPath: String,
        nativeTranscriptPath: String? = nil,
        diffStat: DiffStat? = nil,
        ahead: Int? = nil,
        behind: Int? = nil,
        auto: Bool = false,
        autoShip: Bool = false,
        fastMode: Bool = false,
        shipBranch: String? = nil,
        favorite: Bool = false,
        archived: Bool = false,
        archivedAt: Date? = nil,
        movedToDeviceID: String? = nil,
        movedAt: Date? = nil,
        arrivedFromDeviceID: String? = nil,
        arrivedAt: Date? = nil,
        arrivedByResuscitation: Bool = false,
        hydrangeaOriginDeviceID: String? = nil,
        unseenCompletion: Bool = false,
        completionAcknowledgedAt: Date? = nil,
        lastEventWasAutoship: Bool = false,
        autoShipFailed: Bool = false,
        autoShipConflict: Bool = false,
        pullRequestURL: String? = nil,
        pullRequestNumber: Int? = nil,
        pullRequestBase: String? = nil,
        pullRequestHandoff: PullRequestHandoff? = nil,
        summary: String? = nil,
        keywords: String? = nil,
        lastTurnDisposition: TurnDisposition? = nil,
        queuedMessage: String? = nil,
        queuedMessages: [QueuedMessage] = [],
        lastUserMessageAt: Date? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.projectID = projectID
        self.backend = backend
        self.backendSessionID = backendSessionID
        self.title = title
        self.status = status
        self.worktreePath = worktreePath
        self.branch = branch
        self.baseSHA = baseSHA
        self.parentRef = parentRef
        self.rootRef = rootRef
        self.parentSessionID = parentSessionID
        self.spawnedBySessionID = spawnedBySessionID
        self.rootSpawnedBySessionID = rootSpawnedBySessionID
        self.orchestraSequence = orchestraSequence
        self.orchestraBatch = orchestraBatch
        self.orchestraTask = orchestraTask
        self.model = model
        self.effort = effort
        self.routedPurpose = routedPurpose
        self.routedLevel = routedLevel
        self.routedReason = routedReason
        self.contextSwitchMuted = contextSwitchMuted
        self.pendingHandover = pendingHandover
        self.lastSeq = lastSeq
        self.revertEpoch = revertEpoch
        self.transcriptPath = transcriptPath
        self.nativeTranscriptPath = nativeTranscriptPath
        self.diffStat = diffStat
        self.ahead = ahead
        self.behind = behind
        self.auto = auto
        self.autoShip = autoShip
        self.fastMode = fastMode
        self.shipBranch = shipBranch
        self.favorite = favorite
        self.archived = archived
        self.archivedAt = archivedAt
        self.movedToDeviceID = movedToDeviceID
        self.movedAt = movedAt
        self.arrivedFromDeviceID = arrivedFromDeviceID
        self.arrivedAt = arrivedAt
        self.arrivedByResuscitation = arrivedByResuscitation
        self.hydrangeaOriginDeviceID = hydrangeaOriginDeviceID
        self.unseenCompletion = unseenCompletion
        self.completionAcknowledgedAt = completionAcknowledgedAt
        self.lastEventWasAutoship = lastEventWasAutoship
        self.autoShipFailed = autoShipFailed
        self.autoShipConflict = autoShipConflict
        self.pullRequestURL = pullRequestURL
        self.pullRequestNumber = pullRequestNumber
        self.pullRequestBase = pullRequestBase
        self.pullRequestHandoff = pullRequestHandoff
        self.summary = summary
        self.keywords = keywords
        self.lastTurnDisposition = lastTurnDisposition
        self.queuedMessage = queuedMessage
        self.queuedMessages = queuedMessages
        self.lastUserMessageAt = lastUserMessageAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension Session {
    /// Controller-only backend mutation seam. Internal rather than public so callers outside
    /// NucleicCore cannot change a live chat's harness without the controller's shutdown/reset
    /// protocol.
    mutating func setBackendFromController(_ backend: BackendID) {
        self.backend = backend
    }
}

extension Session {
    /// Whether the chat's work is **Done** — a finished run, or an interactive chat whose
    /// last turn was classified `.completed` (by the agent or the user's "Mark Done").
    /// The persisted-record mirror of ``SessionSummary/isCompleted`` (the property behind
    /// the sidebar's "Done" label), for callers that hold a `Session` rather than a live
    /// summary — e.g. the archived-worktree cleanup sweep, which must not reclaim the
    /// checkout of a chat that was archived mid-conversation.
    public var isCompleted: Bool {
        switch status {
        case .finished: return true
        case .awaitingInput: return lastTurnDisposition == .completed
        default: return false
        }
    }

    /// What shipping this session does: merge its work into a branch, or push its own branch to
    /// its default upstream (`ShipDestination`). Resolves the per-session override (`shipBranch`)
    /// first, then the project-wide `autoShipBranch`, then the legacy default — the branch this
    /// session forked from (`parentRef`), falling back to the project's `defaultBranch`. Both
    /// overrides default to nil, so out of the box this is `.merge` into the project root repo's
    /// default branch (and, for a nested child, its parent branch). A level holding
    /// `ShipDestination.pushToken` resolves to `.push`.
    public func shipDestination(in project: Project) -> ShipDestination {
        if let stored = storedShipOverride { return ShipDestination(stored: stored) }
        if let projectBranch = project.autoShipBranch {
            return ShipDestination(stored: projectBranch.value)
        }
        return .merge(parentRef.map { GitRef($0) } ?? project.defaultBranch)
    }

    /// The branch this session's work is *measured against* — its merge destination, and in push
    /// mode the branch it would still merge into (a pull request's base, the unmerged-files
    /// footprint, update-on-grant). Same precedence as `shipDestination(in:)` with push tokens
    /// skipped at every level, so a push-configured session still has a real branch to compare to.
    public func shipBaseBranch(in project: Project) -> GitRef {
        if let stored = storedShipOverride, let branch = ShipDestination(stored: stored).branch {
            return branch
        }
        if let projectBranch = project.autoShipBranch,
           let branch = ShipDestination(stored: projectBranch.value).branch {
            return branch
        }
        return parentRef.map { GitRef($0) } ?? project.defaultBranch
    }

    /// The per-session destination override as stored, or nil when blank (inherit the project).
    private var storedShipOverride: String? {
        guard let trimmed = shipBranch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

extension Session {
    /// Every branch name that ties this chat to a pull request's head: the branch it is standing
    /// on and, when it ships somewhere other than the project default, the branch it merges into.
    /// Blank names are dropped — they'd match the many sessions that have no branch at all.
    public var pullRequestLinkBranches: [String] {
        [branch, shipBranch]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
    }

    /// Every pull-request number this chat claims: the PR its own work opened, and the PR it was
    /// opened *for*. In that order — a chat that opened a PR is primarily about that PR, even if
    /// it also started life reviewing another one.
    public var pullRequestLinkNumbers: [Int] {
        var numbers: [Int] = []
        if let pullRequestNumber { numbers.append(pullRequestNumber) }
        if let pullRequestHandoff, !numbers.contains(pullRequestHandoff.number) {
            numbers.append(pullRequestHandoff.number)
        }
        return numbers
    }
}
