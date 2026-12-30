import Foundation
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaTransfer
import HydrangeaProtocol
import HydrangeaPluginClaude

/// The agent half of the Hydrangea trace's ingest (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7):
/// the step-relevant agent events every session controller records, handed to one process-wide
/// listener as `HydrangeaTraceAgentSignal`s. The node's trace installs the listener (AppStore) when
/// it is enabled; with none installed `emit` costs one lock and returns. The handler runs on the
/// controller's executor and must not block (the trace's ingest is a nonisolated yield).
public enum SessionTraceTap {
    public typealias Handler = @Sendable (SessionID, HydrangeaTraceAgentSignal, Date) -> Void

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: Handler?
        func set(_ handler: Handler?) { lock.withLock { self.handler = handler } }
        func get() -> Handler? { lock.withLock { handler } }
    }

    private static let box = Box()

    public static func install(_ handler: Handler?) { box.set(handler) }

    static var isInstalled: Bool { box.get() != nil }

    static func emit(_ sessionID: SessionID, _ signal: HydrangeaTraceAgentSignal, at: Date) {
        box.get()?(sessionID, signal, at)
    }

    /// The signal an event contributes to the step clock, if any. `turnCompleted` is not one: the
    /// run's `runFinished` is the lifecycle boundary and the clock ends the turn on either, so
    /// forwarding both would record the turn's end twice.
    static func signal(for kind: AgentEvent.Kind) -> HydrangeaTraceAgentSignal? {
        switch kind {
        case .toolCallStarted(let call):
            .toolCallStarted(toolCallID: call.toolCallID, toolName: call.name)
        case .toolResult(let result):
            .toolResult(toolCallID: result.toolCallID, isError: result.isError)
        case .stepStarted(let started): .stepStarted(started)
        case .stepCompleted(let completed): .stepCompleted(completed)
        case .runFinished: .runFinished
        default: nil
        }
    }
}

/// Reads the project knowledge graph's digest, already rendered as briefing text. `nil` means the
/// digest could not be read this turn — the caller simply omits the section rather than blocking
/// the run on a store that isn't answering.
public typealias KnowledgeDigestProvider = @Sendable () async -> String?

/// The hub for ONE session and the **single writer** of its state (RUNTIME §1-2).
///
/// It consumes the backend's `AgentEvent` stream on one task, stamps each event
/// with a canonical session-wide `seq` via `TranscriptWriter`, derives the session
/// status, and fans the canonical events out to subscribers (UI, and later sync).
/// UI never touches the backend or git directly — it sends intents here
/// (`sendInput`, `respondToApproval`, `integrate`) and observes `snapshot`.
public actor SessionController {
    private var backend: any AgentBackend
    private let transcript: TranscriptWriter
    private let now: @Sendable () -> Date
    /// Conversational (chat) mode: each turn is its own single-shot run (the first
    /// via `start`, follow-ups via `resume(prompt:)` — the only reliable way to use
    /// the approval server, since Claude's streaming-input mode hangs alongside
    /// `--permission-prompt-tool`). A turn's terminal `runFinished` therefore means
    /// "awaiting the next message", not "session over". The session ends only on
    /// explicit `shutdown`/`discard`.
    private let conversational: Bool

    // Optional git wiring — present for real sessions, nil in pure pipeline tests.
    private let worktreeManager: (any WorktreeManaging)?
    private let project: Project?
    private let worktree: Worktree?
    /// Optional metadata sink (RUNTIME §2 step 3). Persistence is best-effort: a
    /// store failure never corrupts the canonical transcript or the live fan-out.
    private let metadataStore: (any SessionMetadataStore)?
    /// Optional Nucleic-managed worker spawner for Orchestra. The app supplies this so the
    /// backend's MCP tool can create ordinary observed Nucleic sessions for workers.
    private let orchestraWorkerSpawner: OrchestraWorkerSpawner?
    /// Optional Nucleic-managed **blocking** worker spawner. Supplied for every session; exposed as
    /// the `nucleic_worker` tool (blocking shape) only when this session is on a Nucleic Control
    /// project and is NOT an active Orchestra supervisor — see `activeBlockingWorkerSpawner`. Lets
    /// ordinary (non-Orchestra) sessions route their delegated work through observed Nucleic sessions too.
    private let blockingWorkerSpawner: OrchestraWorkerSpawner?
    /// Supervisor-side Orchestra plan handler — exposed as `nucleic_delegate_plan` while this session
    /// is an active supervisor. Takes the orchestrator's whole batched task list and spawns a worker
    /// per task. Supplied for every session; gated by `orchestraActive` like the spawner.
    private let orchestraPlanHandler: OrchestraPlanHandler?
    /// Supervisor-side Orchestra drive/reply handlers — exposed as `nucleic_supervise` /
    /// `nucleic_reply_to_worker` while this session is an active supervisor. Supplied for every
    /// session; gated by `orchestraActive` like `orchestraWorkerSpawner`.
    private let orchestraSuperviseHandler: OrchestraSuperviseHandler?
    private let orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler?
    private let orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler?
    /// Supervisor-side: change a LIVE worker's write scope or batch (`nucleic_update_worker`,
    /// LOCKING §11.5), so a worker refused an out-of-scope edit can be unblocked mid-run.
    private let orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler?
    /// Supervisor-side: read and maintain the write-scope ledger (`nucleic_scope_ledger`, LOCKING
    /// §11.8) — the structured record of which worker owns which files.
    private let orchestraLedgerHandler: OrchestraLedgerHandler?
    /// Worker-side Orchestra handler — exposed as `nucleic_ask_supervisor`. Supplied ONLY for a
    /// machine-spawned worker session, so its presence is what marks this run as a worker (it drives
    /// both the worker briefing and the tool). See `orchestraRole`.
    private let orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler?
    /// Mesh messaging tool bridge (mesh casting) — exposed as `nucleic_send_message` /
    /// `nucleic_subscribe_topic` on every run when supplied (the app supplies it only while the
    /// Settings toggle is on).
    private let meshMessagingHandlers: MeshMessagingHandlers?
    /// Monitor event delivery sink (mesh-independent) — exposed as `nucleic_monitor` on every run
    /// when supplied. The app supplies it unconditionally; the backend uses it to re-invoke this
    /// session as a fresh turn when an armed monitor fires. See `MonitorEventSink`.
    private let monitorEventSink: MonitorEventSink?
    /// Obsidian tool bridge. Nil means this session has no configured vault tools.
    private let obsidianWiring: ObsidianToolHandlers?
    /// Delivers `obsidian_watch` events back into this session as fresh turns.
    private let obsidianEventSink: MonitorEventSink?
    /// Project knowledge-graph tool bridge — exposed as `nucleic_knowledge_search` / `_get` /
    /// `_add` / `_edit` on every run when supplied. The app supplies it for any chat on a real,
    /// persisted project; a Scratch chat gets `nil` and sees none of the four tools.
    private let knowledgeHandlers: KnowledgeToolHandlers?
    /// Reads the project graph's digest for the environment briefing, rendered ready to append.
    /// Supplied alongside ``knowledgeHandlers``; returns `nil` when the digest can't be read, which
    /// simply omits the section for that turn.
    private let knowledgeDigestProvider: KnowledgeDigestProvider?
    /// Structured pull-request review bridge — exposed as `nucleic_pull_request_review` when
    /// supplied. The app supplies it only for a chat opened *for* a pull request; every other chat
    /// gets `nil` and never sees the tool.
    private let pullRequestReviewHandlers: PullRequestReviewHandlers?
    /// App-wide serialized Claude OAuth broker. Nil in tests and host-only configurations.
    private let claudeCredentialBroker: ClaudeCredentialBroker?
    /// Per-turn MCP import/registry/placement resolver. Nil keeps pure pipeline tests and callers
    /// without AppStore wiring on the historical no-user-MCP path.
    private let mcpLaunchResolver: (any MCPLaunchResolving)?
    /// Shared sandbox lifecycle owner used only for the quick container-local runtime preflight.
    private let containerManager: ContainerManager?

    private(set) var session: Session
    private var pendingApprovals: [ApprovalID: ApprovalRequest] = [:]
    /// Live "command looks hung" alerts, oldest first — raised by a stall note and retired by
    /// its resolution note (see `ProcessStallNote`). Surfaced through ``Snapshot`` so the composer
    /// can present the alert as a popup beside the send button, exactly like a permission request,
    /// rather than as a button buried in the transcript.
    ///
    /// Deliberately fed only from live ``ingest`` — never from `initialHistory`. A stall belongs to
    /// a process in *this* process's flight; replaying a resumed session's transcript would
    /// otherwise resurrect an alert whose command died with the app that ran it, leaving a popup
    /// whose Kill button has nothing to reap.
    private var activeStalls: [ProcessStallNote] = []
    private var history: [AgentEvent] = []
    private var subscribers: [UUID: AsyncStream<AgentEvent>.Continuation] = [:]
    /// Fan-out for a *private* turn (see ``beginPrivateTurn``) — a machine-driven turn whose prose
    /// must never reach the transcript. These subscribers see the turn's events verbatim; the
    /// canonical pipeline sees only the parts that are safe to record.
    private var privateRunSubscribers: [UUID: AsyncStream<AgentEvent>.Continuation] = [:]
    /// True from the moment a private turn is submitted until its terminal event (or the close of
    /// its run). While set, ``ingest`` diverts the turn's prose to `privateRunSubscribers` instead
    /// of appending it to the canonical record.
    private var privateRun = false
    private var runTask: Task<Void, Never>?
    /// Callers that care about the turn boundary rather than backend-stream teardown. Some harnesses
    /// emit `runFinished(.interrupted)` before their transport/process stream actually closes; an
    /// Orchestra worker waiting on `join()` would remain "running" throughout that tail even though
    /// the canonical session outcome was already terminal.
    private var turnEndWaiters: [UUID: CheckedContinuation<RunFinished?, Never>] = [:]
    /// History boundary for the currently consuming backend stream. An Orchestra worker's `join`
    /// uses it to ignore terminal events from earlier turns when that persisted worker is re-bound.
    private var currentRunHistoryStart = 0
    /// Set when a worker's background wait (``joinSettled(onBackgroundWait:)``) must stop following
    /// the session's watches: the supervisor's run ended, or the user stopped the watches by hand.
    /// Either way no further turn is coming, so the parked join must settle on what it already has
    /// rather than wait for a re-invocation that will never happen.
    private var workerWaitAbandoned = false
    /// True while this actor is awaiting the shared credential broker before spawning a turn.
    /// Actor reentrancy means a second message can arrive during that await; it joins the ordinary
    /// pending queue instead of starting a second process with stale credentials.
    private var preparingTurn = false
    /// Round 6j (A6i-1, H3-D194): set by `holdInputUntilStart()` for a chat created without its first turn whose first
    /// turn must be a given prompt (the carried prompt of "Restart in ‹Project›"); while set, conversational input is
    /// queued as during a running turn. `start(prompt:)` clears it, so that prompt is the first turn and the queue follows.
    private var holdingInputUntilStart = false
    /// Set by `containerSpec` when this turn's session home failed the directory check
    /// (`ClaudeSessionHomeScrub.verifiedHome`) or a re-check before a host-side step: the turn is
    /// refused, not run on the host. Read in one place, `preparedContainerSpec`, which decides
    /// `.refused` from it and resets it before each `containerSpec` call.
    private var sessionHomeRefusalForTurn: SessionHomeRefusal?
    /// The fixed notice for a settings key the scrub removed that switches the endpoint or the
    /// credential source, handed from `containerSpec` (synchronous) to `preparedContainerSpec`,
    /// which adds it to the transcript.
    private var sessionHomeNoticeForTurn: String?
    /// Holds the controller quiescent across an old backend's asynchronous shutdown and the
    /// session-field rewrite. AppStore stashes composer sends during this interval; direct sends
    /// are rejected rather than leaking into `pendingQueue` and reaching the wrong harness.
    private var switchingEngine = false
    private var userTurnCount = 0
    /// Conversational follow-ups that arrived while the previous turn's run was still
    /// closing (its terminal event already flipped us to `awaitingInput`, but the backend
    /// stream hadn't finished, so `runTask` was still set). Held here and sent — coalesced
    /// into a single combined turn — the instant the current run finishes; never dropped.
    /// Kept as discrete items (not one merged input) so the composer can show and cancel each
    /// queued message individually. `input` is the agent-facing text (attachment paths already
    /// folded in); `display` is the original text + attachments for the composer's indicator.
    private var pendingQueue: [(input: AgentInput, display: QueuedMessage, silent: Bool)] = []
    /// True once this run's terminal event has arrived, even if its stream is still closing. A
    /// queue appearing in that close window needs no interruption — it is already about to drain.
    private var currentRunFinished = false
    /// True between a turn ending on a queued edit lock and its recovery turn beginning. Lock
    /// reconciliation reads this to preserve locks acquired earlier in the same logical edit
    /// sequence; ordinary `nucleic_monitor` waits leave it false.
    private var lockWaitRecoveryActive = false
    /// Set while the queue's Interrupt action is stopping the current turn. The backend still
    /// reports the ordinary `.interrupted` lifecycle outcome; the controller annotates that one
    /// terminal event so transcript surfaces can distinguish this intent from the standalone Stop.
    private var interruptingToSendQueuedMessages = false
    /// Latest in-place engine-swap divider in the canonical transcript. Native resume state after
    /// this point belongs to the current backend, so undo may retain the divider but not cross it.
    private var latestContextSwitchDividerSeq: UInt64?

    public init(
        session: Session,
        backend: any AgentBackend,
        transcript: TranscriptWriter,
        worktreeManager: (any WorktreeManaging)? = nil,
        project: Project? = nil,
        worktree: Worktree? = nil,
        metadataStore: (any SessionMetadataStore)? = nil,
        conversational: Bool = false,
        orchestraWorkerSpawner: OrchestraWorkerSpawner? = nil,
        blockingWorkerSpawner: OrchestraWorkerSpawner? = nil,
        orchestraPlanHandler: OrchestraPlanHandler? = nil,
        orchestraSuperviseHandler: OrchestraSuperviseHandler? = nil,
        orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler? = nil,
        orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler? = nil,
        orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler? = nil,
        orchestraLedgerHandler: OrchestraLedgerHandler? = nil,
        orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler? = nil,
        meshMessagingHandlers: MeshMessagingHandlers? = nil,
        monitorEventSink: MonitorEventSink? = nil,
        obsidianWiring: ObsidianToolHandlers? = nil,
        obsidianEventSink: MonitorEventSink? = nil,
        knowledgeHandlers: KnowledgeToolHandlers? = nil,
        knowledgeDigestProvider: KnowledgeDigestProvider? = nil,
        pullRequestReviewHandlers: PullRequestReviewHandlers? = nil,
        claudeCredentialBroker: ClaudeCredentialBroker? = nil,
        mcpLaunchResolver: (any MCPLaunchResolving)? = nil,
        containerManager: ContainerManager? = nil,
        initialHistory: [AgentEvent] = [],
        initialPendingApprovals: [ApprovalRequest] = [],
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.session = session
        self.backend = backend
        self.transcript = transcript
        self.worktreeManager = worktreeManager
        self.project = project
        self.worktree = worktree
        self.metadataStore = metadataStore
        self.conversational = conversational
        self.orchestraWorkerSpawner = orchestraWorkerSpawner
        self.blockingWorkerSpawner = blockingWorkerSpawner
        self.orchestraPlanHandler = orchestraPlanHandler
        self.orchestraSuperviseHandler = orchestraSuperviseHandler
        self.orchestraReplyToWorkerHandler = orchestraReplyToWorkerHandler
        self.orchestraArchiveSubsessionHandler = orchestraArchiveSubsessionHandler
        self.orchestraUpdateWorkerHandler = orchestraUpdateWorkerHandler
        self.orchestraLedgerHandler = orchestraLedgerHandler
        self.orchestraAskSupervisorHandler = orchestraAskSupervisorHandler
        self.meshMessagingHandlers = meshMessagingHandlers
        self.monitorEventSink = monitorEventSink
        self.obsidianWiring = obsidianWiring
        self.obsidianEventSink = obsidianEventSink
        self.knowledgeHandlers = knowledgeHandlers
        self.knowledgeDigestProvider = knowledgeDigestProvider
        self.pullRequestReviewHandlers = pullRequestReviewHandlers
        self.claudeCredentialBroker = claudeCredentialBroker
        self.mcpLaunchResolver = mcpLaunchResolver
        self.containerManager = containerManager
        self.history = initialHistory  // replayed transcript for a resumed session
        self.latestContextSwitchDividerSeq = initialHistory.last(
            where: Self.isContextSwitchDivider)?.seq
        self.userTurnCount = initialHistory.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        self.pendingApprovals = Dictionary(
            uniqueKeysWithValues: initialPendingApprovals.map { ($0.id, $0) })
        self.now = now
    }

    // MARK: - Observation

    /// A point-in-time view for the UI / sync summary list.
    public struct Snapshot: Sendable, Equatable {
        public let session: Session
        public let pendingApprovals: [ApprovalRequest]
        /// Live platform-command hang alerts awaiting a Kill / Keep-waiting answer, oldest first.
        public let activeStalls: [ProcessStallNote]
        /// True only in the controller's safe between-turn window. `Session.status` alone is not
        /// enough: a terminal event sets `awaitingInput` while the backend stream can still be
        /// unwinding, or a queued follow-up can already be preparing its next run.
        public let isBetweenTurns: Bool
        /// Canonical visible user turns ingested so far. Context Switch cooldowns count these
        /// rather than transcript seqs (which include agent/tool events and can reset on revert).
        public let userTurnCount: UInt64

        public init(
            session: Session,
            pendingApprovals: [ApprovalRequest],
            activeStalls: [ProcessStallNote] = [],
            isBetweenTurns: Bool = false,
            userTurnCount: UInt64 = 0
        ) {
            self.session = session
            self.pendingApprovals = pendingApprovals
            self.activeStalls = activeStalls
            self.isBetweenTurns = isBetweenTurns
            self.userTurnCount = userTurnCount
        }
    }

    /// A rejected in-place engine transition. Explicit cases keep the between-turn contract
    /// testable and give the eventual offer UI stable failure reasons.
    public enum EngineSwitchError: Error, Sendable, Equatable {
        case runInFlight
        case turnPreparationInProgress
        case queuedInput
        case pendingApproval
        case terminalSession
        case engineSwitchInProgress
        case notConversational
        case nativeSessionStillAttached
    }

    public var snapshot: Snapshot {
        Snapshot(
            session: session,
            pendingApprovals: pendingApprovals.values.sorted { $0.createdAt < $1.createdAt },
            activeStalls: activeStalls,
            isBetweenTurns: runTask == nil && !preparingTurn && !switchingEngine
                && pendingQueue.isEmpty,
            userTurnCount: UInt64(max(0, userTurnCount)))
    }

    /// Canonical events appended so far — replayed into a newly opened transcript
    /// view before attaching the live `subscribe()` stream (RUNTIME §6.2).
    public func transcriptSoFar() -> [AgentEvent] { history }

    /// Where a mesh transcript fetch of this session stops: `history`'s length and tip at the
    /// moment the fetch began, and the revert epoch they belong to. Read without keeping the
    /// array, so the fetch never holds `history` (see ``lastTurnSoFar()``: a second reference makes
    /// every `history.append` copy the whole transcript).
    public struct TranscriptFetchPoint: Sendable, Equatable {
        public let count: Int
        public let tipSeq: UInt64?
        public let revertEpoch: UInt64
    }

    public func transcriptFetchPoint() -> TranscriptFetchPoint {
        TranscriptFetchPoint(
            count: history.count, tipSeq: history.last?.seq, revertEpoch: session.revertEpoch)
    }

    /// Up to `limit` events of `history` inside `point`, copied out under the actor: the events
    /// the fetch's file read has not reached (not yet written, or written after it stopped).
    /// The first call locates the slice by seq (the first event after `afterSeq`, nil = from the
    /// start), scanning back from the fetch point; later calls resume at the returned `next`.
    /// `history` only grows between reverts, so an index stays valid until the epoch moves. Nil
    /// once a revert replaced `history` since `point`: the fetch can no longer be served whole.
    public func transcriptFetchTail(
        resumingAt index: Int?, afterSeq: UInt64?, within point: TranscriptFetchPoint, limit: Int
    ) -> (events: [AgentEvent], next: Int)? {
        guard session.revertEpoch == point.revertEpoch, history.count >= point.count else {
            return nil
        }
        var start: Int
        if let index {
            start = index
        } else if let afterSeq {
            start = point.count
            while start > 0, history[start - 1].seq > afterSeq { start -= 1 }
        } else {
            start = 0
        }
        start = min(max(0, start), point.count)
        let end = min(point.count, start + max(1, limit))
        return (Array(history[start..<end]), end)
    }

    /// The latest turn's grounded signal, derived **inside** the actor.
    ///
    /// Exists so a caller that only wants the turn never has to hold the transcript array. A
    /// caller that does — `classifyDisposition` held one across the seconds-long on-device
    /// classification — keeps a second reference to `history`'s buffer alive, so every
    /// `history.append` during that window sees a non-unique buffer and copies the entire
    /// transcript (`swift_arrayInitWithCopy`) instead of appending in place: O(n) per ingested
    /// event, quadratic across a turn, on the main actor. Computing here keeps the borrow
    /// synchronous, so the buffer is uniquely referenced again the moment this returns.
    public func lastTurnSoFar() -> HeuristicSummary.Turn { HeuristicSummary.lastTurn(history) }

    /// A live fan-out of canonical events. Multiple subscribers are independent;
    /// each gets every event appended after it subscribes.
    ///
    /// Subscribing after the fan-out has already ended hands back an **already-finished**
    /// stream rather than a live one. Once `finishSubscribers()` has run, no further event
    /// will ever be yielded here — a stream left open in that state is not "quiet", it is a
    /// permanent park: `for await` on it never yields and never returns, so whatever consumes
    /// it (the UI projector, a mirror) hangs for the life of the process. Finishing up front
    /// gives a late subscriber the same ending an early one got.
    public func subscribe() -> AsyncStream<AgentEvent> {
        let id = UUID()
        let ended = fanoutFinished
        return AsyncStream { continuation in
            guard !ended else { return continuation.finish() }
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func removePrivateSubscriber(_ id: UUID) {
        privateRunSubscribers[id] = nil
    }

    /// Event kinds a private turn must not contribute to the canonical record: everything that
    /// carries, or reconstructs, what the agent actually said or did. They are handed to the
    /// private stream and dropped before `transcript.append`, so they never reach the JSONL, the
    /// in-memory `history`, a mirror, or the ordinary fan-out.
    ///
    /// Deliberately *not* listed: `usage`/`rateLimit`/`codexUsage` (the tokens were really spent —
    /// dropping them would silently falsify cost and quota accounting), lifecycle and error events
    /// (the session must still settle), approvals, and `fileChange` (the truth about the worktree
    /// is never suppressed, even though a private turn is prompted not to use tools).
    private static func isPrivate(_ kind: AgentEvent.Kind) -> Bool {
        switch kind {
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta,
            .toolCallCompleted, .toolResult, .raw:
            return true
        case .sessionStarted, .userText, .approvalRequested, .approvalResolved,
            .turnCompleted, .runFinished, .error, .note, .fileChange, .usage,
            .rateLimit, .codexUsage:
            return false
        case .stepStarted, .stepCompleted:
            return true  // A4 step markers name the turn's tool calls, like `toolCallStarted`
        }
    }

    /// Run one machine-driven turn whose prose never enters the transcript, returning a stream of
    /// the turn's events for the caller alone. Used by Context Switch to have the outgoing agent
    /// write a handover brief: the chat must look untouched, so the prompt is not echoed (as with
    /// any `echoToTranscript: false` send) *and* the reply is diverted here rather than appended.
    ///
    /// The stream is registered before the turn is submitted and returned from the same call, so
    /// there is no window in which a very fast backend finishes before the caller attaches — the
    /// race that a machine-injected turn plus a separate `subscribe()` would otherwise have.
    ///
    /// Throws if the controller is not between turns; the caller is expected to fall back to a
    /// composition strategy that needs no turn.
    public func beginPrivateTurn(_ input: AgentInput) async throws -> AsyncStream<AgentEvent> {
        guard !switchingEngine else { throw EngineSwitchError.engineSwitchInProgress }
        guard runTask == nil else { throw EngineSwitchError.runInFlight }
        guard !preparingTurn else { throw EngineSwitchError.turnPreparationInProgress }
        guard pendingQueue.isEmpty else { throw EngineSwitchError.queuedInput }
        guard !session.status.isTerminal else { throw EngineSwitchError.terminalSession }

        let id = UUID()
        var continuation: AsyncStream<AgentEvent>.Continuation!
        let stream = AsyncStream<AgentEvent> { continuation = $0 }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removePrivateSubscriber(id) }
        }
        privateRunSubscribers[id] = continuation
        privateRun = true
        do {
            try await sendInput(input, echoToTranscript: false)
        } catch {
            endPrivateRun()
            throw error
        }
        // `startConversationalTurn` can decline to start (terminal status, a turn that raced in).
        // `endPrivateRun` runs before `finishRun` clears `runTask`, so a still-set `privateRun`
        // with no run task means no turn was ever submitted — report that rather than handing
        // back a stream that will never yield.
        guard !privateRun || runTask != nil else {
            endPrivateRun()
            throw EngineSwitchError.runInFlight
        }
        return stream
    }

    /// Close out a private turn: stop diverting events and end the caller's stream. Idempotent —
    /// it runs at the turn's terminal event and again as `finishRun`'s safety net, so a backend
    /// stream that dies without one can never park the caller.
    private func endPrivateRun() {
        privateRun = false
        for continuation in privateRunSubscribers.values { continuation.finish() }
        privateRunSubscribers.removeAll()
    }

    /// Await the current run's completion. Ordinary sessions wait for the consume task and backend
    /// stream to finish. Orchestra workers instead return at their canonical terminal outcome: an
    /// interrupted worker is no longer in progress merely because its transport is slow to close,
    /// and its supervisor must be able to observe that failure and continue.
    public func join() async {
        if isOrchestraWorker, runTask != nil {
            _ = await waitForTurnEnd(afterHistoryCount: currentRunHistoryStart)
            return
        }
        await runTask?.value
    }

    /// Await a machine-spawned worker's run to **settle** — following it across every continuation a
    /// `nucleic_monitor` watch drives — and return the turn that settled it.
    ///
    /// A worker owns one autonomous turn, and normally that turn's end is its answer. A turn that
    /// ended with a watch still armed is the exception: the agent deliberately stopped in order to be
    /// re-invoked when the watch fires, and the thing it was waiting for lands in that *later* turn.
    /// Treating the first end as the worker's report would hand the supervisor an answer written
    /// before the work it describes — "done" while the build it is watching is still running — and,
    /// in a sequence, start the next step on that false premise. So the wait continues here: the
    /// worker is monitoring rather than done, and only a turn that ends with nothing armed settles it.
    ///
    /// `onBackgroundWait` fires each time the run parks on a watch, before this call re-parks, so the
    /// caller can say so on the supervisor's channel. Returns nil when the stream closed without a
    /// terminal event, the worker entered the terminal Error state, or the wait was abandoned
    /// (``cancelWorkerRun()``, ``stopBackgroundWatches()``) — the caller then reports whatever the
    /// transcript already holds.
    public func joinSettled(
        onBackgroundWait: @Sendable () async -> Void = {}
    ) async -> RunFinished? {
        workerWaitAbandoned = false
        var finished: RunFinished?
        if isOrchestraWorker, runTask != nil {
            finished = await waitForTurnEnd(afterHistoryCount: currentRunHistoryStart)
        } else {
            await runTask?.value
            finished = terminalOutcome(afterHistoryCount: currentRunHistoryStart)
        }
        while finished?.waitingOnBackground == true, !workerWaitAbandoned {
            // Captured before the callback suspends this actor, so a watch that fires and completes
            // its whole turn during that window is found in history rather than waited for twice.
            let resumeFrom = history.count
            await onBackgroundWait()
            if workerWaitAbandoned { break }
            finished = await waitForNextTurnEnd(afterHistoryCount: resumeFrom)
        }
        return finished
    }

    /// Stop following a worker's background wait and release the parked ``joinSettled(onBackgroundWait:)``.
    /// Sets the abandon flag *before* resuming so a waiter released here can never re-park.
    private func abandonWorkerWait() {
        workerWaitAbandoned = true
        resolveTurnEndWaiters(nil)
    }

    /// Cancel a spawned worker's run from the outside — its supervisor's turn ended, so nothing will
    /// read its report. Interrupts a live turn; a worker parked in a background wait has no turn to
    /// interrupt, so its watches are torn down and the wait released instead. Without that second
    /// half the worker would hold its concurrency slot until a watch nobody is waiting on happened
    /// to fire — or, for a persistent watch, forever.
    public func cancelWorkerRun() async {
        await backend.interrupt()
        guard runTask == nil else { return }
        _ = await backend.stopArmedMonitors()
        abandonWorkerWait()
    }

    /// Await the current turn's canonical terminal event, without requiring the backend stream to
    /// close. Returns `nil` when a worker enters Error or the stream closes without a terminal event
    /// (the same malformed-stream fallback `finishRun` already handles). `historyCount` closes the
    /// subscribe-after-start race: a very fast run may have finished before this actor is entered,
    /// in which case its replayed event is found directly in history.
    func waitForTurnEnd(afterHistoryCount historyCount: Int) async -> RunFinished? {
        if let finished = terminalOutcome(afterHistoryCount: historyCount) { return finished }
        // A non-recoverable error is itself a terminal worker outcome even when a malformed or
        // lingering backend never follows it with `runFinished`. Check before and during waiter
        // registration to close both sides of the error-before-subscribe race.
        if isOrchestraWorker, session.status == .error { return nil }
        guard runTask != nil else { return nil }

        let id = UUID()
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<RunFinished?, Never>) in
            // Re-check inside registration so an event cannot land between the first scan and
            // parking this continuation (all three operations serialize on this actor).
            if let finished = terminalOutcome(afterHistoryCount: historyCount) {
                continuation.resume(returning: finished)
            } else if isOrchestraWorker, session.status == .error {
                continuation.resume(returning: nil)
            } else if runTask == nil {
                continuation.resume(returning: nil)
            } else {
                turnEndWaiters[id] = continuation
            }
        }
    }

    /// Await the next canonical terminal event after `historyCount`, parking even when **no run is
    /// in flight**. That is exactly the shape a background wait needs and the one `waitForTurnEnd`
    /// refuses: the turn that armed the watch has already ended, and the run that answers it does
    /// not exist until the watch fires. Returns nil when the wait is abandoned
    /// (``abandonWorkerWait()``), the worker enters Error, or a later run's stream dies without a
    /// terminal event.
    private func waitForNextTurnEnd(afterHistoryCount historyCount: Int) async -> RunFinished? {
        if let finished = terminalOutcome(afterHistoryCount: historyCount) { return finished }
        if isOrchestraWorker, session.status == .error { return nil }
        if workerWaitAbandoned { return nil }

        let id = UUID()
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<RunFinished?, Never>) in
            // Re-check inside registration for the same reason as `waitForTurnEnd`: all three
            // operations serialize on this actor, so nothing can land between the scan and the park.
            if let finished = terminalOutcome(afterHistoryCount: historyCount) {
                continuation.resume(returning: finished)
            } else if isOrchestraWorker, session.status == .error {
                continuation.resume(returning: nil)
            } else if workerWaitAbandoned {
                continuation.resume(returning: nil)
            } else {
                turnEndWaiters[id] = continuation
            }
        }
    }

    private func terminalOutcome(afterHistoryCount historyCount: Int) -> RunFinished? {
        let start = min(max(0, historyCount), history.count)
        return history[start...].compactMap { event in
            if case .runFinished(let finished) = event.kind { return finished }
            return nil
        }.first
    }

    private func resolveTurnEndWaiters(_ finished: RunFinished?) {
        let waiters = Array(turnEndWaiters.values)
        turnEndWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: finished) }
    }

    // MARK: - Lifecycle intents

    /// The session's worktree path (live worktree, else the persisted path).
    private var worktreePath: String { session.worktreePath ?? worktree?.path ?? "" }

    /// Whether this session runs on its own isolated worktree branch. Worktree-less
    /// sessions run directly in the project's main checkout on the chosen branch, so
    /// there is nothing to merge (and `integrate()` has no git context). Drives whether
    /// autoship has any branch to land.
    public var hasWorktree: Bool { worktree != nil }

    /// Host build/run opt-in (HOST_EXEC): only when the app-wide `host_exec` kill switch is on, the
    /// project is effectively sandboxed, AND host execution is allowed for the project. Drives whether
    /// the `host_exec` tool is exposed for the run — off means the tool is never advertised and the
    /// system prompt never mentions it exists. `hostExecEnabled` already implies the container service
    /// is on, so it subsumes the old `serviceEnabled` guard.
    private var allowsHostExec: Bool {
        guard ContainerServiceSettings.hostExecEnabled else { return false }
        guard let sandbox = project?.effectiveSandbox, sandbox.enabled else { return false }
        return sandbox.allowHostExec
    }

    /// Whether this session's `host_exec` calls run without an approval prompt: host execution is
    /// available and the chat is in Auto (which allows everything). Used only to keep the system
    /// prompt honest about who authorizes a call — the gate itself lives in
    /// `NucleicPlatformTools.handleHostExecCall`. Recomputed on every start/resume, so toggling Auto
    /// mid-chat is reflected on the next turn.
    private var autoApprovesHostExec: Bool {
        allowsHostExec && session.auto
    }

    /// macOS-VM opt-in: exposes the `mac_vm_exec` tool (an isolated per-session macOS VM) only when the
    /// user has opted sandboxed sessions in (`MacVMSettings.exposeByDefault`, which itself requires the
    /// service enabled), the session is sandboxed (so the agent otherwise lacks the Mac toolchain), and
    /// the host is Apple silicon. Off by default — a macOS VM is heavy — so enabling the service alone
    /// doesn't hand every session a real Mac. The per-agent-VM safe alternative to the shared-host
    /// `host_exec` for Mac-only builds/tests (docs/MACOS_VM.md).
    private var allowsMacVMExec: Bool {
        guard MacVMSettings.exposeByDefault, MacVMManager.isSupported else { return false }
        return isSandboxed
    }

    /// Computer-use opt-in: exposes the `mac_vm_computer` tool (GUI screenshots + mouse/keyboard over
    /// the session's macOS VM) when the user has opted in (`MacVMSettings.computerUseByDefault`), the
    /// session is sandboxed, and the host is Apple silicon. Separate from `allowsMacVMExec` because
    /// computer-use needs a base image provisioned for the GUI (auto-login, cliclick, TCC). See
    /// docs/MACOS_VM.md.
    private var allowsMacVMComputer: Bool {
        guard MacVMSettings.computerUseByDefault, MacVMManager.isSupported else { return false }
        return isSandboxed
    }

    /// Linux-VM opt-in: exposes `linux_vm_exec` (an isolated per-session Linux VM) when the user has
    /// enabled the Linux VM service and left sandboxed exposure on (`MacVMSettings.linuxExposeByDefault`),
    /// the session is sandboxed, and the host can run the VM runtime. The Linux VM is the lighter,
    /// faster-booting rung between the container and a macOS VM — for GUI/desktop dev a container can't
    /// do. See docs/LINUX_VM.md.
    private var allowsLinuxVMExec: Bool {
        guard MacVMSettings.linuxExposeByDefault, MacVMManager.isSupported else { return false }
        return isSandboxed
    }

    /// Linux-VM computer-use opt-in: exposes `linux_vm_computer` (GUI screenshots + mouse/keyboard over
    /// the session's Linux VM) when the user has opted in (`MacVMSettings.linuxComputerUseByDefault`),
    /// the session is sandboxed, and the host can run the VM runtime.
    private var allowsLinuxVMComputer: Bool {
        guard MacVMSettings.linuxComputerUseByDefault, MacVMManager.isSupported else { return false }
        return isSandboxed
    }

    /// Agent-container opt-in: available only inside a managed Control container.
    private var allowsAgentContainers: Bool {
        ContainerServiceSettings.agentContainersEnabled && isSandboxed
    }

    /// The project directories a session VM shares at their host paths, beside the worktree: the
    /// root (whose `.git` the worktree's git metadata lives in) and the worktree base, as a
    /// per-session container mounts them. Empty without a project, whose VM calls are then refused (no share; delta
    /// review 9 S5-1).
    private var vmShareRoots: [String] {
        Self.vmShareRoots(for: project)
    }

    /// The project directories a session VM shares beside the worktree, for `project` (empty without one); the first is
    /// the canonical project root (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.8).
    static func vmShareRoots(for project: Project?) -> [String] {
        guard let project else { return [] }
        let canon = GitWorktreeManager.canonical
        // The worktree base does not exist before the first chat; it is spelled as it will be once it exists (and as the
        // root, its existing parent, is spelled), not as `canonical` leaves a path below a missing folder.
        return [canon(project.rootPath), canonicalAllowingMissing(project.resolvedWorktreeBase)]
    }

    /// `GitWorktreeManager.canonical` for a path that may not exist yet: its deepest existing ancestor is resolved by
    /// `canonical` and the missing rest is appended, so the answer does not change when the folder is created. (For a
    /// path that does not exist, `canonical` keeps `/private` and a link's own spelling from the first missing component
    /// on, while it resolves the same path once it exists.) A path with a `..` component, or with no existing ancestor,
    /// is left to `canonical`.
    private static func canonicalAllowingMissing(_ path: String) -> String {
        let canon = GitWorktreeManager.canonical
        // Round 6d (review 10): cut and compared by bytes (`HostPathBytes`), never by `Character` or `NSString`.
        guard path.utf8.first == 0x2F,
            !HostPathBytes.components(path, omittingEmpty: true).contains(where: { HostPathBytes.same($0, "..") })
        else { return canon(path) }
        var head = path
        var missing: [String] = []
        while !HostPathBytes.same(head, "/"), !FileManager.default.fileExists(atPath: head) {
            let name = HostPathBytes.lastComponent(head)
            guard !name.isEmpty, let parent = HostPathBytes.parent(head), !HostPathBytes.same(parent, head) else {
                return canon(path)
            }
            missing.append(name)
            head = parent
        }
        let resolved = canon(head)
        guard !missing.isEmpty else { return resolved }
        return (resolved == "/" ? "" : resolved) + "/" + missing.reversed().joined(separator: "/")
    }

    /// What a session VM shares and where it starts, for `project`, the run's `worktree` and the chat's own container
    /// spec (`parent`): see ``vmSessionShares(worktree:parent:recordedProjectRoot:trust:)``, which this calls with the
    /// project's recorded root as the run carries it (`vmShareRoots(for:).first`, the value a run's tools are given).
    /// No project is a refusal.
    static func vmSessionShares(
        for project: Project?, worktree: String, parent: ContainerSpec?, trust: HostGitTrustSnapshot
    ) -> (mounts: [ContainerSpec.Mount], workdir: String, refusal: ScratchContainerMounts.Refusal?) {
        vmSessionShares(
            worktree: worktree, parent: parent, recordedProjectRoot: vmShareRoots(for: project).first, trust: trust)
    }

    /// The host directories a session VM shares and its working directory, decided at the point where the shares are
    /// handed to the VM engine, on every VM tool call (H3, hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.8;
    /// .orchestra-notes/h3-g-fix-4.md).
    ///
    /// The VM uses the scratch container's rule: its shares are selected from the mounts of the chat's own container
    /// (`parent`, the run's container spec) by ``ScratchContainerMounts/select(worktree:parent:recordedProjectRoot:trust:)``
    /// itself (the parent's mounts that cover the worktree or `<root>/.git`, a nested candidate dropped, the worktree
    /// covered, step 4's refusal of a root nested in another agent-writable root, the worktree's git pointer), then
    /// each selected share and the worktree are checked as unmoved directories
    /// (``ScratchContainerMounts/verifyAtMountTime(_:worktree:)``). So a project nested in the control base gets the
    /// control base the chat's container already mounts, never its own folder alone, and a machine never gets a host
    /// folder the chat's container does not mount. The worktree is checked in the trust snapshot's bounded-walk
    /// spelling (`HostGitLocationResolver.linkFreePath`: links followed only above every agent-writable root; a link
    /// below one refuses), never fully resolved. The working directory is the canonical worktree, which must lie inside
    /// a selected share in `select`'s own coverage spelling (``ScratchContainerMounts/covers(_:_:trust:)``).
    ///
    /// No recorded project root (no project), no parent spec (a run with no container of its own on this Mac), or any
    /// failed step is a refusal, with no share and no working directory, so a caller cannot start a machine by
    /// ignoring it.
    static func vmSessionShares(
        worktree: String, parent: ContainerSpec?, recordedProjectRoot: String?, trust: HostGitTrustSnapshot
    ) -> (mounts: [ContainerSpec.Mount], workdir: String, refusal: ScratchContainerMounts.Refusal?) {
        func refused(_ refusal: ScratchContainerMounts.Refusal)
            -> (mounts: [ContainerSpec.Mount], workdir: String, refusal: ScratchContainerMounts.Refusal?)
        {
            ([], "", refusal)
        }
        // No project: nothing a VM may share (finding S2). The scratch rule's step 2 would select by the worktree alone.
        guard let recordedProjectRoot, !recordedProjectRoot.isEmpty, !worktree.isEmpty else {
            return refused(.worktreeNotCovered)
        }
        let selected: [ContainerSpec.Mount]
        switch ScratchContainerMounts.select(
            worktree: worktree, parent: parent, recordedProjectRoot: recordedProjectRoot, trust: trust)
        {
        case .failure(let refusal): return refused(refusal)
        case .success(let mounts): selected = mounts
        }
        // `select` has already refused a worktree the walk refuses (not covered); a swap after it reads as moved.
        guard let walkedWorktree = HostGitLocationResolver.linkFreePath(worktree, trust: trust) else {
            return refused(.worktreeMoved)
        }
        // Round 6d (delta review 9 T5): the check reads the snapshot this call was given, not the process's a second time.
        if let refusal = ScratchContainerMounts.verifyAtMountTime(selected, worktree: walkedWorktree, trust: trust) {
            return refused(refusal)
        }
        // Round 6d: the working directory is spelled inside the share that holds it, as that share spells it (the
        // parent's project mounts are now `realpath`'s spelling, `canonical` strips macOS's `/private`), so the guest
        // finds it; it must lie inside a selected share in `select`'s own coverage spelling.
        guard let workdir = selected.lazy.compactMap({
            ScratchContainerMounts.path(walkedWorktree, spelledInside: $0.host, trust: trust)
        }).first else {
            return refused(.worktreeNotCovered)
        }
        return (selected, workdir, nil)
    }

    /// The host folders a chat's container mounts from the project's records, as checked (H3 round 6d, delta review 9
    /// F1). `root` is nil for the shared Control container (it mounts the control base instead); `base` is nil there when
    /// the worktree base lies under the control base (decided in the control cache's one spelling, as before).
    ///
    /// Round 6e (review C-1): `base` is also nil for a per-session container whose worktree base lies INSIDE the project
    /// root (the default `<root>/.nucleic/worktrees`): the root's mount already holds it, so it is not mounted
    /// separately. The engine then never opens a path below a folder the project's agents can write (it used to open
    /// the base by its path seconds to minutes after the check, and its in-place restart re-opens the stored mount list
    /// with no check at all, so a link planted there at leisure was followed). The base is still checked (a link at
    /// `.nucleic` or `worktrees` refuses the turn, as in round 6d): `checkedBase` is what the check found.
    struct ProjectMounts: Sendable, Equatable {
        let root: String?
        let base: String?
        /// The base as checked, mounted or not (nil for the shared layout's base under the control base).
        var checkedBase: String? = nil
    }

    /// The project's mount sources, each reached from its anchor without a link below it
    /// (`ScratchContainerMounts.checkedMountSource`): the root from itself (as the user registered it: a link above it is
    /// the user's own), the worktree base from the root when it lies inside the root (the default
    /// `<root>/.nucleic/worktrees`, where an agent of the project can replace a folder with a link), else from itself (a
    /// base configured outside the project). Nil (the turn is refused) when any source fails; never a smaller set.
    /// Round 6e: a per-session base inside the root is checked but not returned as a mount (`ProjectMounts.base` nil).
    /// Pure apart from `lstat`s and the walk's `readlink`s; called by `containerSpec` with the snapshot it has just merged
    /// the project into.
    static func checkedProjectMounts(
        _ project: Project, shared: Bool, trust: HostGitTrustSnapshot
    ) -> ProjectMounts? {
        let recordedBase = project.resolvedWorktreeBase
        guard let lexicalRoot = HostPathBytes.lexical(project.rootPath),
            let lexicalBase = HostPathBytes.lexical(recordedBase)
        else { return nil }
        let baseInsideRoot = HostPathBytes.isInside(lexicalBase, root: lexicalRoot)
        let baseAnchor = baseInsideRoot ? project.rootPath : recordedBase
        if shared {
            let underControlBase = ProjectControlCache.evaluate(
                path: recordedBase, controlBase: ProjectCloner.controlBase,
                resolve: ProjectControlCache.defaultResolver)
            if underControlBase { return ProjectMounts(root: nil, base: nil) }
            guard let base = ScratchContainerMounts.checkedMountSource(recordedBase, anchor: baseAnchor, trust: trust)
            else { return nil }
            return ProjectMounts(root: nil, base: base, checkedBase: base)
        }
        guard let root = ScratchContainerMounts.checkedMountSource(
                project.rootPath, anchor: project.rootPath, trust: trust),
            let base = ScratchContainerMounts.checkedMountSource(recordedBase, anchor: baseAnchor, trust: trust)
        else { return nil }
        // Round 6e (C-1): inside the root, the base travels with the root's mount (the same folder at the same path in
        // the container: the root's mount gives `<guest root>/.nucleic/worktrees`, which is where the separate mount was
        // placed too).
        return ProjectMounts(root: root, base: baseInsideRoot ? nil : base, checkedBase: base)
    }

    /// The mounts of a chat's container (H3 round 6e, review C-1 and C-15): the project's checked sources
    /// (`checkedProjectMounts`), the shared Control container's control base and sessions folder, the session's own
    /// writable home and the read-only plugin tree, in the order `containerSpec` has always mounted them. Pure: it
    /// builds the list from its arguments and touches nothing; `containerSpec` calls it, and tests call it directly
    /// (with the container service off, `containerSpec` itself returns before it).
    ///
    /// Host and container paths: each project mount's SOURCE is the checked string, byte for byte (round 6d); its place
    /// inside the container is `guestPath(of:)` of that string, which is the spelling the rest of the app compares an
    /// agent's paths with (`GitWorktreeManager.canonical`: on macOS without the `/private` that `realpath` puts before
    /// `/var`, `/tmp` and `/etc`; review C-12). The other mounts keep host path = container path, as before.
    /// Whether a shared control session runs in its agent family's own container. Antigravity always
    /// does, whatever the split setting: its sign-in store is mounted into its container, and a
    /// container other agents share must never hold an Antigravity token (the terms forbid using it
    /// outside the Antigravity runtime).
    static func splitsSharedControl(
        for backend: BackendID, splitSetting: Bool = ContainerServiceSettings.splitControlContainersByBackend
    ) -> Bool {
        splitSetting || backend == .antigravity
    }

    /// The Antigravity sign-in store's token directory, mounted read-write at its host path into an
    /// Antigravity session's container (per-session, or the Antigravity-only control container), so
    /// the token link in the session's home resolves; empty for every other backend. Read-write
    /// because `agy` may refresh its token in place. The store is created on first use.
    func antigravityStoreMount(store: AntigravitySignInStore = .standard) -> [ContainerSpec.Mount] {
        Self.antigravityStoreMounts(backend: session.backend, store: store)
    }

    static func antigravityStoreMounts(backend: BackendID, store: AntigravitySignInStore) -> [ContainerSpec.Mount] {
        guard backend == .antigravity, (try? store.prepare()) != nil else { return [] }
        return [.init(host: store.tokenDirectory, container: store.tokenDirectory, readOnly: false)]
    }

    static func chatContainerMounts(
        projectMounts: ProjectMounts, shared: Bool, controlBase: String, sessionsDir: String, sessionHome: String,
        plugins: String?, sharesPlugins: Bool
    ) -> [ContainerSpec.Mount]? {
        var mounts: [ContainerSpec.Mount] = []
        if shared {
            mounts.append(.init(host: controlBase, container: controlBase, readOnly: false))
            mounts.append(.init(host: sessionsDir, container: sessionsDir, readOnly: false))
            if let base = projectMounts.base {
                mounts.append(.init(host: base, container: guestPath(of: base), readOnly: false))
            }
            if let plugins {
                mounts.append(.init(host: plugins, container: plugins, readOnly: true))
            }
            return mounts
        }
        // A per-session spec always mounts the root; the base only when configured outside it.
        guard let root = projectMounts.root else { return nil }
        mounts.append(.init(host: root, container: guestPath(of: root), readOnly: false))
        if let base = projectMounts.base {
            mounts.append(.init(host: base, container: guestPath(of: base), readOnly: false))
        }
        mounts.append(.init(host: sessionHome, container: sessionHome, readOnly: false))
        if sharesPlugins, let plugins {
            mounts.append(.init(host: plugins, container: plugins, readOnly: true))
        }
        return mounts
    }

    /// Where a checked project folder is placed inside a chat's container (round 6e, C-12): `GitWorktreeManager.canonical`
    /// of the checked string, the spelling the store's lock and edit tracking, the kernel gate's session roots and the
    /// native-transcript locator compare an agent's paths with (as every container path was before round 6d). Only a
    /// name inside the guest: what is mounted is the checked source.
    static func guestPath(of checked: String) -> String {
        let canonical = GitWorktreeManager.canonical(checked)
        return canonical.isEmpty ? checked : canonical
    }

    /// A chat container's working directory (round 6e, C-1 and C-12): the worktree mapped through the read-write mount
    /// that holds it, spelled as that mount is placed inside the container. When `GitWorktreeManager.canonical(worktree)`
    /// lies inside that mount's guest path (whole components, by bytes) it is used as it is, so the working directory is
    /// byte-equal to what the store and the transcript locator compute; otherwise the mount's guest path plus the
    /// worktree's walked tail below its source. A worktree no mount covers keeps the canonical spelling (it adds no
    /// mount, as before).
    static func chatContainerWorkdir(
        worktree: String, mounts: [ContainerSpec.Mount], trust: HostGitTrustSnapshot
    ) -> String {
        let canonical = GitWorktreeManager.canonical(worktree)
        for mount in mounts where !mount.readOnly {
            guard let tail = ScratchContainerMounts.tail(of: worktree, below: mount.host, trust: trust) else { continue }
            if let lexicalCanonical = HostPathBytes.lexical(canonical), let guest = HostPathBytes.lexical(mount.container),
               HostPathBytes.components(of: lexicalCanonical, below: guest) == tail
            {
                return lexicalCanonical
            }
            return tail.reduce(mount.container) { HostPathBytes.same($0, "/") ? "/" + $1 : $0 + "/" + $1 }
        }
        return canonical
    }

    /// Records the refusal of this turn (M29, chat-start), writes one log line and posts the notice (the banner names
    /// the project and links this chat). `preparedContainerSpec` reports it as `.refused`; `refusedTurnStream` ends the
    /// turn with it, so the chat shows the text as the turn's error.
    private func refuseLinkedFolder(_ project: Project) {
        linkedFolderRefusalForTurn = .linkedFolder(.chatStart)
        let common = HostPathBytes.lexical(project.rootPath).map { HostPathBytes.same($0, "/") ? "/.git" : $0 + "/.git" }
        let hash = HostGitNotices.repositoryHash(commonDirectory: common ?? project.rootPath)
        HostGitNotices.log(
            "hostgit.location.refused repo=\(hash) verb=chat-start reason=linked-folder", dedupeKey: nil)
        HostGitNotices.post(HostGitNotice(
            kind: .linkedFolder, commonDirectory: common, workTree: worktreePath.isEmpty ? nil : worktreePath,
            redactedKeys: [], verb: "start", detail: HostGitLinkedFolderStep.chatStart.rawValue))
    }

    /// H3 round 6d: the refusal `containerSpec` stored when a project folder it was about to mount is reached through a
    /// link below its anchor; reset before each `containerSpec` call, spent by `refusedTurnStream`.
    private var linkedFolderRefusalForTurn: HostGitRefusal?

    /// Whether this session's `claude` runs inside a container (the same gate `containerSpec()`
    /// uses, minus the side effects of building the spec). When false the agent runs on the host
    /// and already has the full toolchain, so no build-environment guidance is needed.
    private var isSandboxed: Bool {
        guard ContainerServiceSettings.serviceEnabled else { return false }
        guard let sandbox = project?.effectiveSandbox, sandbox.enabled else { return false }
        if let agent = ACPAgent.forBackend(session.backend), !agent.supportsContainerizedRuns {
            return false
        }
        return true
    }

    /// Build and platform-tool guidance exists only for managed container runs. Legacy host runs
    /// receive no Nucleic platform surface.
    private var environmentSystemPrompt: String? {
        guard isSandboxed else { return nil }
        return Self.sandboxBuildGuidance(
            allowHostExec: allowsHostExec, allowMacVMExec: allowsMacVMExec,
            allowMacVMComputer: allowsMacVMComputer,
            allowLinuxVMExec: allowsLinuxVMExec, allowLinuxVMComputer: allowsLinuxVMComputer,
            allowAgentContainers: allowsAgentContainers,
            hostExecAutoApproved: autoApprovesHostExec,
            defaultComputerUseVMType: MacVMSettings.defaultComputerUseVMType,
            maxConcurrentVMs: MacVMSettings.maxConcurrentVMs,
            maxConcurrentTotalVMs: MacVMSettings.maxConcurrentTotalVMs)
    }

    /// The effort actually sent to the backend. `orchestra` is a Nucleic-only orchestration
    /// mode, not an API effort level, so it resolves to its real effort (`xhigh`); every other
    /// level passes through. The resolved value never flows back into `session.effort`, so the
    /// UI keeps showing "Orchestra" (`OrchestrationMode`).
    private var resolvedEffort: String? { OrchestrationMode.resolvedEffort(session.effort) }

    /// Whether this turn launches in fast mode: the chat asked for it, on Claude Code, and its model
    /// has a fast tier.
    private var runsFast: Bool {
        session.fastMode && session.backend == .claudeCode
            && FastMode.servingModel(for: session.model) != nil
    }

    /// The SKU this turn launches at. Fast mode may serve the chosen model through a sibling; like
    /// `resolvedEffort`, the result never flows back into `session.model`.
    private var runModel: String? { FastMode.runModel(for: session.model, fastMode: runsFast) }

    /// Whether Orchestra is actually in effect this run: the user selected it AND the project
    /// is Nucleic Control. Orchestra is gated to Control projects (the hardened, sandboxed
    /// path), so a stray "orchestra" effort on a non-Control project — left over after a
    /// project leaves control, or arriving from a remote — is demoted here so it never silently
    /// grants fan-out consent off-control. (The effort still resolves to `xhigh`; only the
    /// consent is withheld.)
    private var orchestraActive: Bool {
        OrchestrationMode.isOrchestra(session.effort) && project?.isNucleicControlled == true
    }

    /// Whether this run is a machine-spawned Orchestra *worker*. The worker-side ask handler is
    /// injected only for a spawned worker (`AppStore.createSession` supplies it iff `spawnedBy !=
    /// nil`), so its presence is the discriminator — no persisted flag needed. A worker runs at
    /// `xhigh`, not the `orchestra` sentinel, so `orchestraActive` is false for it; the two never
    /// overlap.
    private var isOrchestraWorker: Bool { orchestraAskSupervisorHandler != nil }

    /// Which side of an Orchestra session this run is, driving the appended standing prompt and which
    /// channel tools the backend exposes: `.worker` for a spawned worker, `.supervisor` for an active
    /// Orchestra chat, `nil` otherwise. Worker takes precedence so the two are mutually exclusive.
    private var orchestraRole: OrchestrationMode.Role? {
        if isOrchestraWorker { return .worker }
        if orchestraActive { return .supervisor }
        return nil
    }

    /// The worker spawner to hand the backend this turn: the injected `orchestraWorkerSpawner`
    /// only while Orchestra is active (selected, on a Control project), otherwise `nil` so the
    /// backend exposes no `nucleic_worker` tool. Gated by `orchestraActive` for the same reason.
    private var activeOrchestraWorkerSpawner: OrchestraWorkerSpawner? {
        orchestraActive ? orchestraWorkerSpawner : nil
    }

    /// The **blocking** worker spawner to hand the backend this turn — exposed as the
    /// `nucleic_worker` tool (blocking shape, a native-Task drop-in) on any Nucleic Control run that
    /// is NOT an active Orchestra supervisor. That covers ordinary chats (so their delegated work becomes
    /// observed Nucleic sessions in the Workers panel) and worker sessions (so a worker's own nested
    /// delegations are managed too). `nil` for an active supervisor (it uses the non-blocking spawner
    /// with the supervise loop) and off-Control (native Task/Agent stay untouched there).
    private var activeBlockingWorkerSpawner: OrchestraWorkerSpawner? {
        guard project?.isNucleicControlled == true, !orchestraActive else { return nil }
        return blockingWorkerSpawner
    }

    /// The supervisor-side drive/reply handlers to hand the backend this turn — exposed only while
    /// Orchestra is active, alongside the worker spawner.
    private var activeOrchestraPlanHandler: OrchestraPlanHandler? {
        orchestraActive ? orchestraPlanHandler : nil
    }
    private var activeOrchestraSuperviseHandler: OrchestraSuperviseHandler? {
        orchestraActive ? orchestraSuperviseHandler : nil
    }
    private var activeOrchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler? {
        orchestraActive ? orchestraReplyToWorkerHandler : nil
    }
    private var activeOrchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler? {
        orchestraActive ? orchestraArchiveSubsessionHandler : nil
    }
    private var activeOrchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler? {
        orchestraActive ? orchestraUpdateWorkerHandler : nil
    }
    private var activeOrchestraLedgerHandler: OrchestraLedgerHandler? {
        orchestraActive ? orchestraLedgerHandler : nil
    }

    /// The system prompt appended to a run: the sandbox build guidance (when sandboxed), the
    /// nvrsion version-control guidance (when this chat edits the shared trunk), the
    /// pull-request briefing (when this chat was opened *for* a PR), the project
    /// knowledge-graph briefing (when this chat has a graph), and — for an Orchestra run — the
    /// standing prompt for its role (the supervisor's consent or the worker's briefing).
    /// Re-applied on every start / resume because the CLI doesn't persist
    /// `--append-system-prompt`, which keeps these in effect as the per-turn reminders.
    ///
    /// `knowledgeBriefing` is passed in rather than read here because fetching the digest is
    /// asynchronous and this is not: the callers take it at the same async point they prepare the
    /// container spec (``knowledgeBriefingText()``).
    private func appendedSystemPrompt(knowledgeBriefing: String? = nil) -> String? {
        // Build + version-control guidance and the knowledge digest all describe this run's
        // environment; join them as the `environment` paragraph(s) the orchestration combiner
        // appends the role prompt after.
        let environment = [
            environmentSystemPrompt, nvrsionSystemPrompt, pullRequestSystemPrompt,
            Self.knowledgeSystemPrompt(briefing: knowledgeBriefing),
        ]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        return OrchestrationMode.combinedSystemPrompt(
            environment: environment.isEmpty ? nil : environment,
            role: orchestraRole)
    }

    /// The knowledge-graph paragraph of the environment briefing, or `nil` when there is nothing to
    /// say. `KnowledgeDigest.renderBriefing()` already names the tools and carries the doctrine —
    /// including for an empty graph, which is exactly the case that most needs telling — so this
    /// adds no framing of its own beyond making the paragraph its own block. A `nil` or blank
    /// briefing (the digest fetch failed) omits the section entirely; nothing here can throw or
    /// block a turn.
    static func knowledgeSystemPrompt(briefing: String?) -> String? {
        guard let briefing, !briefing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return briefing
    }

    /// Fetch this turn's knowledge briefing, or `nil` when the session has no graph or the store
    /// doesn't answer in time. Bounded by ``knowledgeDigestTimeout`` for the same reason the
    /// provider swallows its errors: a wedged SQLite handle must cost the briefing a paragraph, not
    /// cost the user their turn.
    private func knowledgeBriefingText() async -> String? {
        guard knowledgeHandlers != nil, let knowledgeDigestProvider else { return nil }
        return await withTimeout(Self.knowledgeDigestTimeout) { await knowledgeDigestProvider() }
    }

    /// How long a turn will wait on the knowledge digest before starting without it.
    static let knowledgeDigestTimeout: TimeInterval = 3

    /// Whether this chat edits the project's shared **nvrsion** trunk (NVRSION) rather than a
    /// private per-session worktree — its working dir *is* the trunk. Mirrors
    /// `AppStore.isNvrsionSession`: the mode is fixed at creation, so this reads the session's
    /// working dir, not the project's *current* nvrsion toggle (which only governs how *new* chats
    /// are made — NVRSION §7). So a worktree chat in an nvrsion project stays false, and an nvrsion
    /// chat whose project was later toggled off stays true — each keeps the model it was born with.
    private var isNvrsionSession: Bool {
        guard let project, let wt = session.worktreePath else { return false }
        return wt == project.resolvedTrunkPath
    }

    /// System-prompt guidance appended to an nvrsion run so the agent's version-control mental model
    /// matches reality: it edits a *shared, live-committed trunk*, not a private worktree it later
    /// commits. Without it the agent reasons in the ordinary per-branch git model and says wrong
    /// things ("your changes are only in the working tree", "you still need to commit / open a PR to
    /// ship") or takes harmful actions (a `git reset`/`commit`/`branch` on a tree other agents
    /// share). `nil` for non-nvrsion chats — the ordinary worktree model, where that reasoning holds.
    private var nvrsionSystemPrompt: String? {
        guard isNvrsionSession, let project else { return nil }
        return Self.nvrsionVersionControlGuidance(
            base: project.defaultBranch.value,
            trunkBranch: project.nvrsion?.trunkBranch ?? ProjectNvrsion.defaultTrunkBranch)
    }

    /// System-prompt guidance appended to a chat that was opened *for* a pull request, so the agent
    /// knows what the chat is and where its output is going. `nil` for an ordinary chat.
    ///
    /// Re-applied every turn like the rest of this block: the context outlives the opening message,
    /// and a follow-up turn ("what about the third one?") needs it as much as the first.
    /// The review bridge for *this* turn: present only once the chat has been handed a pull
    /// request. Read per turn rather than fixed at init because the handoff can arrive later —
    /// "Address in chat…" into an already-open chat — and that chat's next turn should see the tool.
    private var activePullRequestReviewHandlers: PullRequestReviewHandlers? {
        session.pullRequestHandoff == nil ? nil : pullRequestReviewHandlers
    }

    private var pullRequestSystemPrompt: String? {
        guard let handoff = session.pullRequestHandoff else { return nil }
        return Self.pullRequestGuidance(
            handoff: handoff, reviewToolAvailable: activePullRequestReviewHandlers != nil,
            questionToolAvailable: !isOrchestraWorker)
    }

    /// The two option labels an address-feedback chat offers the user. Fixed strings rather than
    /// something the model words per turn: the label is what comes back through the tool result, so
    /// the paragraph telling the agent what to do with each answer can name the same string the
    /// picker showed.
    static let changeTheCodeChoice = "Change the code"
    static let replyToTheReviewerChoice = "Reply to the reviewer"

    /// The pull-request briefing text. Separated from `pullRequestSystemPrompt` so it can be
    /// unit-tested without standing up a full controller.
    ///
    /// Two jobs. First, say what this chat is: the user is reading the answer next to the pull
    /// request itself, not in an editor, and that changes what a useful answer looks like. Second,
    /// stop the sign-off — an agent that ends "want me to fix these?" is offering a next step the
    /// user has already decided on, and in a review chat it is offering the *wrong* one (the user's
    /// next move is submitting a review, not authorizing edits).
    ///
    /// The two kinds want opposite things from the *first* turn, which is why they don't share a
    /// paragraph. A review chat has one job and should do it: find things, file them, stop. An
    /// "Address in chat…" chat is ambiguous by construction — a reviewer's comment can be answered
    /// by changing the code *or* by explaining why it already does what they want, and only the
    /// user knows which. So it investigates and puts that choice to them, rather than picking
    /// (which, before this, meant silently editing and committing a branch the user hadn't decided
    /// to touch).
    ///
    /// That choice is *asked with the question tool*, not written as prose. A prose question ends
    /// the turn: the user has to read two paragraphs, work out which half they are agreeing to, and
    /// type it back, and the agent then has to re-establish everything it had just worked out. The
    /// same question through `nucleic_ask_user` renders as `AskUserQuestionBar` — two clickable
    /// options, both selectable at once — and *blocks*, so the answer lands mid-turn and the work
    /// continues where it left off. `questionToolAvailable` is false only for a machine-spawned
    /// worker, which is registered for `nucleic_ask_supervisor` instead and has no user to click
    /// anything; that run falls back to naming the two paths in prose.
    static func pullRequestGuidance(
        handoff: PullRequestHandoff, reviewToolAvailable: Bool, questionToolAvailable: Bool = true
    ) -> String {
        var lines: [String] = []
        switch handoff.kind {
        case .review:
            lines.append("""
                This chat was opened to review pull request #\(handoff.number) \
                (`\(handoff.headRef)` → `\(handoff.baseRef)`), not to change it. Don't edit, \
                commit, or push anything unless the user asks in a later message.
                """)
            if reviewToolAvailable {
                lines.append("""
                    Report what you find by calling `\(PullRequestReview.toolName)` rather than \
                    writing the findings out as prose. Give each finding the file and 1-based line \
                    it is about wherever you can: those become draft review comments pinned to \
                    those lines in Nucleic's pull-request viewer, which is where the user acts on \
                    them. A finding with no file or line is still recorded, it just can't be \
                    pinned. Nothing is sent to GitHub — the user submits the review themselves — so \
                    file what you actually believe rather than hedging. A short sentence of prose \
                    around the call is fine; repeating the findings underneath it is not.
                    """)
            }
            lines.append("""
                End the turn when the substance ends. Don't close with next-step offers, follow-up \
                suggestions, or "let me know if you'd like me to…" — the user came here from the \
                pull request and already knows what they want next.
                """)
        case .addressFeedback, .reviewThread:
            lines.append("""
                This chat was opened to address review feedback on pull request #\(handoff.number) \
                (`\(handoff.headRef)` → `\(handoff.baseRef)`). The user is reading your answer \
                beside the pull request, and will take it back to the reviewer.
                """)
            lines.append("""
                Work out what the feedback is asking for before doing anything about it\
                \(handoff.location.map { ", starting from `\($0)`" } ?? ""). Read the code it is \
                about and decide whether it is right, already handled, or a misreading. Do not \
                edit, commit, or push before the user has picked a path — not even an obvious \
                one-line fix. The user has not yet decided whether this comment is answered by \
                changing the code or by replying to the reviewer, and a commit takes that decision \
                away from them.
                """)
            if questionToolAvailable {
                lines.append("""
                    Once you know what you found, put the two concrete paths — change the code, or \
                    reply to the reviewer — to the user by calling \
                    `\(AskUserQuestion.nucleicToolName)`, not by asking in prose. Exactly one \
                    question, `multiSelect` true so they can pick both, options labelled \
                    "\(Self.changeTheCodeChoice)" and "\(Self.replyToTheReviewerChoice)", and each \
                    option's description saying what you would concretely do if they pick it — the \
                    fix you have in mind, and the point the reply would make. Put what you found in \
                    the message before the call, kept to what the choice needs. The call blocks and \
                    returns their selection, so carry straight on in the same turn with whichever \
                    they picked — both, when they pick both.
                    """)
                lines.append("""
                    Don't write that question out as prose as well, and don't end the turn on it: \
                    a question in your final message reaches nobody, because the turn is over and \
                    nothing is waiting for a reply. The vague "anything else?" sign-off stays off \
                    too.
                    """)
            } else {
                lines.append("""
                    End the turn with what you found and the two concrete paths — change the code, \
                    or reply to the reviewer — and stop there for the user to pick one. That \
                    question is the point of the turn; it is not the vague "anything else?" \
                    sign-off, which you should still leave off.
                    """)
            }
            if reviewToolAvailable {
                lines.append("""
                    When the user picks "\(Self.replyToTheReviewerChoice)", file the reply with \
                    `\(PullRequestReview.toolName)` (verdict `comment`) rather than writing it out \
                    as prose: one finding carrying the reply, pinned to the file and 1-based line \
                    the thread is about\(handoff.location.map { " (`\($0)`)" } ?? ""). That lands \
                    it as a draft comment in Nucleic's pull-request viewer, which is where the \
                    user edits and submits it. Nothing is sent to GitHub by the call. When they \
                    pick "\(Self.changeTheCodeChoice)", do that as ordinary work — the tool is \
                    for the reply, not for reporting a diff.
                    """)
            }
            lines.append("""
                If changing the code takes you as far as committing or pushing, each one stops for \
                the user's approval with its message and its contents shown to them — carrying on \
                in the same turn means waiting there, not skipping it. Write a message you would be \
                willing to have read on the pull request, since that is where it will be read.
                """)
        }
        return lines.joined(separator: "\n\n")
    }

    /// The build-environment guidance text. Separated from `environmentSystemPrompt` so it can be
    /// unit-tested without standing up a full controller. Describes the container's own toolchain
    /// (Node/npm, Python/pip, make/gcc, and — since hydrangeaOS 26.07 — a Linux Swift toolchain at
    /// `/opt/swift`; see hydrangea/os/images/agent/Dockerfile) and routes *Apple-SDK* builds (SwiftUI/AppKit,
    /// `xcodebuild`, `codesign`) to the host via `host_exec` when that's permitted. The Swift split
    /// is the point: pure-Swift packages build in-container, anything importing an Apple framework
    /// cannot, because Linux has no Apple SDKs.
    ///
    /// `hostExecAutoApproved` only changes *how the host_exec paragraph describes authorization* —
    /// whether a call surfaces an approval or just runs. It grants nothing; the gate itself is
    /// `ClaudeCodeBackend.handleHostExecCall`.
    static func sandboxBuildGuidance(
        allowHostExec: Bool, allowMacVMExec: Bool = false, allowMacVMComputer: Bool = false,
        allowLinuxVMExec: Bool = false, allowLinuxVMComputer: Bool = false,
        allowAgentContainers: Bool = false, hostExecAutoApproved: Bool = false,
        defaultComputerUseVMType: ComputerUseVMType = .linux,
        maxConcurrentVMs: Int = MacVMSettings.defaultMaxConcurrentVMs,
        maxConcurrentTotalVMs: Int = MacVMSettings.defaultMaxConcurrentTotalVMs
    ) -> String {
        // What to do with the in-container toolchain. When the agent can create its own containers,
        // the heavy work belongs in one of those rather than here — a big build in the session's own
        // container competes with the agent process itself and can take the session down with it.
        let toolchainClause =
            allowAgentContainers
            ? ", so JavaScript, Python and C/C++ build and test on Linux — but run the build or "
                + "test suite itself in a scratch `linux_container`, not in this session container "
                + "(see below)"
            : " — use these to build and test JavaScript, Python, and C/C++ code directly"
        let base = """
            Build environment: you are running inside a Linux container sandbox, not on the macOS \
            host. The container has Node/npm, Python 3 (python3/pip), and a C/C++ toolchain \
            (make, gcc, g++)\(toolchainClause). It also has a Linux Swift toolchain \
            (swiftc, SwiftPM, swift-testing, sourcekit-lsp), so a pure-Swift package builds and \
            tests in-container. What it does \
            NOT have is Xcode or any Apple SDK: a target that imports SwiftUI, AppKit, UIKit or \
            another Apple framework — and anything needing `xcodebuild`, `xcrun` or `codesign` — \
            cannot be built here, however much Swift is installed.

            A host file that is not mounted into this environment does not require a host shell. \
            Use the dedicated `copy_artifact` tool with its absolute host `source` and a relative \
            worktree `destination`; it copies that one reviewed file into the environment without \
            running `cp` through `host_exec`. It never overwrites an existing destination, and each \
            call asks the user to approve the exact source and destination.

            Publishing to GitHub stops for the user's approval. A `gh pr comment`, `gh pr review`, \
            `gh issue create/comment`, a PR opened/edited/closed/merged, a release, or a write \
            `gh api` pauses while the user reads exactly what would be posted, so expect the command \
            to sit there for a while — that is the gate, not a hang. Reading (`gh pr view`, \
            `gh pr diff`, `gh run list`) is not gated. Write the text you actually \
            want published rather than a placeholder you plan to edit afterwards. If it is denied, \
            do not retry it and do not route around it with `curl` — give the user the text you \
            wanted to post (for a pull-request review, file it with `nucleic_pull_request_review` \
            so it lands as a draft they can submit) and let them publish it themselves.

            `git commit` and `git push` stop the same way, and for the same reason: the commit is \
            authored under the user's name, and the push is what their colleagues read. Both pause \
            with the message and what it covers in front of the user; the rest of git (`add`, \
            `status`, `diff`, `log`, branches, worktrees) runs unattended. So commit deliberately — \
            a message you would be willing to have read on the pull request, covering the change you \
            actually made — rather than committing out of habit every few minutes. If one is \
            denied, leave the work in the tree and tell the user what you would have committed and \
            the message you wanted; don't look for another spelling of the same write, because a \
            wrapper script, an absolute-path git, or writing refs by hand is refused the same way.
            """
        // macOS-VM guidance is appended (when the tool is exposed) after the host_exec/no-host_exec
        // body below, so the agent learns it has an isolated Mac available for end-to-end work.
        let macVM = allowMacVMExec ? "\n\n" + """
            You also have a `mac_vm_exec` tool: it runs a command inside THIS session's own isolated \
            macOS VM (a real, disposable Mac, separate from both this container and the shared host). \
            PREFER it over host_exec for Mac-only work — Xcode builds, `xcrun simctl` simulator runs, \
            running a built .app, codesign, or any true end-to-end test of a Mac/iOS build — because \
            each agent gets its own VM with its own Mac toolchain, so parallel Mac builds don't thrash \
            the one shared host the way host_exec does. Your repo is available in the VM at its \
            **original host path** (the same absolute path as on the host, so build artifacts that \
            hardcode it resolve); virtiofs is mounted directly there, and `mac_vm_exec` runs your \
            command *in* that directory by default — so you do NOT need to `cd` into it, and you must \
            NOT hunt for the repo under `/Volumes/My Shared Files` (a legacy automount path; globbing it \
            in the VM's zsh aborts the whole command). Each command must be non-interactive and exit on \
            its own: a build/test is fine, but don't launch a server or foreground a `.app` that never \
            returns\(allowMacVMComputer ? " (use `mac_vm_computer` to drive a GUI)" : ""), and don't \
            pipe a long, quiet build through \
            `| tail` — a non-follow `tail` withholds all output until the command finishes. A command \
            that never exits is killed after a timeout and you get its partial output plus a note back \
            (rather than an infinite hang). Like host_exec, calling the tool \
            IS how you request approval; pass a `reason` explaining why the task needs the macOS \
            toolchain. The first call boots the VM (a minute or two); later calls reuse it. \
            MANDATORY: the moment you are no longer ACTIVELY using the VM you MUST free it with \
            `mac_vm_control` (`suspend` to keep its state, `stop`/`kill` if you don't need it) — \
            macOS VMs are hard-capped across all agents, so never leave one idle.
            """ : ""
        let computer = allowMacVMComputer ? "\n\n" + """
            You can also SEE and OPERATE the macOS VM's screen with the `mac_vm_computer` tool — use \
            the VM as your own Mac. It's a computer-use loop: each call performs one action (screenshot, \
            click, type, key, launch_app, …) and returns a screenshot of the VM screen, so work \
            iteratively: screenshot → decide → act → screenshot. Reach for it to visually debug a \
            macOS/iOS app you built (launch it and look at / click through its window), drive the Xcode \
            or Simulator UI, or check how something renders — things a headless command can't show you. \
            Coordinates are the screen's real pixels (target exactly what you see). When the VM's \
            native agent is available, PREFER the semantic actions: `ax_dump` shows the frontmost \
            app's accessibility tree (every control's role/title/value/frame with a `ref`), then act \
            by identity with `ax_press`/`ax_set_value`/`ax_focus` — far more reliable than guessing \
            pixel coordinates, and it keeps working even when screenshots come back blank or \
            unavailable. Fall back to screenshot + pixel clicks when a control has no AX \
            action or the reply says the native agent is unavailable. These actions run in \
            the VM sandbox and are NOT individually approved, so you can move quickly. Treat this \
            VM as entirely your own sandbox: you have free rein to do whatever gets the job done — \
            install tools and packages, sign in to apps, change system settings and preferences, \
            edit files, or otherwise reconfigure it however you see fit. It's a disposable clone \
            that's reset at session end, so don't hold back or ask permission for changes inside \
            it — just make the environment whatever you need it to be to reach your goal. Prefer \
            `mac_vm_exec` for headless build/test; use `mac_vm_computer` when you need to look at or \
            operate the screen. When you have already SEEN every target and know the next few actions \
            (e.g. close several windows by clicking each close button, or click → type → return to \
            fill a field), fire them all at once with `mac_vm_computer_batch` instead of spending a \
            turn per action: pass `steps`, an ordered array of the same actions `mac_vm_computer` \
            takes; it runs them in order and returns a screenshot of the final state (set \
            `screenshot_each_step` for one per step, `step_delay_ms` to let the UI settle, and it \
            stops at the first failure unless you set `stop_on_error` false). Keep using the \
            single-action `mac_vm_computer` when you need to SEE a result before choosing the next \
            move. If you hit a GUI step only a human can clear — a CAPTCHA, a login or \
            two-factor prompt, an interactive OS dialog — do NOT get stuck: call \
            `mac_vm_request_operator` to ask the USER to take the wheel. Pass `instructions` (exactly \
            what they should do in the VM) and a `reason` (why a human is required); Nucleic shows \
            them the request and, if they accept, hands them an interactive viewer of this VM. The \
            call blocks until they finish and returns {completed, note} — read both, then \
            re-screenshot to confirm the state before continuing. If a notification banner or alert \
            slides in and obstructs part of the screen — covering a control you need or hiding what \
            you're reading — call `mac_vm_clear_notifications` to dismiss the on-screen notifications \
            (it kills the guest's NotificationCenter, which relaunches clean); it takes no arguments \
            and needs no approval, then re-screenshot. And the same MANDATORY rule applies to \
            computer-use: the moment you stop ACTIVELY driving the screen, free the VM with \
            `mac_vm_control` rather than leaving it idle.
            """ : ""
        // macOS-VM lifecycle: exposed whenever the macOS VM is usable (exec or computer-use), so the
        // agent can free resources or reset the VM it booted without ending the session. VMs are a
        // hard-capped resource (`maxConcurrentVMs`), so the guidance tells the agent to free its own
        // VM the moment it's done rather than leaving it idle and blocking other agents.
        let macVMControl = (allowMacVMExec || allowMacVMComputer) ? "\n\n" + """
            You can manage that macOS VM's lifecycle with the `mac_vm_control` tool (one `op`): \
            `status` reports whether it's running / suspended / stopped; `stop` powers it off and \
            frees its RAM (the next VM command reboots it); `suspend` saves the VM's state to disk and \
            **frees its slot** so another VM can boot in its place, and `resume` restores it from that \
            saved state (the next VM command auto-resumes too); `restart` reboots it in place to reclaim \
            RAM; `kill` deletes its disk clone so the next VM command boots a fresh one. These act \
            only on your own disposable VM, so they need NO approval. IMPORTANT — macOS VMs are a \
            scarce, hard-capped resource: at most \(maxConcurrentVMs) can run concurrently across ALL \
            agents, so a VM you leave running idle blocks other agents (and your own later work) from \
            booting one, and a fresh boot fails outright once the cap is hit. You MUST free your VM \
            the moment you are no longer ACTIVELY using it — `suspend` it as soon as it goes idle, \
            even if that is in \
            the middle of the very turn you booted it in, and `kill` it once you're finished with it \
            for good. Do not hold it "just in case" while you \
            read files, think, edit code, or run container work: those steps don't touch the Mac, so \
            free the slot before them and resume after. Suspend is the default: it saves the VM's full \
            state to disk, keeps all of it, and — unlike a plain freeze — frees the slot so another VM \
            can boot. When you need the Mac again, `resume` it (or just issue any VM command, which \
            auto-resumes) and pick up exactly where you left off; resume restores from disk, so it \
            takes a little longer than the boot-free thaw but preserves everything. Reach for `stop` \
            only when you're done with the Mac for a long while and want its RAM back; a later command \
            reboots it, losing in-VM state. Suspending between uses is what keeps a slot free for other \
            agents. The VM is also torn down for you \
            at session end, and `restart`/`kill` reset a wedged VM mid-session.
            """ : ""
        // Agent-created containers: the lightest isolation, cheaper than any VM. Introduced before the
        // Linux-VM block so the ladder reads container → Linux VM → macOS VM.
        //
        // The heavy-process rule is the load-bearing part. The agent process itself runs inside the
        // session container, so a build/test suite/dev server started there competes with it for that
        // container's CPU and memory — enough of them and the session dies mid-task. A scratch
        // container mounts the same worktree at the same absolute path (see
        // `handleLinuxContainerCall`), so moving the heavy command there costs nothing: it sees the
        // same files and writes its artifacts back to the same tree.
        let container = allowAgentContainers ? "\n\n" + """
            You can spin up your OWN throwaway Linux containers with the `linux_container` tool — the \
            LIGHTEST isolation available, far cheaper than any VM. Reach for it when you want \
            lightweight work in a clean, disposable environment kept separate from your main sandbox: \
            trying a risky install, testing a build in a fresh checkout, or running something you don't \
            want touching your working tree. It is a managed lifecycle — `op: "create"` starts a \
            container (optionally an `image`; defaults to your own sandbox image) and returns its \
            `name`, `op: "exec"` runs a `command` in that `name`, `op: "stop"`/`op: "remove"` tear it \
            down, and `op: "list"` shows the ones you created. Prefer a container over a Linux VM for \
            anything that doesn't need a real kernel, systemd, or a GUI — it covers almost all ordinary \
            build/test/scripting work, and you should reach for it before escalating to a VM. This is \
            also how you get root on your own: your main sandbox gives you no root — `sudo` there \
            is unavailable or stops for user approval, and only the hydrashell shell is installed — \
            so you cannot elevate there. A \
            container you created is different — every `linux_container` op is scoped to this session \
            and needs NO approval, and `exec` already runs as root, so you can install packages and \
            change system files freely (you rarely even need to type `sudo`). When a step needs root, \
            create a container and run it there instead of waiting on an approval prompt.

            IMPORTANT — run HEAVY processes in a scratch container, never in this session container. \
            Your own agent process runs inside this session container and shares its CPU and memory, \
            so a build, a full test suite, a bundler, a long compile, a big install, or a \
            long-running server started here starves the session and can crash it mid-task, losing \
            your work in progress. The fix is cheap: `create` a container once, then `exec` the heavy \
            command in it. A scratch container mounts your worktree at the SAME absolute path and \
            starts in it, so the build sees exactly the files you just edited and its artifacts land \
            in the same tree — you do not copy anything in or out, and you can keep reusing that one \
            container for every build in the task. Keep in this session container only the light \
            work: reading and editing files, search, git, and short scripts that finish in a moment.
            """ : ""
        let linuxVM = allowLinuxVMExec ? "\n\n" + """
            You also have a `linux_vm_exec` tool: it runs a command inside THIS session's own isolated \
            Linux VM — a real, disposable Linux machine with its own kernel, separate from both this \
            container and any container you create. Use it ONLY for Linux dev work a container CANNOT \
            do: things that need a real kernel (custom kernel modules, systemd, nested virtualization, \
            low-level networking) or a full desktop/GUI. For ordinary build/test/scripting, \
            \(allowAgentContainers ? "a `linux_container` covers it" : "stay in this container") — \
            the VM is heavier. Like the other tools, calling it \
            IS how you request approval; pass a `reason` for why a container can't do this. The first \
            call boots the VM (a minute or two); later calls reuse it.
            """ : ""
        let linuxComputer = allowLinuxVMComputer ? "\n\n" + """
            You can also SEE and OPERATE the Linux VM's screen with `linux_vm_computer` — a \
            computer-use loop like `mac_vm_computer` (each call performs one action and returns a \
            screenshot): screenshot → decide → act → screenshot. Use it to drive a Linux desktop app \
            or GUI you can't test headlessly. Pixel actions only — click/type/key/scroll/launch_app at \
            the screen's real coordinates; the semantic `ax_*` actions are macOS-only. Actions run in \
            the VM sandbox and are NOT individually approved. Treat this VM as entirely your own \
            sandbox: you have free rein to do whatever gets the job done — install tools and \
            packages, sign in to apps, change settings, edit files, or otherwise reconfigure it \
            however you see fit. It's a disposable clone that's reset at session end, so don't hold \
            back or ask permission for changes inside it — just make the environment whatever you \
            need it to be to reach your goal. When you already know the next few actions from what \
            you've seen, batch them in one call with `linux_vm_computer_batch` (pass `steps`, an \
            ordered array of the same actions) instead of one turn per action; it returns a \
            screenshot of the final state (`screenshot_each_step`/`step_delay_ms`/`stop_on_error` \
            control per-step screenshots, settle delay, and failure handling).
            """ : ""
        // Linux-VM lifecycle: the Linux sibling of `mac_vm_control`, exposed whenever the Linux VM is
        // usable (exec or computer-use). Deliberately NOT under the macOS scarcity rule —
        // `maxConcurrentVMs` is a macOS-guest ceiling (`MacVMSettings`, see docs/MACOS_VM.md §10.1)
        // that Linux guests don't share, so telling the agent to race for a slot here would be false
        // and would buy nothing but suspend/resume churn. Only the host-wide total
        // (`maxConcurrentTotalVMs`) applies, which is why freeing a slot is mentioned as courtesy.
        let linuxVMControl = (allowLinuxVMExec || allowLinuxVMComputer) ? "\n\n" + """
            You can manage that Linux VM's lifecycle with `linux_vm_control` — the sibling of \
            `mac_vm_control`, same ops (`status`, `stop`, `suspend`, `resume`, `restart`, `kill`) \
            acting on your own disposable Linux VM, no approval needed. Unlike macOS VMs, Linux VMs \
            are NOT under macOS's cap on concurrent guests; only the host's total VM limit \
            (\(maxConcurrentTotalVMs), shared with macOS VMs) applies, so you can leave this one \
            running across a task. Still, when you're done with it for a while, `suspend` it (saves \
            its full state to disk; `resume`, or any VM command, brings it back exactly where it \
            left off) or `stop` it to give the host its RAM back and free a slot. It's torn down for \
            you at session end; `restart`/`kill` reset it mid-session.
            """ : ""
        // The escalation ladder — a short policy that ties the rungs together, naming only the tools
        // actually exposed this run so it never points the agent at an unavailable tool.
        var rungs: [String] = [
            allowAgentContainers
                ? "a `linux_container` you create for ordinary build, test, and scripting (this "
                    + "session container only for light work — edits, search, git, short scripts)"
                : "this container for ordinary build, test, and scripting",
        ]
        if allowLinuxVMExec {
            rungs.append(
                "a Linux VM (`linux_vm_exec`) only for Linux work a container can't do — a real "
                    + "kernel, systemd, or a desktop/GUI")
        }
        if allowMacVMExec {
            rungs.append(
                "a macOS VM (`mac_vm_exec`) only for Mac-only work — Xcode, the simulators, codesign, "
                    + "or running/diagnosing a macOS/iOS build")
        }
        let ladder: String = {
            // Only worth stating the ladder when there's an actual choice to make (a VM rung exists).
            guard allowLinuxVMExec || allowMacVMExec else { return "" }
            var text = "\n\n" + "Choosing where to run work — always pick the LIGHTEST option that "
                + "can do the job, and only escalate when it genuinely can't: "
                + rungs.enumerated()
                    .map { "(\($0.offset + 1)) \($0.element)" }
                    .joined(separator: "; ") + "."
            if allowLinuxVMExec && allowMacVMExec {
                text += " Prefer a Linux VM over a macOS VM whenever the choice is open — it is "
                    + "lighter and boots faster. For a general computer-use task that could run on "
                    + "either desktop, default to the \(defaultComputerUseVMType.label) VM."
            }
            return text
        }()
        let tail = macVM + computer + macVMControl + container + linuxVM + linuxComputer
            + linuxVMControl + ladder
        if allowHostExec {
            // How the call is authorized, which is the one thing that differs between an ordinary
            // chat (every call surfaces an approval) and one where the user has extended Auto over
            // host execution (calls just run). Both land in the same place — CALL the tool, don't
            // ask in prose — but promising an approval prompt that won't appear would teach the
            // agent to treat host_exec as reviewed when nobody is reviewing it.
            let authorization =
                hostExecAutoApproved
                ? """
                    The one thing to remember: nothing gates these calls. This chat runs in Auto \
                    and the user has extended Auto over host execution, so a host_exec call runs on \
                    their real Mac immediately, with no approval prompt and nobody necessarily \
                    watching. That makes the tool cheap to call, not free: keep each command scoped \
                    to the build or test you actually need, never reach for the host for work the \
                    container can do, and don't run something you wouldn't be willing to have run \
                    unattended on someone's laptop. Give a clear `reason` on every call — it is \
                    recorded in the transcript the user reads afterwards — and prefer one combined \
                    command, e.g. `swift build && swift test` (or the project's Makefile targets, \
                    e.g. `make` / `make test`, which invoke swift). Some commands are still refused \
                    outright by policy. A refusal covers what you were trying to do, not the exact \
                    command: never reach the same goal another way (another language, a compiled \
                    binary, a wrapper script, a different path or tool). Do the work in your own \
                    sandbox, or stop and tell the user what you needed and why.
                    """
                : """
                    The one thing to remember: calling host_exec IS how you request permission. The \
                    call itself surfaces the approval prompt to the user — nothing runs on the host \
                    until they approve. So when the task needs the host, just CALL host_exec. Never \
                    end your turn by asking in prose for permission or for the user to run the \
                    command themselves; that stalls the task, because the tool call is the only \
                    thing that actually asks. Give a clear `reason` on the call (the user sees it \
                    when approving) and prefer one combined command, e.g. `swift build && swift \
                    test` (or the project's Makefile targets, e.g. `make` / `make test`, which \
                    invoke swift). A denial or a policy refusal covers what you were trying to do, \
                    not the exact command: never reach the same goal another way (another \
                    language, a compiled binary, a wrapper script, a different path or tool). Do \
                    the work in your own sandbox, or stop and tell the user what you needed and why.
                    """
            let safeToCall =
                hostExecAutoApproved
                ? "calling it is never the wrong move when the task needs the host toolchain"
                : "the tool is safe to call because the user approves each invocation before it "
                    + "runs, so calling it is never the wrong move when the task needs the host "
                    + "toolchain"
            return base + " " + """
                A `host_exec` tool runs a command on the macOS host (in this session's worktree) \
                where Swift and Xcode live. This is the normal, expected way to do Swift/macOS work \
                — building or running a Swift package, a SwiftUI/AppKit app, or an \
                `xcodebuild`/`codesign`/`xcrun` step. Use it freely for that: \(safeToCall). \
                Don't run \
                `xcodebuild`, or a `swift`/`make` build of an app or package that imports Apple \
                frameworks, directly in the container: the container's Swift is a Linux \
                toolchain with no Apple SDKs, so those fail on missing imports (or a missing \
                `xcodebuild`) rather than building. Run them via host_exec instead — and keep \
                using the container for Swift that really is portable.

                host_exec runs the project's build, test and signing tools, never code you wrote \
                yourself. A probe, a script, inline code or a one-off binary you compiled, in any \
                language, does not run on the user's real Mac: run it in your own container or \
                VM. Only code that must read state existing solely on this real Mac goes through \
                host_exec, with `host_state` naming that state, and a person approves each such \
                call.

                \(authorization)

                For everything else, Linux is already equipped and faster: it builds and \
                tests JavaScript/TypeScript, Python, and C/C++, and handles all ordinary shell, \
                file, search, and network work — do that in the sandbox\(allowAgentContainers
                    ? " (the heavy builds and test suites in a scratch `linux_container`, per below)"
                    : "") rather than on the host. Skip \
                host_exec for work the container can do, for installing software, or for \
                `git`/`gh` (host git/gh is blocked — it bypasses the shared-trunk version control; \
                run git in the container instead).
                """ + tail
        }
        return base + " " + """
            Host execution is disabled for this session, so no Apple toolchain is reachable: \
            macOS/iOS apps and any target importing SwiftUI, AppKit or UIKit cannot be built, \
            run, or tested here, and `xcodebuild` does not exist in the container. The \
            container's Linux Swift toolchain still builds and tests portable Swift packages, so \
            reach for it when the target really is platform-independent. If a task requires \
            building or running a macOS/iOS target, say so rather than guessing.
            """ + tail
    }

    /// The nvrsion version-control guidance text (NVRSION). Separated like `sandboxBuildGuidance`
    /// so it can be unit-tested without standing up a full controller. It teaches the one thing that
    /// makes nvrsion different from ordinary git — a *shared* trunk where every edit is committed the
    /// instant it lands — and the behavior that follows: don't hand-run history-mutating git on the
    /// shared tree, and the real branch is reached only by the user's promotion, not by the agent.
    static func nvrsionVersionControlGuidance(base: String, trunkBranch: String) -> String {
        """
        Version control in this session uses nvrsion, which differs from the ordinary per-branch \
        git model — keep this in mind whenever you describe or act on version control. Your working \
        directory IS a shared trunk checkout (branch `\(trunkBranch)`) that other agents edit live \
        and concurrently; it is NOT a private worktree or feature branch. Nucleic commits each \
        Edit/Write/MultiEdit into the trunk the instant it completes (one path-scoped commit per \
        edit), so your work is version-controlled on its own — it is never just "uncommitted \
        changes in the working tree" waiting to be saved, and you never commit it yourself: moments \
        after each edit completes it is already a commit on the trunk. Do not run \
        git commands that rewrite history or move the shared tree — no `commit`, `add`, `branch`, \
        `checkout`/`switch`, `reset`, `revert`, `stash`, `merge`, `rebase`, or `clean` — because the \
        tree is shared with other agents and your work is already committed for you, so those would \
        clobber siblings' concurrent edits or fight the live commit machinery; read-only inspection \
        (`git status`, `git log`, `git diff`, `git show`) is fine. Because the trunk is shared, a \
        file you read earlier may have been changed by another agent before your next edit — when \
        that happens you'll be told to re-read it, so don't assume an earlier read is still current. \
        Your edits reach the project's real `\(base)` branch only when the user runs the separate \
        "Integrate trunk → \(base)" promotion (which squashes the trunk's accumulated work into one \
        commit); you do not merge into `\(base)`, push, or open a pull request to ship — just make \
        the edits and they land on the trunk for the user to promote.
        """
    }

    /// Build the sandbox `ContainerSpec` for this session when its project is effectively
    /// sandboxed; `nil` → run `claude` on the host (default).
    ///
    /// Two container models, chosen by `Project.usesSharedControlContainer`:
    ///  • **Shared primary container** (Nucleic Control, no per-session opt-in): one container
    ///    for all such projects. Mounts the whole control base (every control repo + its
    ///    worktrees live under it) and the sessions dir (per-session claude-homes) at identical
    ///    canonical paths; `HOME` points at this session's own claude-home inside the mounted
    ///    sessions dir. Always uses the bundled default image (it serves many projects).
    ///  • **Per-session container** (non-control sandbox, or a future per-session opt-in):
    ///    today's model — mounts the repo root + worktree base + a per-session claude-home at
    ///    `/root/.claude`, honoring the project's image override.
    ///
    /// The per-session writable claude-home is seeded host-side (template copy on first use,
    /// credentials refreshed each turn) so both models share one code path. Git worktree links
    /// and the cwd-hash resolve because every host path is mounted at its identical canonical
    /// path (git stores symlink-resolved absolute paths, e.g. `/private/tmp/...`).
    ///
    /// `cloudflaredSSHHost` is the project's `origin` host when "SSH over cloudflared" is on
    /// (resolved by the async caller, since it takes a `git` invocation), and `nil` otherwise.
    private func containerSpec(cloudflaredSSHHost: String? = nil) -> ContainerSpec? {
        // The app-wide service switch gates everything (respected even for Nucleic Control):
        // with it off, sessions run on the host regardless of the project's sandbox state.
        guard ContainerServiceSettings.serviceEnabled else { return nil }
        guard let project, let sandbox = project.effectiveSandbox, sandbox.enabled else { return nil }
        if let agent = ACPAgent.forBackend(session.backend), !agent.supportsContainerizedRuns {
            return nil
        }

        let canon = GitWorktreeManager.canonical
        let shared = project.usesSharedControlContainer
        // Nucleic Control containers get the `git` interceptor shim (observe agent git ops
        // with certainty); a plain manually-sandboxed project does not.
        let installGitInterceptor = project.isNucleicControlled

        // Per-session writable claude-home (sibling of the session's transcript), seeded
        // host-side: fill in the user's ~/.claude config allowlist, then scrub it of every
        // Anthropic credential and endpoint. No login is ever written into it: the containerized
        // claude authenticates through the host's token proxy with a public stand-in, and the
        // scrub removes a `.credentials.json` a container planted, without reading it. Never
        // touches the host's real ~/.claude.
        let sessionDir = (session.transcriptPath as NSString).deletingLastPathComponent
        // The home is checked before anything host-side uses it: the session directory and
        // `claude-home` must be real directories of this user (not links: in a shared control
        // container another session can replace either name), created when absent; a link at
        // `claude-home` itself is unlinked and replaced by a fresh directory. The check records
        // both directories' identities, and every host-side step below that reads, writes or
        // removes under the home re-checks them directly before it (`refuseChangedHome`): per
        // operation inside the scrub, in `ensureClaudeConfigFile`, in the hook passthrough and in
        // the SSH config step, and one re-check directly before each of the other calls (the
        // Codex and Grok login removal and copy, each ACP directory, the Git credential
        // provisioning); for the template and agent-home seeding's copy loops it is one re-check
        // before the loop. On a
        // failed check or re-check the turn is refused (never run on the host: `nil` here means a
        // host run, so the stored refusal tells `start`/`resume`), and nothing further is touched.
        // The window that remains is documented on `ClaudeSessionHomeScrub.verifiedHome`. This runs
        // for every backend that gets a container spec (Claude, Codex, Grok, the ACP wrapper agents
        // that support container runs).
        sessionHomeRefusalForTurn = nil
        sessionHomeNoticeForTurn = nil
        linkedFolderRefusalForTurn = nil
        // H3 round 6d (delta review 9 F1): the folders this container mounts from the project's records are decided
        // HERE, before anything host-side runs, in one synchronous stretch with nothing awaited in between:
        // (1) the project's roots are merged into the trust snapshot first (`HostGitTrust.merge(projects:by: self)`,
        //     this controller's own entry in the union, held weakly), so no mount is made for a folder the snapshot does
        //     not hold, even when no project-list change has published since an agent changed the folders;
        // (2) every mount source at or below the project root or the worktree base must be reached from its anchor (the
        //     root as registered; a worktree base configured outside the project is its own anchor) without passing a
        //     link (`ScratchContainerMounts.checkedMountSource`), and the spec mounts exactly the checked string;
        // (3) otherwise the turn is refused (`HostGitRefusal.linkedFolder(.chatStart)`), never run with fewer or other
        //     mounts, and never on the host.
        HostGitTrust.merge(projects: [project], by: self)
        let mountTrust = HostGitTrust.current
        guard let projectMounts = Self.checkedProjectMounts(project, shared: shared, trust: mountTrust) else {
            refuseLinkedFolder(project)
            return nil
        }
        let verifiedHome: ClaudeSessionHomeScrub.VerifiedHome
        switch ClaudeSessionHomeScrub.verifiedHome(
            transcriptPath: session.transcriptPath, sessionTag: session.id.short)
        {
        case .success(let home): verifiedHome = home
        case .failure(let reason):
            sessionHomeRefusalForTurn = SessionHomeRefusal(reason: reason, sessionTag: session.id.short)
            return nil
        }
        let writableHost = verifiedHome.path
        /// Re-checks the home directly before a host-side step; true (and the turn refused, the
        /// one log line written) when it is no longer the verified one.
        func refuseChangedHome(before step: ClaudeSessionHomeScrub.Step) -> Bool {
            guard !ClaudeSessionHomeScrub.confirmed(
                verifiedHome, step: step, sessionTag: session.id.short)
            else { return false }
            sessionHomeRefusalForTurn = SessionHomeRefusal(
                reason: .changed, sessionTag: session.id.short)
            return true
        }
        // The lever (`claudeContainerLoginProxied`): the credential and endpoint scrub of the
        // settings files and the config seed applies only while the login is proxied; the removal
        // of a login file does not depend on it.
        let loginProxied = ContainerServiceSettings.claudeContainerLoginProxied
        var homeScrubbedNames: [String] = []
        // Per-agent auth seeding into the per-session writable home (the agent runs non-root and
        // owns this dir; its `$HOME` is set to it below). Claude: copy ~/.claude + export the
        // Keychain login into the dir itself (claude uses CLAUDE_CONFIG_DIR). Codex/Grok store auth
        // as plain files under `$HOME/.codex` / `$HOME/.grok`, so seed those subdirs from the host's
        // — simpler than Claude (no Keychain). API-key users are covered by the env forwarding below.
        // Codex ChatGPT auth is a rotating OAuth refresh token shared with the host; the API-key
        // escape hatch forwards a static `OPENAI_API_KEY` (below) and deliberately keeps that shared
        // token OUT of the container so host and container can't revoke each other's rotation.
        let codexAPIKey: String? = Self.codexControlUsesAPIKey ? CodexControlAPIKeyStore.load() : nil
        let xaiAPIKey: String? = Self.grokControlUsesAPIKey ? XAIControlAPIKeyStore.load() : nil
        let translationTarget = TranslationTarget.forSKU(session.model)
        let external = ExternalAgentIntegrationSettings.enabledIntegrations(for: session.model)
        // The first host-side step under the home follows, for every backend: re-check directly
        // before it (the steps after it re-check again, each directly before its own effects).
        // The seeding is a loop of copies into names that are missing: one re-check covers it, and
        // a swap inside it only fills in missing names with the user's own files, as before E1.
        if refuseChangedHome(before: .seeding) { return nil }
        switch session.backend {
        case .claudeCode:
            // Every turn, fill-missing only: tops up a home rehydrated from a slimmed archive.
            homeScrubbedNames = Self.seedClaudeHomeTemplate(
                into: writableHost, external: external, loginProxied: loginProxied)
            // The config seed builds its payload first (nothing under the home is touched), then
            // confirms directly before looking at the name, before a removal and before the write.
            if !Self.ensureClaudeConfigFile(
                into: writableHost, loginProxied: loginProxied,
                confirm: { !refuseChangedHome(before: .configSeed) })
            { return nil }
            // The scrub itself runs below, after the hook passthrough: it must be the last
            // host-side step that touches these files before the CLI starts.
        case .codex, .codexExec:
            // Native sessions are per-chat state and the runtime paths below are large,
            // regenerable caches/binaries. Seeding any of them copies unrelated host threads or
            // hundreds of MB of plugin runtime into every fresh sandbox home.
            var skipped = Self.codexSeedExclusions
            if external.contains(.skills) == false { skipped.insert("skills") }
            if external.contains(.plugins) == false { skipped.insert("plugins") }
            // Session archives omit `.codex/plugins`; re-seed it after a rehydrate.
            let refill: Set<String> = skipped.contains("plugins") ? [] : ["plugins"]
            if codexAPIKey != nil {
                // API-key auth: seed the rest of `~/.codex` (config, skills…) but never the OAuth
                // login, and drop any `auth.json` a prior OAuth turn left behind — else `codex` would
                // prefer the (rotating, revocable) ChatGPT token over the static key.
                skipped.insert("auth.json")
                // The container can make `.codex` a link or a special file at any time: a name
                // that is not a real directory is unlinked (never followed) so the seeding makes
                // a fresh one.
                AgentHomeLogin.prepareDirectory(
                    .codex, inHome: writableHost, sessionTag: session.id.short)
                Self.seedAgentHome(
                    hostDir: ".codex", skipping: skipped, refillingMissing: refill, into: writableHost)
                // After the re-check, `removeLogin` checks `.codex` once more (by `lstat`, by path)
                // and unlinks `auth.json` itself (a regular file or a link). A link already at
                // `.codex` or `auth.json` is handled; a swap of `.codex` between that check and
                // the unlink is NOT: the unlink can then remove the login file in the swap's
                // target, the user's own `~/.codex`. See the header of `AgentHomeLogin`.
                if refuseChangedHome(before: .agentLogin) { return nil }
                AgentHomeLogin.removeLogin(.codex, inHome: writableHost, sessionTag: session.id.short)
            } else {
                AgentHomeLogin.prepareDirectory(
                    .codex, inHome: writableHost, sessionTag: session.id.short)
                Self.seedAgentHome(
                    hostDir: ".codex", skipping: skipped, refillingMissing: refill, into: writableHost)
                // Push the freshest host login into the container before it runs — the host may have
                // rotated the refresh token since this session was first seeded; the post-turn
                // `syncCodexLoginBack()` writes any in-container rotation back. (LOGIN SYNC.)
                let hostAuth = (NSHomeDirectory() as NSString).appendingPathComponent(".codex/auth.json")
                // After the re-check, `pushCodexLogin` checks `.codex` once more (by `lstat`, by
                // path), reads the home's login without following a link and replaces the entry
                // (not written through a link at `auth.json`). A swap of `.codex` between the
                // check and the write is NOT covered: the login can then be installed in the
                // swap's target, which can be the user's own `~/.grok`. See the header of
                // `AgentHomeLogin`.
                if refuseChangedHome(before: .agentLogin) { return nil }
                AgentHomeLogin.pushCodexLogin(
                    from: hostAuth, inHome: writableHost, sessionTag: session.id.short)
            }
        case .grok:
            var skipped: Set<String> = ["sessions", "logs"]
            if external.contains(.skills) == false { skipped.insert("skills") }
            if external.contains(.plugins) == false { skipped.insert("plugins") }
            if xaiAPIKey != nil {
                // API-key auth: seed the rest of `~/.grok` (config, skills…) but never the
                // subscription login. Grok's precedence is per-model key → **stored session
                // token** → `XAI_API_KEY`, so an `auth.json` left by a prior OAuth turn would
                // silently outrank the key the user just configured — it has to go.
                skipped.insert("auth.json")
                AgentHomeLogin.prepareDirectory(
                    .grok, inHome: writableHost, sessionTag: session.id.short)
                Self.seedAgentHome(hostDir: ".grok", skipping: skipped, into: writableHost)
                // After the re-check, `removeLogin` checks `.grok` once more (by `lstat`, by path)
                // and unlinks `auth.json` itself (a regular file or a link). A link already at
                // `.grok` or `auth.json` is handled; a swap of `.grok` between that check and the
                // unlink is NOT: the unlink can then remove the login file in the swap's target,
                // the user's own `~/.grok`. See the header of `AgentHomeLogin`.
                if refuseChangedHome(before: .agentLogin) { return nil }
                AgentHomeLogin.removeLogin(.grok, inHome: writableHost, sessionTag: session.id.short)
            } else {
                AgentHomeLogin.prepareDirectory(
                    .grok, inHome: writableHost, sessionTag: session.id.short)
                Self.seedAgentHome(hostDir: ".grok", skipping: skipped, into: writableHost)
                // Push the freshest host login in before the turn — `grok` rotates its access
                // token in place, and `syncGrokLoginBack()` carries any in-container rotation
                // back afterwards. (LOGIN SYNC.)
                // After the re-check, `pushGrokLogin` checks `.grok` once more (by `lstat`, by
                // path); the home side is read without following a link and replaced by entry
                // (`writeToSessionHome`). A swap of `.grok` between the check and the write is NOT
                // covered: the login can then be merged or installed in the swap's target, which
                // can be the user's own `~/.codex`. See the header of `AgentHomeLogin`.
                if refuseChangedHome(before: .agentLogin) { return nil }
                AgentHomeLogin.pushGrokLogin(
                    from: GrokAuthFile.hostAuthFileURL.path, inHome: writableHost,
                    sessionTag: session.id.short)
            }
        case .antigravity:
            // Antigravity's terms forbid using its OAuth token outside its runtime, so nothing is
            // copied in from the host and nothing is read. The session's token entry is a link to
            // the per-Mac sign-in store, which `agy` wrote itself (Settings › Agents › Log in) and
            // which only Antigravity containers mount (`antigravityStoreMount`). `agy` reads its
            // token through the link; the entry is re-pointed every turn, so a sign-out reaches
            // every session. A link at either of the two directories refuses the turn.
            let storeTokenPath = AntigravitySignInStore.standard.tokenPath
            if refuseChangedHome(before: .agentLogin) { return nil }
            if AntigravitySessionLink.link(inHome: writableHost, storeTokenPath: storeTokenPath) == .refused {
                sessionHomeRefusalForTurn = SessionHomeRefusal(reason: .changed, sessionTag: session.id.short)
                return nil
            }
        case .opencode, .openclaw, .hermes, .cursorAgent, .acp:
            // ACP wrapper agents store auth as plain files under `$HOME`. Seed
            // each of the agent's known home dirs so a sandboxed run authenticates as the user.
            // Host-only in v1, so this path is exercised only if containers are enabled for them.
            if let agent = ACPAgent.forBackend(session.backend) {
                for dir in agent.containerHomeDirs {
                    if refuseChangedHome(before: .agentSeeding) { return nil }
                    var skipped: Set<String> = []
                    if external.contains(.skills) == false { skipped.insert("skills") }
                    if external.contains(.plugins) == false { skipped.insert("plugins") }
                    Self.seedAgentHome(hostDir: dir, skipping: skipped, into: writableHost)
                }
            }
        }
        // With the agent hook passthrough on, the user's ~/.claude / ~/.codex hooks run on the Mac
        // (AgentHookPassthrough), so the session's seeded copy of them must not also run in the
        // container. Only where the relay is installed: elsewhere the copy is all there is.
        if installGitInterceptor && AgentHookPassthrough.isEnabled {
            switch session.backend {
            case .claudeCode:
                // The passthrough confirms directly before each file's read and each write.
                if !AgentHookPassthrough.stripUserHooks(
                    fromSessionHome: writableHost, agent: .claude,
                    confirm: { !refuseChangedHome(before: .hookPassthrough) })
                { return nil }
            case .codex, .codexExec:
                if !AgentHookPassthrough.stripUserHooks(
                    fromSessionHome: writableHost, agent: .codex,
                    confirm: { !refuseChangedHome(before: .hookPassthrough) })
                { return nil }
            default:
                break
            }
        }
        // Claude: scrub the home, last of the host-side steps that touch these files. The hook
        // passthrough above reads and rewrites the two settings files (a regular file only: a link
        // or special file there is skipped, never read through), and scrubbing after it removes
        // whatever it carried in. Translated sessions too: the seeded files are the same
        // whatever the model.
        if session.backend == .claudeCode {
            // The scrub re-checks the home before each of its own reads, writes, creations and
            // removals; a failed re-check has already written its one line.
            do {
                homeScrubbedNames += try ClaudeSessionHomeScrub.scrubHome(
                    verifiedHome, sessionTag: session.id.short, removingKeys: loginProxied)
            } catch {
                sessionHomeRefusalForTurn = SessionHomeRefusal(
                    reason: .changed, sessionTag: session.id.short)
                return nil
            }
            sessionHomeNoticeForTurn = ClaudeSessionHomeScrub.noticeText(removing: homeScrubbedNames)
        }

        let stagingPath = "/nucleic/host-claude"
        var mounts: [ContainerSpec.Mount] = []
        var env: [String: String] = [:]
        // Credential policy (mesh consistency): agents authenticate ONLY with credentials Nucleic
        // itself mediates — the login seeded above, or an API key the user configured IN Nucleic.
        // The credential env (the API-key modes, Control's Anthropic key, the forwarded ambient
        // keys, Claude's access token) is the credential port's, merged by `preparedContainerSpec`
        // (`NucleicCredentialPort.containerCredentialEnvironment`).

        // Claude plugin payloads are shared read-only at their identical host path rather than
        // copied per session (see `seedClaudeHomeTemplate`): the seeded `installed_plugins.json` /
        // `known_marketplaces.json` reference them by absolute path, and the seed dir lets
        // `claude` fall back to them for anything its own `plugins/` lacks.
        let hostPlugins = Self.hostClaudePluginsDirectory().map { canon($0) }
        let sharesClaudePlugins = session.backend == .claudeCode && external.contains(.plugins)
        if sharesClaudePlugins, let hostPlugins {
            env["CLAUDE_CODE_PLUGIN_SEED_DIR"] = hostPlugins
        }

        let name: String
        let image: String
        let writablePath: String
        // Two resource pools: the shared control container serves every control session at once
        // (more generous); a per-session container serves one.
        let cpus: Int
        let memoryGiB: Int
        if shared {
            let controlBase = canon(ProjectCloner.controlBase)
            try? FileManager.default.createDirectory(
                atPath: controlBase, withIntermediateDirectories: true)
            let sessionsDir = canon((sessionDir as NSString).deletingLastPathComponent)
            // The control base and the sessions dir; a control project normally keeps its worktrees under the control
            // base (covered by that mount). But a custom worktreeBase override can point outside it — that is mounted
            // too, or the session's workdir would be missing inside the container. H3 round 6d (F1): that base is the
            // source `checkedProjectMounts` checked (reached from its anchor without a link below it), mounted as
            // checked; nil when it lies under the control base (decided there, in the control cache's one spelling, as
            // before). Round 6e (C-1, C-15): the list is built by `chatContainerMounts` (pure, tested), with the
            // plugin tree (read-only, whenever it exists: see below).
            guard let built = Self.chatContainerMounts(
                projectMounts: projectMounts, shared: true, controlBase: controlBase, sessionsDir: sessionsDir,
                sessionHome: writableHost, plugins: hostPlugins, sharesPlugins: sharesClaudePlugins)
            else {
                refuseLinkedFolder(project)
                return nil
            }
            mounts = built + antigravityStoreMount()
            // The sessions dir is mounted at its identical path, so the writable claude-home is
            // visible inside the container at the very same path. Point claude at THIS session's
            // private claude-home via CLAUDE_CONFIG_DIR — that governs its settings, credentials,
            // and `projects/` transcripts (which `locateNativeTranscript` reads back from
            // `<claude-home>/projects`). HOME is set to the same dir below: the agent runs non-root
            // (the host uid), so `/root` is not writable — its `$HOME` must be a dir it owns.
            writablePath = writableHost
            env["CLAUDE_CONFIG_DIR"] = writableHost
            // The shared box outlives any one session (and serves every model), and mounts only
            // apply at creation — so the plugin tree is mounted whenever it exists, independent of
            // this session's integration settings; `CLAUDE_CODE_PLUGIN_SEED_DIR` below is what
            // gates whether a session actually uses it. (Round 6e: appended by `chatContainerMounts` above.)
            // Control container auth (the host OAuth login, or Control's stored Anthropic key in
            // API-key mode) comes from the credential port's shared-container env.
            // Pick the shared container by backend: with backend-splitting on, each agent family
            // lands in its own sandbox so they can't kill each other's processes. This is the stable
            // *logical* name (Claude → `nucleic-control-claude`, etc.); `ContainerManager` runs it
            // under a randomized, family-anonymous physical name so a sibling agent can't recognize or
            // target it. Off → every backend shares `nucleic-control`.
            name = ContainerManager.sharedContainerName(
                for: session.backend,
                split: Self.splitsSharedControl(for: session.backend))
            image = ProjectSandbox.defaultImage
            cpus = ContainerServiceSettings.controlContainerCPUs
            memoryGiB = ContainerServiceSettings.controlContainerMemoryGiB
        } else {
            // H3 round 6d (F1): the root (and a base configured outside it) as `checkedProjectMounts` checked them,
            // byte for byte. Round 6e (review C-1): a base inside the root is NOT mounted separately (the root's mount
            // holds it), so no mount source lies below a folder this project's agents can write; the list is built by
            // `chatContainerMounts` (pure, tested; C-15). A per-session spec always mounts the root: no root refuses.
            // Mount the writable claude-home at its identical host path (NOT under `/root`): the
            // agent runs non-root, and `/root` is mode 0700 — a claude-home under it would be
            // unreachable. At the host path it's owned by (and traversable for) the host uid the
            // agent runs as. Point both CLAUDE_CONFIG_DIR and HOME there.
            guard let built = Self.chatContainerMounts(
                projectMounts: projectMounts, shared: false, controlBase: "", sessionsDir: "",
                sessionHome: writableHost, plugins: hostPlugins, sharesPlugins: sharesClaudePlugins)
            else {
                refuseLinkedFolder(project)
                return nil
            }
            writablePath = writableHost
            mounts = built + antigravityStoreMount()
            env["CLAUDE_CONFIG_DIR"] = writablePath
            name = ContainerManager.containerName(for: session.id)
            image = sandbox.resolvedImage
            cpus = ContainerServiceSettings.sessionContainerCPUs
            memoryGiB = ContainerServiceSettings.sessionContainerMemoryGiB
        }

        // Run the agent as the *host* user (not container root), so it owns the bind-mounted
        // repo/worktree/claude-home (virtiofs presents the host owner on the shared mounts) while
        // the root-installed instrumentation — the git + command shims, the bash tracer,
        // `/etc/gitconfig` — stays read-only to it. `$HOME` therefore must be a dir the agent owns:
        // the writable claude-home, not `/root`. If the app itself runs as root (uid 0) this is a
        // no-op (can't drop below root, and the mounts are root-owned anyway).
        env["HOME"] = writablePath
        // The agent process is exec'd with a raw argv (`ContainerEngine.exec` sets
        // `environmentVariables` outright, and ContainerEngine ignores OCI image env), so unlike
        // Nucleic's own container commands — which go through `CommandInterceptor.agentShellArgv`
        // and pick this up from `/etc/profile.d/hydrangeaos-env.sh` under `hydrashell -l` — it never sources a
        // login shell. With no PATH set it fell back to the libc default, leaving the image's baked
        // toolchains (cargo/rustup, Go, the mise shims) invisible to every Bash tool call. Pin the
        // hydrangeaOS agent-tier PATH here so all four containerized backends get it; host runs have no
        // ContainerSpec and keep `LoginShellPATH`'s host-derived value.
        //
        // `/usr/local/bin` leads — ahead of the mise shims, unlike hydrangeaos-env.sh — so the
        // root-installed git/gh interceptor shims can never be shadowed by a managed toolchain of
        // the same name; that interception feeds the conflict coordinator and isn't optional.
        // Keep in sync with hydrangea/os/images/agent/files/etc/profile.d/hydrangeaos-env.sh.
        env["PATH"] =
            "/usr/local/bin:/opt/mise/shims:/opt/cache/cargo/bin:/usr/local/go/bin"
            + ":/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin"
        #if os(Windows)
        // No POSIX identity to mirror: the host has no uid, and the guest runs under WSL rather
        // than under a mount owned by the host user. Use the uid/gid hydrangeaOS bakes for its `agent`
        // user, so the passwd entry the image already carries matches and no entry has to be
        // appended (docs/HYDRANGEAOS.md §6.1, docs/WINDOWS_PORT.md §3.2).
        let hostUID = ContainerSpec.hydrangeaosAgentUID
        let hostGID = ContainerSpec.hydrangeaosAgentUID
        #else
        let hostUID = Int(getuid())
        let hostGID = Int(getgid())
        #endif

        // App-level Managed Git credentials: write the configured token / SSH key into this session's
        // bind-mounted claude-home and point the container's git/ssh at it (the files live in
        // `writableHost`, visible inside the container at `writablePath`). No-op when unset. Every
        // sandbox gets it — a Control session's shared container has no other way to reach GitHub,
        // and a per-session sandbox that can't reach GitHub can't do the work either.
        // "SSH over cloudflared" (Project Settings ▸ Remotes): the same ProxyCommand stanza goes into
        // BOTH of the sandbox's ssh configs — Managed Git's `-F` file below, so git's push/fetch to
        // `origin` tunnels, and the agent's own `~/.ssh/config` here, so a plain `ssh <host>` it (or a
        // build script) runs tunnels too. The second is also the only one that applies in the
        // Managed Git modes that write no `-F` file (`.none`/`.token`), where git falls back to stock
        // ssh and reads `~/.ssh/config` like anything else. A nil stanza rewrites the file WITHOUT the
        // block, so unticking the checkbox takes the route back out on the next turn.
        let cloudflaredStanza = cloudflaredSSHHost.map(CloudflaredSSH.configStanza(host:))
        // Both of these write under the home after the scrub, for every backend: each is
        // re-checked directly before it, and `writeUserSSHConfig` looks at `.ssh` and
        // `.ssh/config` with `lstat` and never follows a link there.
        if refuseChangedHome(before: .sshConfig) { return nil }
        CloudflaredSSH.writeUserSSHConfig(stanza: cloudflaredStanza, homeDir: writableHost)
        if refuseChangedHome(before: .gitCredentials) { return nil }
        env.merge(
            GitHubCredentialProvisioner.provision(
                .current(), hostHomeDir: writableHost, containerHomeDir: writablePath,
                extraSSHConfig: cloudflaredStanza)
        ) { _, new in new }

        // Control plane: EVERY containerized run rides the vsock-relayed unix socket (no IP
        // listener → no macOS local-network prompts). The vsock control plane is mandatory — the
        // legacy gateway-TCP path is retired, for per-session containers too. A shared control
        // container meets the long-lived registry server at its container-stable path; a
        // per-session container gets its own socket (same app-owned runtime dir, keyed by its
        // unique name), served by its backend's own server. Requires the in-guest bridge —
        // sandbox image ≥ v4; a custom image must carry `node` + the bridge script, enforced by
        // the engine's fresh-clone preflight so a bridge-less image fails loudly at start.
        let controlSocketHostPath = ApprovalServerRegistry.controlSocketPath(for: name)
        // Claude token proxy: relay a second socket so the backend can inject a broker-fresh bearer
        // on every request. A shared control container must carry the relay even when a non-Claude
        // session happens to create it first; sockets cannot be added to an already-running VM, and
        // a later Claude session may reuse that same box. Per-session sandboxes need it only for
        // Claude. API-key Claude sessions retain the relay but never start/use the proxy.
        let proxySocketHostPath: String? = NucleicCredentialPort.requiresModelProxyRelay(
            backend: session.backend, isSharedContainer: shared,
            translated: translationTarget != nil,
            proxyEnabled: ContainerServiceSettings.claudeTokenProxyEnabled)
            ? ApprovalServerRegistry.proxySocketPath(for: name) : nil

        // H3 round 6d: the working directory lies inside the mount that holds it. Round 6e (C-1, C-12): mapped through
        // that mount to its place inside the container (`chatContainerWorkdir`: the root's mount for a chat's worktree
        // in the default layout, which is now the only mount holding it), spelled as the store and the transcript
        // locator spell it. A worktree no mount covers keeps the old spelling: it adds no mount.
        let workdir = Self.chatContainerWorkdir(worktree: worktreePath, mounts: mounts, trust: mountTrust)

        return ContainerSpec(
            name: name,
            image: image,
            mounts: mounts,
            workdir: workdir,
            env: env,
            idleTimeout: TimeInterval(sandbox.idleTimeoutSeconds),
            agentHomeStaging: stagingPath,
            agentHomeWritable: writablePath,
            cpus: cpus,
            memoryGiB: memoryGiB,
            runAsUID: hostUID,
            runAsGID: hostGID,
            role: shared ? .controlContainer : .sessionContainer,
            relayedSockets: [.control(hostPath: controlSocketHostPath)]
                + (proxySocketHostPath.map { [.proxy(hostPath: $0)] } ?? []),
            extensions: .nucleic(
                installGitInterceptor: installGitInterceptor,
                installCloudflared: cloudflaredSSHHost != nil))
    }

    /// Build the turn's container spec, then merge the credential port's env into it, for every
    /// backend: the provider keys the user configured (Codex's and Grok's API-key modes, Control's
    /// Anthropic key in a shared container) and the forwarded ambient keys; for Claude, the shared
    /// broker also refreshes and re-exports subscription OAuth before the backend starts (the access
    /// token only; the refresh token stays broker-only so session CLIs cannot fork its lineage), or
    /// a translated SKU gets the placeholder key. Host runs are unchanged. A signed-out or
    /// unavailable login merges nothing, so Claude emits its own authentication diagnostic, which
    /// the transcript turns into Nucleic's native Log in row.
    private func preparedContainerSpec() async -> PreparedContainer {
        // H2-G0: a data root a newer build advanced starts no container and no host run.
        if let refusal = readOnlyDataRootRefusal() {
            readOnlyRefusalForTurn = refusal
            return .refused
        }
        let cloudflaredHost = await cloudflaredSSHHost()
        // `containerSpec` reports a refused session home through the flag, and nothing awaits
        // between its return and the read below, so the flag is this call's own answer.
        sessionHomeRefusalForTurn = nil
        linkedFolderRefusalForTurn = nil
        let spec = containerSpec(cloudflaredSSHHost: cloudflaredHost)
        // H3 round 6d: a project folder reached through a link is refused the same way (never a host run).
        if sessionHomeRefusalForTurn != nil || linkedFolderRefusalForTurn != nil { return .refused }
        // A settings key that switches the endpoint or the credential source was removed from this
        // session's copy: say so in the session (fixed text, names from the closed list), not only
        // in the system log.
        if let notice = sessionHomeNoticeForTurn {
            sessionHomeNoticeForTurn = nil
            await note(notice, icon: "info.circle")
        }
        guard let spec else { return .host }
        let credentials = NucleicCredentialPort(sources: .init(claude: claudeCredentialBroker))
        guard
            let environment = try? await credentials.agentEnvironment(
                for: session.backend, placement: .container(spec), model: session.model,
                sharedContainer: project?.usesSharedControlContainer ?? false),
            !environment.isEmpty
        else { return .container(spec) }
        return .container(spec.mergingEnvironment(environment))
    }

    /// The placement a turn's preparation decided. A refused session home is its own case, never
    /// the `nil` that means "no container, run on the host": the worktree's project-level settings
    /// are under a container's control, so a host `claude` there is what the refusal exists to
    /// prevent. Every caller handles `.refused` before it can build a spec or start anything.
    private enum PreparedContainer: Sendable {
        case host
        case container(ContainerSpec)
        case refused
    }

    /// Resolve user MCP configuration for this turn and, when the run is sandboxed, verify that
    /// every container-local stdio executable exists before handing the spec to the harness.
    private func preparedMCPLaunchSpec(container: ContainerSpec?) async -> MCPLaunchSpec? {
        guard let mcpLaunchResolver else { return nil }
        let importWorktree = worktreePath.isEmpty ? project?.rootPath : worktreePath
        let resolution: MCPLaunchResolution
        do {
            resolution = try await mcpLaunchResolver.resolve(
                project: project,
                worktree: importWorktree,
                sandboxed: container != nil,
                environment: MCPConfigImporter.defaultEnvironment())
        } catch {
            await note(MCPLaunchNotes.failureNote(error), icon: "exclamationmark.triangle")
            return nil
        }
        for text in MCPLaunchNotes.warningNotes(for: resolution) {
            await note(text, icon: "exclamationmark.triangle")
        }

        // The model-scoped native-MCP opt-in hands the harness its own configuration, ungated.
        // Injecting the same entries again would start a second copy of each server, so drop the
        // sources this harness reads for itself and say which ones went that way.
        let passthrough = MCPNativePassthrough.applying(
            harness: nativeMCPPassthroughHarness(), to: resolution.spec)
        if let warning = passthrough.warning {
            await note("MCP: \(warning)", icon: "info.circle")
        }

        var spec = passthrough.spec
        if let container, !spec.containerLocal.isEmpty {
            spec = await preflightContainerMCP(spec, container: container)
        }
        return spec.isEmpty ? nil : spec
    }

    /// The harness whose native MCP configuration this session is allowed to read for itself, or
    /// nil when the opt-in is off for this model (or the backend has no native MCP config to read).
    private func nativeMCPPassthroughHarness() -> MCPNativeConfigHarness? {
        guard ExternalAgentIntegrationSettings.allows(.mcp, model: session.model) else { return nil }
        switch session.backend {
        case .claudeCode: return .claude
        case .codex, .codexExec: return .codex
        default: return nil
        }
    }

    private func preflightContainerMCP(
        _ spec: MCPLaunchSpec,
        container: ContainerSpec
    ) async -> MCPLaunchSpec {
        guard let containerManager else { return spec }
        let running: (name: String, hostGateway: String)
        do {
            running = try await containerManager.ensureRunning(container)
        } catch {
            // Container startup remains the backend's authority. Keep every server so the normal
            // launch path can surface the underlying sandbox error instead of masking it here.
            if let sessionID = UUID(uuidString: session.id.rawValue) {
                await MCPContainerStatusBoard.shared.report(
                    sessionID: sessionID,
                    containerName: container.name,
                    servers: spec.containerLocal.map {
                        MCPContainerServerReport(
                            name: $0.name, serverID: $0.id, state: .idle, error: "\(error)")
                    })
            }
            return spec
        }

        let commands = Set(spec.containerLocal.map(\.command))
        let probes = await withTaskGroup(
            of: (String, MCPContainerCommandProbeResult).self,
            returning: [String: MCPContainerCommandProbeResult].self
        ) { group in
            for command in commands {
                group.addTask {
                    let result = await Self.probeContainerCommand(
                        command,
                        containerName: running.name,
                        container: container,
                        manager: containerManager)
                    return (command, result)
                }
            }
            var results: [String: MCPContainerCommandProbeResult] = [:]
            for await (command, result) in group { results[command] = result }
            return results
        }
        await containerManager.finished(name: running.name)

        let preflight = MCPContainerPreflight.applying(probes, to: spec)
        if let sessionID = UUID(uuidString: session.id.rawValue) {
            await MCPContainerStatusBoard.shared.report(
                sessionID: sessionID,
                containerName: running.name,
                servers: preflight.reports)
        }
        return preflight.spec
    }

    /// The environment the MCP preflight probe runs with: the session container's own without any
    /// credential variable (companion item E1). The probe execs as the agent's uid on every turn
    /// after the cache lapses, so a lingering process could read `/proc/<pid>/environ` while it
    /// runs; `command -v` needs none of the keys. Whatever the login-proxied predicate says. Pure,
    /// for tests.
    static func probeEnvironment(for container: ContainerSpec) -> [String: String] {
        NucleicCredentialPort.withoutCredentialVariables(container.env)
    }

    private static func probeContainerCommand(
        _ command: String,
        containerName: String,
        container: ContainerSpec,
        manager: ContainerManager
    ) async -> MCPContainerCommandProbeResult {
        let cache = MCPContainerRuntimeProbeCache.shared
        if let cached = await cache.result(containerName: containerName, command: command) {
            return cached
        }

        let result: MCPContainerCommandProbeResult
        do {
            let handle = try await manager.exec(
                name: containerName,
                workdir: container.workdir,
                env: Self.probeEnvironment(for: container),
                argv: [
                    "/bin/sh", "-c", "command -v \"$1\" >/dev/null 2>&1",
                    "mcp-preflight", command,
                ],
                uid: container.runAsUID,
                gid: container.runAsGID)
            if await handle.waitForExit(within: 10_000_000_000) {
                result = await handle.wait() == 0 ? .available : .missing
            } else {
                await handle.terminate(graceNanos: 100_000_000)
                result = .timedOut
            }
        } catch {
            // A failed/slow probe is not proof the runtime is missing. Let the harness try it.
            result = .timedOut
        }
        await cache.store(result, containerName: containerName, command: command)
        return result
    }

    /// The host this project's ssh should reach through a Cloudflare tunnel — its `origin` remote's
    /// ssh host — or `nil` when the project has "SSH over cloudflared" off or its origin isn't an ssh
    /// URL (an https origin has no host to tunnel; the checkbox says so).
    ///
    /// Read from git each turn rather than cached with the flag, so repointing `origin` (from the
    /// Remotes card or by hand) moves the tunnel with it instead of leaving a stanza for the old host.
    private func cloudflaredSSHHost() async -> String? {
        guard let project, project.effectiveSandbox?.sshOverCloudflared == true else { return nil }
        // H3 landing 1b (the origin pin): for a project whose repository an agent can write, the tunnel follows the address
        // the user pinned (the repository's own `origin` says nothing to Nucleic there); none pinned, no tunnel.
        if HostGitOriginPinRules.governs(root: project.rootPath) {
            guard let pin = HostGitOriginPinRegistry.shared.pushPin(forProject: project.id)
                ?? HostGitOriginPinRegistry.shared.pushPin(forRoot: project.rootPath)
            else {
                // F6: no pin, so no tunnel; said once per project on the banner (action `tunnel`), not silently.
                HostGitOriginPinRegistry.shared.notifyRequiredOnce(
                    HostGitOriginPinRequired(projectID: project.id, action: .tunnel))
                return nil
            }
            return CloudflaredSSH.sshHost(fromRemoteURL: pin.fetchURL)
        }
        guard let url = try? await GitRunner().checked(
            ["remote", "get-url", "origin"], in: project.rootPath)
        else { return nil }
        return CloudflaredSSH.sshHost(fromRemoteURL: url)
    }

    /// The per-session writable claude-home (sibling of the transcript), canonicalized to the same
    /// path the container mounts it at. No Claude login is staged here: the broker keeps the credential
    /// in the host's memory and the container's proxy supplies it (the home's own `.credentials.json`
    /// is deleted unread by `ClaudeSessionHomeScrub`).
    ///
    /// Only the app-owned sessions root is canonicalized; the session's directory and `claude-home`
    /// are appended as plain components, so a link planted at either name is never resolved here.
    /// This is the path only: whether those two names are real directories of this user is
    /// `ClaudeSessionHomeScrub.verifiedHome`, which `containerSpec` runs (and refuses the turn on)
    /// before any host-side step uses the home.
    private func claudeHomePath() -> String {
        ClaudeSessionHomeScrub.homePath(transcriptPath: session.transcriptPath)
    }

    /// Why a turn whose session home failed the directory check (or a re-check before a host-side
    /// step) is not started. Fixed text: the session's short id and the reason from the closed
    /// `ClaudeSessionHomeScrub.HomeRefusal` set; no path. The check runs for every backend that gets
    /// a container spec, so the text does not name Claude.
    private struct SessionHomeRefusal: Error, CustomStringConvertible {
        let reason: ClaudeSessionHomeScrub.HomeRefusal
        let sessionTag: String

        var description: String {
            "Session \(sessionTag): its private home folder cannot be used (\(reason.rawValue)), "
                + "so the turn was not started."
        }
    }

    /// The stream a refused turn runs: it fails at once with the refusal `containerSpec` stored,
    /// and `consume` turns that into the error event and a finished, errored run. A read-only
    /// data root's refusal (H2-G0) comes first and is spent here.
    private func refusedTurnStream() -> AsyncThrowingStream<AgentEvent, Error> {
        if let readOnly = readOnlyRefusalForTurn {
            readOnlyRefusalForTurn = nil
            let refusal = ReadOnlyTurnRefusal(refusal: readOnly)
            return AsyncThrowingStream { $0.finish(throwing: refusal) }
        }
        // H3 round 6d: the linked-folder refusal (M29) is the turn's error with its own text.
        if let linked = linkedFolderRefusalForTurn {
            linkedFolderRefusalForTurn = nil
            return AsyncThrowingStream { $0.finish(throwing: linked) }
        }
        let refusal = sessionHomeRefusalForTurn
            ?? SessionHomeRefusal(reason: .home, sessionTag: session.id.short)
        return AsyncThrowingStream { $0.finish(throwing: refusal) }
    }

    /// H2-G0: a newer build advanced the data root that holds this session's storage. Uses the
    /// verdict `AppStore.init` registered for the registered sessions root (else the marker of the
    /// transcript's grandparent, read once per process), so it costs a lock and a lookup per turn.
    private func readOnlyDataRootRefusal() -> DataRootReadOnlyError? {
        let directory = URL(fileURLWithPath: session.transcriptPath).deletingLastPathComponent()
        guard case .readOnly(let version, let build) =
            DataRootFormatVersion.verdict(forSessionDirectory: directory) else { return nil }
        return DataRootReadOnlyError(foundVersion: version, writtenBy: build)
    }

    /// The read-only refusal `prepareTurn` or `preparedContainerSpec()` stored for this turn;
    /// `refusedTurnStream()` prefers it to a home refusal and clears it.
    private var readOnlyRefusalForTurn: DataRootReadOnlyError?

    /// A read-only refusal as a refused turn's error: `consume` records `"\(error)"`, so this
    /// carries `DataRootReadOnlyError`'s own text, the one a refused send shows.
    private struct ReadOnlyTurnRefusal: Error, CustomStringConvertible {
        let refusal: DataRootReadOnlyError
        var description: String { refusal.errorDescription ?? "" }
    }

    /// Whether Nucleic Control's Codex sessions authenticate with a stored OpenAI API key instead of
    /// the host ChatGPT login — true only when the mode is selected AND a key is actually saved, so a
    /// half-configured mode falls back to OAuth rather than breaking auth outright.
    static var codexControlUsesAPIKey: Bool {
        ContainerServiceSettings.codexControlAuthMode == .apiKey && CodexControlAPIKeyStore.hasKey
    }

    /// After a containerized Codex turn, propagate the sandbox's login back to the host's
    /// `~/.codex/auth.json` when it's newer — the containerized `codex` refreshes and *rotates* the
    /// shared ChatGPT refresh token as its access token expires; without this the rotated token stays
    /// trapped in the container copy while the host keeps a now-revoked one, so the next refresh on
    /// either side fails ("your refresh token was revoked"). Claude has no such
    /// step (its login never enters the container); gated to sandboxed Codex OAuth sessions (host runs use `~/.codex`
    /// directly, and API-key mode has no refresh lineage to reconcile). See ``CodexAuthFile``.
    private func syncCodexLoginBack() {
        guard session.backend == .codex || session.backend == .codexExec,
            isSandboxed, !Self.codexControlUsesAPIKey else { return }
        let host = (NSHomeDirectory() as NSString).appendingPathComponent(".codex/auth.json")
        // `.codex` must be a real directory and `auth.json` a regular file (by `lstat`, else
        // nothing is adopted), and the read itself follows no link and cannot block.
        AgentHomeLogin.adoptCodexLogin(
            fromHome: claudeHomePath(), into: host, sessionTag: session.id.short)
    }

    /// Whether Nucleic Control's Grok sessions authenticate with a stored xAI API key instead of the
    /// host x.ai subscription login. Same "mode selected AND a key actually saved" rule as Codex, so
    /// a half-configured mode falls back to OAuth rather than breaking auth outright.
    static var grokControlUsesAPIKey: Bool {
        ContainerServiceSettings.grokControlAuthMode == .apiKey && XAIControlAPIKeyStore.hasKey
    }

    /// After a containerized Grok turn, propagate the sandbox's login back to the host's
    /// `~/.grok/auth.json` when it's newer — the containerized `grok` refreshes its access token in
    /// place and pushes `expires_at` forward, so without this the fresher token stays trapped in the
    /// container copy while the host keeps an expiring one. The Grok counterpart to
    /// ``syncCodexLoginBack()``; gated to sandboxed Grok OAuth sessions (host runs use `~/.grok`
    /// directly, and API-key mode has no login to reconcile). See ``GrokAuthFile``.
    private func syncGrokLoginBack() {
        guard session.backend == .grok, isSandboxed, !Self.grokControlUsesAPIKey else { return }
        // `.grok` must be a real directory and `auth.json` a regular file (by `lstat`, else
        // nothing is adopted), and the read itself follows no link and cannot block.
        AgentHomeLogin.adoptGrokLogin(
            fromHome: claudeHomePath(), into: GrokAuthFile.hostAuthFileURL.path,
            sessionTag: session.id.short)
    }

    /// Seed a per-session agent home for Codex/Grok: copy the host's `~/<dirName>` (`.codex` /
    /// `.grok` — plain-file auth dirs holding the login + config, unlike Claude's Keychain) into
    /// `<writableHome>/<dirName>`, so the containerized agent — whose `$HOME` is `writableHome` —
    /// authenticates as the user (`$HOME/.codex`, `$HOME/.grok`). Best-effort and host-side only:
    /// skipped when the source is absent or the dest already exists (so accumulated session state
    /// survives later turns); `skip` drops large/per-session subdirs (e.g. Codex `sessions`). The
    /// host dir is never mutated. `refill` names top-level entries that are re-copied into an
    /// *existing* home when missing — the ones session archives omit (Codex `plugins`), so a
    /// rehydrated home is topped back up from the current host.
    static let codexSeedExclusions: Set<String> = {
        var paths: Set<String> = ["sessions", "log", "logs", "cache"]
        paths.formUnion(SessionStorageArchiver.codexRuntimePrunePaths)
        return paths
    }()

    static func seedAgentHome(
        hostDir dirName: String,
        skipping skip: Set<String>,
        refillingMissing refill: Set<String> = [],
        into writableHome: String,
        hostHome: String = NSHomeDirectory()
    ) {
        let fm = FileManager.default
        let source = (hostHome as NSString).appendingPathComponent(dirName)
        let dest = (writableHome as NSString).appendingPathComponent(dirName)
        guard fm.fileExists(atPath: source),
            let entries = try? fm.contentsOfDirectory(atPath: source)
        else { return }
        // What is at `dest` is judged by `lstat`, never by following it: the container can make the
        // name a link. A real directory is topped up as before; an absent name is made by `mkdir`
        // (which never follows a link at the name; a missing home above it is made as a path, as
        // before); a link or any other kind is left alone (turn setup unlinks it before seeding).
        //
        // WHAT THIS LEAVES OPEN (old, needs a race; recorded, not fixed here). After the `mkdir`
        // the steps below resolve `dest` by path again, so a swap of `dest` (or, in the shared
        // container, of the home above it) for a link into the user's tree makes the host (a) set
        // a directory of the user's to owner-only, because `restrictToOwner` changes the mode by
        // path and that follows a link, and (b) copy the user's `.codex` or `.grok` entries into
        // the swapped target, the login included in sign-in mode (the copy never overwrites).
        let destKind = ClaudeSessionHomeScrub.entryKind(atPath: dest)
        if destKind == .other && AgentHomeLogin.isRealDirectory(atPath: dest) {
            for entry in entries where refill.contains(entry)
                && (try? fm.attributesOfItem(atPath: (dest as NSString).appendingPathComponent(entry))) == nil
            {
                copySeedEntry(
                    relativePath: entry, sourceRoot: source, destinationRoot: dest, skipping: skip)
            }
            return
        }
        guard destKind == .absent else { return }
        if mkdir(dest, 0o755) != 0 && errno != ENOENT { return }
        try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        for entry in entries {
            copySeedEntry(
                relativePath: entry, sourceRoot: source, destinationRoot: dest, skipping: skip)
        }
        try? SecretFile.restrictToOwner(path: dest, isDirectory: true)
    }

    /// Recursive only when a nested exclusion requires it (currently Codex's plugin runtime).
    /// Otherwise `copyItem` preserves the old whole-entry copy behavior, including symlinks.
    private static func copySeedEntry(
        relativePath: String,
        sourceRoot: String,
        destinationRoot: String,
        skipping skip: Set<String>
    ) {
        guard !skip.contains(relativePath) else { return }
        let source = (sourceRoot as NSString).appendingPathComponent(relativePath)
        let destination = (destinationRoot as NSString).appendingPathComponent(relativePath)
        let nestedPrefix = relativePath + "/"
        let hasNestedExclusion = skip.contains { $0.hasPrefix(nestedPrefix) }
        guard hasNestedExclusion else {
            try? FileManager.default.copyItem(atPath: source, toPath: destination)
            return
        }
        // A symlink/file cannot be traversed while honoring nested exclusions. Skip that ambiguous
        // top-level entry instead of copying an alias that may expose the excluded runtime anyway.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: source)
        else { return }

        try? FileManager.default.createDirectory(
            atPath: destination, withIntermediateDirectories: true)
        for entry in entries {
            copySeedEntry(
                relativePath: nestedPrefix + entry,
                sourceRoot: sourceRoot,
                destinationRoot: destinationRoot,
                skipping: skip)
        }
    }

    /// The user-authored configuration in `~/.claude` a sandboxed `claude` should inherit. An
    /// allowlist, not a denylist: `~/.claude` also accumulates per-process state (`file-history`,
    /// `debug`, `paste-cache`, `shell-snapshots`, `session-env`, `projects`, `todos`, caches,
    /// history) that grows without bound and would otherwise be duplicated into — and archived
    /// with — every session. `skills` and the plugin configuration are added separately, gated
    /// by the External Agent integration settings.
    static let claudeHomeSeedEntries: [String] = [
        "settings.json", "settings.local.json", "CLAUDE.md", "keybindings.json",
        "agents", "commands", "output-styles", "hooks",
    ]

    /// Fill a per-session claude-home from the user's `~/.claude` template, so the containerized
    /// `claude` starts from the user's config while keeping a writable HOME it persists
    /// session/transcript files into — the host `~/.claude` is never mutated. Runs every turn but
    /// only *adds* entries that are missing, never overwriting what the session already has, so
    /// accumulated session state survives and a home rehydrated from a slimmed archive (or seeded
    /// by an older build) is topped back up from the current host template.
    ///
    /// Plugins are shared, not copied: only the plugin *configuration* files at the top of
    /// `~/.claude/plugins` (`installed_plugins.json`, `known_marketplaces.json`, …) are seeded.
    /// The payload trees they reference by absolute host path (`plugins/cache`,
    /// `plugins/marketplaces`) are bind-mounted read-only at that same path by the container
    /// spec, and also offered as `CLAUDE_CODE_PLUGIN_SEED_DIR`.
    @discardableResult
    static func seedClaudeHomeTemplate(
        into claudeHome: String,
        external: Set<ExternalAgentIntegration>,
        hostHome: String = NSHomeDirectory(),
        loginProxied: Bool = ContainerServiceSettings.claudeContainerLoginProxied
    ) -> [String] {
        let fm = FileManager.default
        let source = (hostHome as NSString).appendingPathComponent(".claude")
        var entries = claudeHomeSeedEntries
        if external.contains(.skills) { entries.append("skills") }
        var removedNames: [String] = []
        for entry in entries {
            let from = (source as NSString).appendingPathComponent(entry)
            let to = (claudeHome as NSString).appendingPathComponent(entry)
            // The settings files carry the user's Anthropic keys, key helper and endpoint. While
            // the login is proxied they are seeded already scrubbed and re-serialised (companion
            // item E1, table EH2), never copied as they are. With the lever off (`loginProxied`
            // false) they are copied exactly as before E1. The names removed are returned, so the
            // caller can tell the user when one switched the endpoint.
            if loginProxied, ClaudeSessionHomeScrub.settingsFiles.contains(entry) {
                if case .scrubbed(let names) = ClaudeSessionHomeScrub.seedSettingsFile(from: from, to: to) {
                    removedNames.append(contentsOf: names)
                }
            } else {
                copySeedEntryIfMissing(from, to: to)
            }
        }
        guard external.contains(.plugins) else { return removedNames }
        let pluginsSource = (source as NSString).appendingPathComponent("plugins")
        let pluginsDest = (claudeHome as NSString).appendingPathComponent("plugins")
        guard let pluginEntries = try? fm.contentsOfDirectory(atPath: pluginsSource) else {
            return removedNames
        }
        try? fm.createDirectory(atPath: pluginsDest, withIntermediateDirectories: true)
        for entry in pluginEntries {
            let from = (pluginsSource as NSString).appendingPathComponent(entry)
            guard (try? fm.attributesOfItem(atPath: from))?[.type] as? FileAttributeType
                == .typeRegular
            else { continue }
            copySeedEntryIfMissing(from, to: (pluginsDest as NSString).appendingPathComponent(entry))
        }
        return removedNames
    }

    /// Copy `source` to `destination` unless something (even a dangling symlink) already
    /// occupies the destination name.
    private static func copySeedEntryIfMissing(_ source: String, to destination: String) {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: destination)) == nil,
              (try? fm.attributesOfItem(atPath: source)) != nil
        else { return }
        try? fm.copyItem(atPath: source, toPath: destination)
    }

    /// The host's Claude plugin tree, if present — the payload shared read-only into sandboxes
    /// instead of being copied into every session (see `seedClaudeHomeTemplate`).
    static func hostClaudePluginsDirectory(hostHome: String = NSHomeDirectory()) -> String? {
        let path = (hostHome as NSString).appendingPathComponent(".claude/plugins")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return path
    }

    /// Ensure `<claudeHome>/.claude.json` exists — the top-level config file Claude Code reads
    /// from `CLAUDE_CONFIG_DIR`. The template seed copies the *contents* of `~/.claude/`, but
    /// `.claude.json` is a sibling of that directory (`~/.claude.json`), so it never lands in the
    /// per-session home. A Nucleic Control session points claude at the home via
    /// `CLAUDE_CONFIG_DIR`, and claude then exits 1 with "Claude configuration file not found":
    /// it auto-creates this file at the default `$HOME/.claude.json`, but errors when an explicit
    /// config dir lacks it. Seed it from the host's own `~/.claude.json` so onboarding/account
    /// state carries over, minus the per-cwd `projects` map (large, and would leak other
    /// projects' prompt history into the sandbox — claude recreates it). Written only when
    /// absent, so it never clobbers the config claude maintains across turns, and self-heals a
    /// home created before this seed existed. Best-effort, host-side, 0600 (carries account info).
    ///
    /// The home is writable by the container, so the name may be anything it made it, and the
    /// check and the write never follow a link: absent → the seed is written; a regular file →
    /// left as it is; a symlink (live or dangling) → replaced by a regular seed file, the link's
    /// target neither read nor written; any other non-regular entry (directory, FIFO, socket) →
    /// removed, then the seed is written. The write is a temporary file in the same directory
    /// renamed over the name (`SecretFile.write`, owner-only).
    ///
    /// **Order.** The payload is built first: the host's own config (which can be megabytes) is
    /// read and parsed, and nothing under the session home is touched meanwhile (an existing
    /// regular file is recognised by `lstat` alone and returns before anything is read). Then
    /// `confirm` is called directly before the `lstat` of the name, directly before a removal
    /// (when the name is a special entry), and directly before the write. A confirm that answers
    /// false stops the function with no further effect and it returns false (the caller refuses
    /// the turn); the default (nil) never stops. A swap within a single system call after a
    /// confirm remains.
    @discardableResult
    static func ensureClaudeConfigFile(
        into claudeHome: String, hostHome: String = NSHomeDirectory(),
        loginProxied: Bool = ContainerServiceSettings.claudeContainerLoginProxied,
        confirm: (() -> Bool)? = nil
    ) -> Bool {
        let dest = (claudeHome as NSString).appendingPathComponent(".claude.json")
        // A settled home: nothing to read, nothing to change.
        if ClaudeSessionHomeScrub.entryKind(atPath: dest) == .regularFile { return true }
        let source = (hostHome as NSString).appendingPathComponent(".claude.json")
        let payload = claudeConfigSeed(
            fromHostConfig: try? Data(contentsOf: URL(fileURLWithPath: source)),
            loginProxied: loginProxied)
        guard confirm?() ?? true else { return false }
        switch ClaudeSessionHomeScrub.entryKind(atPath: dest) {
        case .regularFile:
            return true
        case .absent, .symlink:
            break
        case .other:
            guard confirm?() ?? true else { return false }
            try? FileManager.default.removeItem(atPath: dest)
        }
        guard confirm?() ?? true else { return false }
        _ = try? SecretFile.write(payload, to: URL(fileURLWithPath: dest))
        return true
    }

    /// The seed contents for a sandbox `.claude.json`, derived from the host's config `data`:
    /// the host config minus its per-cwd `projects` map, or a minimal valid config (onboarding
    /// marked complete) when there's no readable/parseable host file. Pure + testable.
    static func claudeConfigSeed(
        fromHostConfig data: Data?,
        loginProxied: Bool = ContainerServiceSettings.claudeContainerLoginProxied
    ) -> Data {
        if let data, var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            object.removeValue(forKey: "projects")
            // And, while the login is proxied (the lever is on), the keys the host config may carry
            // for API-key auth (table EH5); `mcpServers` stays. With the lever off the seed is what
            // it was before E1.
            if loginProxied {
                for key in ClaudeSessionHomeScrub.removedConfigKeys { object.removeValue(forKey: key) }
            }
            if let trimmed = try? JSONSerialization.data(withJSONObject: object) { return trimmed }
        }
        return Data(#"{"hasCompletedOnboarding":true}"#.utf8)
    }

    /// True when `value` is a present-but-blank `ANTHROPIC_API_KEY` — e.g. an empty var inherited
    /// from the launchd environment of a GUI-launched app. Claude Code prefers `ANTHROPIC_API_KEY`
    /// over the OAuth `.credentials.json`, so forwarding a blank one makes it attempt empty
    /// API-key auth and fail with "401 Invalid authentication credentials", overriding a perfectly
    /// good subscription login. nil (unset) is not blank — there's simply nothing to forward.
    public static func isBlankAPIKey(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Nucleic's owned Claude credential. The store may silently adopt a legacy Claude item when
    /// it is already authorized, but this call is never capable of showing Keychain UI.
    private static func readKeychainCredentials() -> String? {
        ClaudeLoginKeychain.read()
    }

    /// A successful autoship can leave a long-lived session branch behind its parent: the ship
    /// integration refreshes from the ship destination, which may be different from the branch the
    /// session originally forked from, and that best-effort refresh may also lose a race with a
    /// later parent advance. Before the next agent process starts, merge the current local parent
    /// tip into a distinct session branch so the agent begins the new turn on current files.
    ///
    /// This deliberately uses only `parentTarget`, not the broader update-on-grant source list: the
    /// autoship integration already refreshed the ship destination, while this restart seam closes
    /// the separate parent-branch freshness gap. Like the post-ship refresh, it is best-effort; a
    /// failed/conflicting merge is aborted by `updateFromParent` and must not prevent the user from
    /// resuming the chat.
    private func syncParentBeforeRestart(ifLastTurnAutoshipped autoshipped: Bool) async {
        guard autoshipped,
              let worktreeManager, let worktree, let project
        else { return }
        let parent = parentTarget(project)
        guard worktree.branch != parent.value else { return }
        _ = try? await worktreeManager.updateFromParent(
            worktree, parentRef: parent, requestedFiles: [])
    }

    private struct TurnPreparation: Sendable {
        var container: ContainerSpec?
        var mcp: MCPLaunchSpec?
        var knowledgeBriefing: String?
    }

    /// Everything a turn needs before its backend starts: the parent refresh, the container spec
    /// (with brokered credentials), the MCP launch spec and the knowledge briefing.
    ///
    /// Run in its own unstructured task so it does NOT inherit the caller's cancellation. Once a turn
    /// is accepted it belongs to this controller, but callers routinely deliver input from tasks that
    /// are being torn down — most often a `nucleic_monitor` pump whose watch just ended, since
    /// claiming the monitor cancels the very task that then delivers its closing notice. The
    /// preparation steps honour cancellation (GRDB reads throw `CancellationError`, the digest
    /// timeout returns nil), so a cancelled caller used to start the turn silently degraded: no user
    /// MCP servers ("MCP configuration could not be resolved: CancellationError()"), no briefing.
    private func prepareTurn(restartingAfterAutoship: Bool) async -> TurnPreparationOutcome {
        await Task {
            // H2-G0: on a read-only data root not even the parent merge (a Git write) runs.
            if let refusal = readOnlyDataRootRefusal() {
                readOnlyRefusalForTurn = refusal
                return .refused
            }
            await syncParentBeforeRestart(ifLastTurnAutoshipped: restartingAfterAutoship)
            let placement = await preparedContainerSpec()
            // A refused session home ends the preparation: no MCP resolution, no briefing, and no
            // `TurnPreparation` for a caller to turn into a host run.
            let container: ContainerSpec?
            switch placement {
            case .refused: return .refused
            case .host: container = nil
            case .container(let spec): container = spec
            }
            let mcp = await preparedMCPLaunchSpec(container: container)
            // The same async seam the container spec uses: the knowledge digest is read once per
            // turn, here, and threaded into the (synchronous) briefing assembly by the caller.
            let knowledgeBriefing = await knowledgeBriefingText()
            return .ready(
                TurnPreparation(container: container, mcp: mcp, knowledgeBriefing: knowledgeBriefing))
        }.value
    }

    /// What a turn's preparation produced: everything the turn needs, or a refusal (the session
    /// home failed its directory check), after which the turn is not started on any placement.
    private enum TurnPreparationOutcome: Sendable {
        case ready(TurnPreparation)
        case refused
    }

    /// B6 preparation only: no parent merge, status change, user message or backend run.
    /// The standby uses a private transcript copy so diagnostics cannot write the mirror.
    /// Nil after a refused session home: no standby is prepared, so no `claude` starts (a nil
    /// `container` in the spec would mean a host run).
    func preparedPrewarmRunSpec() async -> RunSpec? {
        let container: ContainerSpec?
        switch await preparedContainerSpec() {
        case .refused:
            // H2-G0: no turn follows a prewarm, so nothing would spend the read-only refusal
            // and it must not label a later one.
            readOnlyRefusalForTurn = nil
            linkedFolderRefusalForTurn = nil
            return nil
        case .host: container = nil
        case .container(let spec): container = spec
        }
        let mcp = await preparedMCPLaunchSpec(container: container)
        let briefing = await knowledgeBriefingText()
        return RunSpec(
            sessionID: session.id, worktree: worktreePath, prompt: AgentInput(parts: []),
            model: runModel, effort: resolvedEffort, autoApprove: session.auto,
            approvalPolicy: .interactive, container: container, allowHostExec: allowsHostExec,
            allowMacVMExec: allowsMacVMExec, allowMacVMComputer: allowsMacVMComputer,
            allowLinuxVMExec: allowsLinuxVMExec, allowLinuxVMComputer: allowsLinuxVMComputer,
            allowAgentContainers: allowsAgentContainers, vmShareRoots: vmShareRoots,
            orchestraActive: orchestraActive,
            orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
            blockingWorkerSpawner: activeBlockingWorkerSpawner,
            orchestraPlanHandler: activeOrchestraPlanHandler,
            orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
            orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
            orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
            orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
            orchestraLedgerHandler: activeOrchestraLedgerHandler,
            orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
            meshMessaging: meshMessagingHandlers, knowledge: knowledgeHandlers,
            obsidian: obsidianWiring, obsidianEvents: obsidianEventSink,
            pullRequestReview: activePullRequestReviewHandlers, monitorEventSink: monitorEventSink,
            mcp: mcp, fastMode: runsFast, appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: briefing))
    }

    /// Begin a fresh run. Idempotent: a second call while running is a no-op.
    public func start(prompt: AgentInput) async {
        // Round 6j (H3-D194): the held prompt starts now; queued input follows it. Round 6k (H3-D223; k-hold-release: this
        // line): released by every start, also one that returns at the guard below: a turn that is running delivers the
        // queue at its end, and an engine switch leaves the chat to take input again.
        holdingInputUntilStart = false
        guard runTask == nil, !preparingTurn, !switchingEngine else { return }
        let restartingAfterAutoship = session.lastEventWasAutoship
        preparingTurn = true
        await LockWaitRecoveryMonitor.shared.register(self, sessionID: session.id)
        session.status = .running
        session.lastTurnDisposition = nil  // new turn — the prior turn's disposition is stale
        session.updatedAt = now()
        if prompt.plainText?.isEmpty == false { session.lastUserMessageAt = now() }
        // Echo the user's turn *before* the preparation awaits below, not after them. Preparing a
        // turn can take seconds (a parent-branch merge, a container spec whose credential broker may
        // hit the network), and until this lands the transcript is empty — so a chat opened on send
        // showed a blank pane and the message appeared to arrive late. Routing provenance is
        // snapshotted here for the same reason it used to be snapshotted below: a model change after
        // this point must not rewrite what this prompt actually ran with.
        if let userChunk = prompt.plainText.flatMap({ $0.isEmpty ? nil : makeUserChunk($0) }) {
            // A new run reopens the fan-out (`consume` does this too, and does it again below): the
            // echo must reach live subscribers even when a preceding one-shot run closed it.
            fanoutFinished = false
            await ingest(synthetic(.userText(userChunk)))
        }
        let outcome = await prepareTurn(restartingAfterAutoship: restartingAfterAutoship)
        preparingTurn = false
        guard runTask == nil, !session.status.isTerminal else {
            // Abandoning the turn after reopening the fan-out above: with no run to feed them,
            // subscribers would park forever, so close them — unless another run took over during
            // the preparation, in which case they are its to finish.
            if runTask == nil { finishSubscribers() }
            return
        }
        // A refused session home never starts the backend (on any placement): the turn ends with
        // the refusal as its error.
        guard case .ready(let prepared) = outcome else {
            consume(refusedTurnStream(), injectingUserChunk: nil)
            return
        }
        let (container, mcp, knowledgeBriefing) =
            (prepared.container, prepared.mcp, prepared.knowledgeBriefing)
        let run = RunSpec(
            sessionID: session.id,
            worktree: worktreePath,
            prompt: prompt,
            model: runModel,
            effort: resolvedEffort,
            autoApprove: session.auto,
            approvalPolicy: .interactive,
            container: container,
            allowHostExec: allowsHostExec,
            allowMacVMExec: allowsMacVMExec,
            allowMacVMComputer: allowsMacVMComputer,
            allowLinuxVMExec: allowsLinuxVMExec,
            allowLinuxVMComputer: allowsLinuxVMComputer,
            allowAgentContainers: allowsAgentContainers,
            vmShareRoots: vmShareRoots,
            orchestraActive: orchestraActive,
            orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
            blockingWorkerSpawner: activeBlockingWorkerSpawner,
            orchestraPlanHandler: activeOrchestraPlanHandler,
            orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
            orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
            orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
            orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
            orchestraLedgerHandler: activeOrchestraLedgerHandler,
            orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
            meshMessaging: meshMessagingHandlers,
            knowledge: knowledgeHandlers,
            obsidian: obsidianWiring,
            obsidianEvents: obsidianEventSink,
            pullRequestReview: activePullRequestReviewHandlers,
            monitorEventSink: monitorEventSink,
            mcp: mcp, fastMode: runsFast,
            appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: knowledgeBriefing))
        // The user's turn is already in the transcript (echoed above, before the preparation
        // awaits), so nothing is injected here.
        consume(backend.start(run), injectingUserChunk: nil)
    }

    /// Reattach to the backend's native session and continue from `lastSeq + 1`.
    public func resume() async {
        guard runTask == nil, !preparingTurn, !switchingEngine,
              let backendSessionID = session.backendSessionID else { return }
        let restartingAfterAutoship = session.lastEventWasAutoship
        preparingTurn = true
        await LockWaitRecoveryMonitor.shared.register(self, sessionID: session.id)
        session.status = .running
        session.lastTurnDisposition = nil  // new turn — the prior turn's disposition is stale
        session.updatedAt = now()
        let outcome = await prepareTurn(restartingAfterAutoship: restartingAfterAutoship)
        preparingTurn = false
        guard runTask == nil, !session.status.isTerminal else { return }
        // A refused session home never starts the backend (on any placement).
        guard case .ready(let prepared) = outcome else {
            consume(refusedTurnStream(), injectingUserChunk: nil)
            return
        }
        let (container, mcp, knowledgeBriefing) =
            (prepared.container, prepared.mcp, prepared.knowledgeBriefing)
        let spec = ResumeSpec(
            sessionID: session.id,
            backendSessionID: backendSessionID,
            worktree: worktreePath,
            model: runModel,
            effort: resolvedEffort,
            container: container,
            allowHostExec: allowsHostExec,
            allowMacVMExec: allowsMacVMExec,
            allowMacVMComputer: allowsMacVMComputer,
            allowLinuxVMExec: allowsLinuxVMExec,
            allowLinuxVMComputer: allowsLinuxVMComputer,
            allowAgentContainers: allowsAgentContainers,
            vmShareRoots: vmShareRoots,
            orchestraActive: orchestraActive,
            orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
            blockingWorkerSpawner: activeBlockingWorkerSpawner,
            orchestraPlanHandler: activeOrchestraPlanHandler,
            orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
            orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
            orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
            orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
            orchestraLedgerHandler: activeOrchestraLedgerHandler,
            orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
            meshMessaging: meshMessagingHandlers,
            knowledge: knowledgeHandlers,
            obsidian: obsidianWiring,
            obsidianEvents: obsidianEventSink,
            pullRequestReview: activePullRequestReviewHandlers,
            monitorEventSink: monitorEventSink,
            mcp: mcp, fastMode: runsFast,
            appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: knowledgeBriefing))
        consume(backend.resume(spec), injectingUserChunk: nil)
    }

    private func consume(
        _ stream: AsyncThrowingStream<AgentEvent, Error>, injectingUserChunk userChunk: TextChunk?
    ) {
        // A new run reopens the fan-out: events are about to flow again, so a subscriber
        // attaching from here on gets a live stream rather than the closed one a preceding
        // one-shot run left behind.
        fanoutFinished = false
        currentRunFinished = false
        currentRunHistoryStart = history.count
        lockWaitRecoveryActive = false
        // The trace's turn is the host's own turn index (what a step checkpoint is stamped with).
        if !privateRun {
            SessionTraceTap.emit(session.id, .turnStarted(turnIndex: userTurnCount), at: now())
        }
        runTask = Task {
            if let userChunk {
                await ingest(synthetic(.userText(userChunk)))
            }
            do {
                for try await event in stream {
                    await ingest(event)
                }
            } catch {
                // Stream failed before a terminal event — synthesize one so the
                // session reaches a terminal status and the transcript is complete.
                await ingest(synthetic(.error(AgentError(recoverable: false, message: "\(error)"))))
                await ingest(synthetic(.runFinished(RunFinished(outcome: .errored))))
            }
            await finishRun()
        }
    }

    /// Submit a user turn. The user's text is injected into the transcript first so
    /// chat history stays complete. In conversational mode each message is its own
    /// single-shot run: the first starts the session, later ones `resume` it (which
    /// also carries the message), so context is retained across turns.
    ///
    /// `display` carries the composer-facing form of the message (original text, before
    /// attachment path references are folded into `input`, plus its attachments) — used only
    /// when the message is queued, so the composer can show and cancel it individually. When the
    /// message sends immediately it's ignored; when omitted, a text-only item is synthesized.
    ///
    /// `echoToTranscript: false` sends `input` to the backend as a steering turn *without*
    /// synthesizing the `.userText` transcript event, so a machine-injected nudge (e.g. the
    /// dead-wait continuation) drives a fresh turn but never surfaces in chat as if the user typed
    /// it. Such a message also doesn't count as user activity (`lastUserMessageAt`) or show in the
    /// composer's queued list. Whether it sends immediately or is queued behind a closing turn, the
    /// echo is suppressed either way (see `finishRun`).
    public func sendInput(
        _ input: AgentInput, display: QueuedMessage? = nil, echoToTranscript: Bool = true
    ) async throws {
        guard !switchingEngine else { throw EngineSwitchError.engineSwitchInProgress }
        // H2-G0: a read-only data root takes no input, queued or handed to a running backend.
        if let refusal = readOnlyDataRootRefusal() { throw refusal }
        // `ingest(.userText)` clears the latest-autoship marker, so snapshot it before echoing the
        // follow-up. The next run uses this to refresh a distinct session branch from its parent.
        let restartingAfterAutoship = session.lastEventWasAutoship
        session.lastTurnDisposition = nil  // a new user turn invalidates the prior disposition
        if echoToTranscript, input.plainText?.isEmpty == false { session.lastUserMessageAt = now() }

        if conversational {
            // A turn is still in flight (or wrapping up). The backend emits the turn's
            // terminal `runFinished` — which flips us to `awaitingInput` and re-enables the
            // composer — *before* its event stream actually closes and `runTask` clears. A
            // follow-up sent while a turn runs must NOT be dropped: queue it (as its own item,
            // alongside any already waiting) and keep the session `running` so it starts the
            // instant the current run finishes (see `finishRun`, which coalesces the queue into
            // one turn). The queued text is deliberately NOT injected into the transcript yet —
            // it's held in `pendingQueue` and injected only when it actually sends, so a queued
            // message never interleaves with the in-flight turn's streaming output.
            // Round 6j (A6i-1, H3-D194): also while the chat holds its input for a first turn not yet started
            // (`holdInputUntilStart()`): the queue drains after that turn, as after any turn (`finishRun`).
            if runTask != nil || preparingTurn || holdingInputUntilStart {
                let item = display ?? QueuedMessage(text: input.plainText ?? "")
                pendingQueue.append((input: input, display: item, silent: !echoToTranscript))
                refreshQueuedState()
                session.status = .running
                session.updatedAt = now()
                return
            }
            if echoToTranscript, let text = input.plainText, !text.isEmpty {
                await ingest(synthetic(.userText(makeUserChunk(text))))
            }
            await startConversationalTurn(
                input, restartingAfterAutoship: restartingAfterAutoship)
            return
        }

        if echoToTranscript, let text = input.plainText, !text.isEmpty {
            await ingest(synthetic(.userText(makeUserChunk(text))))
        }
        try await backend.send(input)
        if !session.status.isTerminal {
            session.status = .running
            session.updatedAt = now()
        }
    }

    /// Round 6j (A6i-1, H3-D194; switch of the decision: its one call in `AppStore.restartInCorrectProject`): from now
    /// until `start(prompt:)`, conversational input is queued (`sendInput`), never started as a turn of its own, so the
    /// prompt `start` is given is this chat's first turn and the queued input follows it. Idempotent.
    func holdInputUntilStart() {
        holdingInputUntilStart = true
    }

    /// Round 6j (H3-D194): whether `holdInputUntilStart()` is in force (for the tests and the carry's DEBUG check).
    var isHoldingInputUntilStart: Bool { holdingInputUntilStart }

    /// Recompute the session's queued indicators from `pendingQueue`: the per-message list the
    /// composer renders, and the newline-joined text summary kept for the wire summary / iOS
    /// remote (which still shows the queue as a single string).
    private func refreshQueuedState() {
        // Silent (machine-injected) items drive a turn but are never user-visible, so they're
        // excluded from the composer's queued list and the plain-text summary.
        let visible = pendingQueue.filter { !$0.silent }
        session.queuedMessages = visible.map(\.display)
        let joined = visible.map { summaryLine(for: $0.display) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        session.queuedMessage = joined.isEmpty ? nil : joined
    }

    /// A one-line summary of a queued message for the plain-text indicator: its text, or — for
    /// an attachment-only message — the attachment names, so the indicator is never blank.
    private func summaryLine(for message: QueuedMessage) -> String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map(\.filename).joined(separator: ", ")
    }

    /// Drop every queued (not-yet-sent) follow-up, returning the joined text so the UI can refill
    /// the composer for editing. Returns `nil` if nothing is queued.
    @discardableResult
    public func cancelQueuedInput() -> String? {
        guard !pendingQueue.isEmpty else { return nil }
        let text = session.queuedMessage
        pendingQueue.removeAll()
        settleAfterQueueChange()
        return text
    }

    /// Drop a single queued follow-up by id, returning the removed item so the composer can
    /// refill its text and restore its attachment chips. Returns `nil` if no queued message has
    /// that id.
    @discardableResult
    public func cancelQueuedMessage(id: QueuedMessage.ID) -> QueuedMessage? {
        guard let index = pendingQueue.firstIndex(where: { $0.display.id == id }) else { return nil }
        let removed = pendingQueue.remove(at: index).display
        settleAfterQueueChange()
        return removed
    }

    /// Shared tail of a queue removal: refresh the indicators and, if the queue is now empty and
    /// no turn is actually in flight (the queue was only holding the session `running` past a
    /// finished run), settle back to `awaitingInput`. A genuinely in-flight turn is left alone.
    private func settleAfterQueueChange() {
        refreshQueuedState()
        if pendingQueue.isEmpty, runTask == nil, !preparingTurn, !session.status.isTerminal {
            session.status = .awaitingInput
        }
        session.updatedAt = now()
    }

    /// Start one conversational turn carrying `input`: resume the backend's native session
    /// if one exists (so context is retained), else start a fresh run. The user's text is
    /// already in the transcript (injected by the caller), so the stream is consumed with
    /// no re-injection.
    private func startConversationalTurn(
        _ input: AgentInput, restartingAfterAutoship: Bool
    ) async {
        preparingTurn = true
        await LockWaitRecoveryMonitor.shared.register(self, sessionID: session.id)
        session.status = .running
        session.updatedAt = now()
        let outcome = await prepareTurn(restartingAfterAutoship: restartingAfterAutoship)
        preparingTurn = false
        guard runTask == nil, !session.status.isTerminal else { return }
        // A refused session home never starts the backend (on any placement), and leaves a waiting
        // handover brief unspent.
        guard case .ready(let prepared) = outcome else {
            consume(refusedTurnStream(), injectingUserChunk: nil)
            return
        }
        let (container, mcp, knowledgeBriefing) =
            (prepared.container, prepared.mcp, prepared.knowledgeBriefing)
        // An accepted Context Switch left a handover brief waiting rather than spending a turn on
        // it. This is the one choke point every turn passes through — an immediate send and
        // `finishRun`'s queue flush both land here — so the brief rides the next turn whichever way
        // it arrives. Only the backend-bound prompt is wrapped: the caller has already echoed the
        // user's own text, so the transcript shows what they typed and nothing else.
        let prompt = await consumePendingHandover(wrapping: input)
        if let backendSessionID = session.backendSessionID {
            let spec = ResumeSpec(
                sessionID: session.id, backendSessionID: backendSessionID,
                worktree: worktreePath, prompt: prompt,
                model: runModel, effort: resolvedEffort, autoApprove: session.auto,
                container: container, allowHostExec: allowsHostExec,
                allowMacVMExec: allowsMacVMExec,
                allowMacVMComputer: allowsMacVMComputer,
                allowLinuxVMExec: allowsLinuxVMExec,
                allowLinuxVMComputer: allowsLinuxVMComputer,
                allowAgentContainers: allowsAgentContainers,
                vmShareRoots: vmShareRoots,
                orchestraActive: orchestraActive,
                orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
                blockingWorkerSpawner: activeBlockingWorkerSpawner,
                orchestraPlanHandler: activeOrchestraPlanHandler,
                orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
                orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
                orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
                orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
                orchestraLedgerHandler: activeOrchestraLedgerHandler,
                orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
                meshMessaging: meshMessagingHandlers,
                knowledge: knowledgeHandlers,
                obsidian: obsidianWiring,
                obsidianEvents: obsidianEventSink,
                pullRequestReview: activePullRequestReviewHandlers,
                monitorEventSink: monitorEventSink,
                mcp: mcp, fastMode: runsFast,
                appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: knowledgeBriefing))
            consume(backend.resume(spec), injectingUserChunk: nil)
        } else {
            // No turn has run yet → this message starts the session.
            let run = RunSpec(
                sessionID: session.id, worktree: worktreePath, prompt: prompt,
                model: runModel, effort: resolvedEffort,
                autoApprove: session.auto, approvalPolicy: .interactive,
                container: container, allowHostExec: allowsHostExec,
                allowMacVMExec: allowsMacVMExec,
                allowMacVMComputer: allowsMacVMComputer,
                allowLinuxVMExec: allowsLinuxVMExec,
                allowLinuxVMComputer: allowsLinuxVMComputer,
                allowAgentContainers: allowsAgentContainers,
                vmShareRoots: vmShareRoots,
                orchestraActive: orchestraActive,
                orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
                blockingWorkerSpawner: activeBlockingWorkerSpawner,
                orchestraPlanHandler: activeOrchestraPlanHandler,
                orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
                orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
                orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
                orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
                orchestraLedgerHandler: activeOrchestraLedgerHandler,
                orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
                meshMessaging: meshMessagingHandlers,
                knowledge: knowledgeHandlers,
                obsidian: obsidianWiring,
                obsidianEvents: obsidianEventSink,
                pullRequestReview: activePullRequestReviewHandlers,
                monitorEventSink: monitorEventSink,
                mcp: mcp, fastMode: runsFast,
                appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: knowledgeBriefing))
            consume(backend.start(run), injectingUserChunk: nil)
        }
    }

    /// Deliver a machine-generated continuation after the current backend stream has fully closed.
    /// A terminal event reaches observers slightly before `finishRun` clears `runTask`; queuing an
    /// automatic wake in that gap is normally fine, but an errored run deliberately discards its
    /// pending queue. Awaiting the captured run makes monitor and lock wakes reliable after any
    /// ending. If another turn starts in the handoff window, ordinary `sendInput` semantics queue
    /// this continuation behind it instead of racing it.
    public func sendInputAfterCurrentRun(
        _ input: AgentInput, echoToTranscript: Bool = true
    ) async throws {
        if let activeRun = runTask { await activeRun.value }
        try await sendInput(input, echoToTranscript: echoToTranscript)
    }

    // MARK: - In-place engine switch

    /// Replace this chat's backend between turns while preserving its canonical transcript and
    /// worktree. The old native conversation is deliberately detached: the next turn must use
    /// `start`, never `resume`, so a foreign harness receives only the portable handover brief.
    public func switchEngine(
        to model: String, effort: String?,
        backendID: BackendID, backend newBackend: any AgentBackend,
        routingNote: RoutingNote, dividerText: String
    ) async throws {
        guard runTask == nil else { throw EngineSwitchError.runInFlight }
        guard !preparingTurn else { throw EngineSwitchError.turnPreparationInProgress }
        guard pendingQueue.isEmpty else { throw EngineSwitchError.queuedInput }
        guard pendingApprovals.isEmpty else { throw EngineSwitchError.pendingApproval }
        guard !session.status.isTerminal else { throw EngineSwitchError.terminalSession }
        guard !switchingEngine else { throw EngineSwitchError.engineSwitchInProgress }

        switchingEngine = true
        defer { switchingEngine = false }

        await backend.shutdown()
        backend = newBackend
        session.setBackendFromController(backendID)
        session.backendSessionID = nil
        session.nativeTranscriptPath = nil
        session.model = model
        let requestedEffort = effort ?? EffortLadder.fallbackEffort
        // `ultra` can only arrive from a Pro-aware router resolution. Preserve it when supplied;
        // every other value is defensively clamped against the model's ordinary capability ladder.
        session.effort = EffortLadder.clampedEffort(
            requestedEffort, for: model,
            codexPro: requestedEffort == EffortLadder.proEffort)
        session.routedPurpose = routingNote.purpose.rawValue
        session.routedLevel = routingNote.level.rawValue
        session.routedReason = routingNote.reason
        session.lastTurnDisposition = nil
        session.updatedAt = now()

        await note(dividerText, icon: Self.contextSwitchDividerIcon)
        latestContextSwitchDividerSeq = history.last?.seq
        try? await transcript.sync()
        try? await metadataStore?.saveSession(session)
    }

    /// Restart this chat's native context on the same engine, leaving a summary to be read first.
    ///
    /// Same between-turn contract as `switchEngine`, but model, effort and routing are left alone:
    /// only what the agent remembers is replaced. The canonical transcript stays in full; a
    /// divider marks the seam. Like a switch it starts nothing — `summary` rides the user's next
    /// message (`setPendingHandover`).
    public func compactContext(
        backend newBackend: any AgentBackend, summary: String, modelLabel: String
    ) async throws {
        guard runTask == nil else { throw EngineSwitchError.runInFlight }
        guard !preparingTurn else { throw EngineSwitchError.turnPreparationInProgress }
        guard pendingQueue.isEmpty else { throw EngineSwitchError.queuedInput }
        guard pendingApprovals.isEmpty else { throw EngineSwitchError.pendingApproval }
        guard !session.status.isTerminal else { throw EngineSwitchError.terminalSession }
        guard !switchingEngine else { throw EngineSwitchError.engineSwitchInProgress }

        switchingEngine = true
        defer { switchingEngine = false }

        await backend.shutdown()
        backend = newBackend
        session.backendSessionID = nil
        session.nativeTranscriptPath = nil
        session.lastTurnDisposition = nil
        session.updatedAt = now()

        // A brief still waiting from an earlier switch is joined, not replaced: it never reached
        // the transcript, so the summary below knows nothing of it.
        await note(
            "\(Self.contextCompactionDividerPrefix) by \(modelLabel) "
                + "· your next message carries the summary",
            icon: Self.contextSwitchDividerIcon)
        latestContextSwitchDividerSeq = history.last?.seq
        await setPendingHandover(summary)
        try? await transcript.sync()
        try? await metadataStore?.saveSession(session)
    }

    /// Hold the outgoing agent's handover brief for the user's next message. An accepted switch
    /// deliberately starts nothing: the new engine is idle until the user speaks, and the brief is
    /// invisible until then — `startConversationalTurn` folds it into that turn's backend prompt
    /// (and only the prompt, so the transcript still shows just what the user typed).
    ///
    /// Durable, so quitting between the switch and the next message doesn't lose the context.
    ///
    /// A brief already waiting is **joined**, never replaced: a second switch before the user has
    /// replied is authored by an engine that has seen nothing of the original work, so dropping the
    /// first brief would throw that context away.
    public func setPendingHandover(_ markdown: String) async {
        let brief = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brief.isEmpty else { return }
        if let existing = session.pendingHandover, !existing.isEmpty {
            session.pendingHandover = existing + "\n\n" + brief
        } else {
            session.pendingHandover = brief
        }
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Fold a waiting handover brief into the turn's backend-bound prompt and clear it. Non-text
    /// parts (attachments) ride along untouched; the text parts are replaced by the wrapped prompt,
    /// which already contains them via `switchedTurnPrompt`. A no-op when nothing is pending, which
    /// is every ordinary turn.
    private func consumePendingHandover(wrapping input: AgentInput) async -> AgentInput {
        guard let handover = session.pendingHandover, !handover.isEmpty else { return input }
        session.pendingHandover = nil
        try? await metadataStore?.saveSession(session)
        let wrapped = Self.switchedTurnPrompt(
            handover: handover, userText: input.plainText.flatMap { $0.isEmpty ? nil : $0 })
        var parts: [AgentInput.Part] = [.text(wrapped)]
        parts += input.parts.filter {
            if case .attachment = $0 { return true } else { return false }
        }
        return AgentInput(parts: parts)
    }

    static func switchedTurnPrompt(handover: String, userText: String?) -> String {
        let nextRequest = userText.map { "The user's next request:\n\($0)" }
            ?? "Continue with the next steps in the brief."
        return """
            You are taking over work in progress in this repository. A previous agent worked on
            it; its handover brief follows. Trust the brief, verify against the code, and do not
            redo completed work.

            --- HANDOVER BRIEF ---
            \(handover)
            --- END BRIEF ---

            \(nextRequest)
            """
    }

    private func makeUserChunk(_ text: String) -> TextChunk {
        // Purpose classification and automatic model selection happen only when the chat is
        // created. The routed fields remain on the session so its fixed backend can be explained,
        // but copying them onto follow-up events would falsely imply that those prompts were
        // classified too.
        let routing = userTurnCount == 0 ? currentPromptRoutingDecision() : nil
        userTurnCount += 1
        return TextChunk(
            messageID: "user-\(userTurnCount)", text: text, isPartial: false,
            routing: routing)
    }

    /// Build the immutable opening-prompt snapshot rendered under its user bubble. A manual model
    /// pick clears the session's routing fields, which deliberately makes this nil: in that case
    /// no classifier/router chose the model, so the transcript must not imply that one did.
    private func currentPromptRoutingDecision() -> PromptRoutingDecision? {
        guard let purpose = session.routedPurpose,
              let level = session.routedLevel,
              let model = runModel,
              let effort = resolvedEffort,
              let reason = session.routedReason
        else { return nil }
        return PromptRoutingDecision(
            purpose: purpose, level: level, model: model,
            effort: effort, reason: reason)
    }

    // MARK: - Revert (undo to a point)

    /// Revert the conversation to just before the user message at `seq`: drop that message
    /// and everything after it from the canonical transcript, and — best-effort — rewind the
    /// backend's native session so the next turn genuinely resumes from before it (the agent
    /// forgets the reverted exchanges, the same mechanism as Claude Code's own rewind). The
    /// worktree's files are left untouched. Returns the reverted message's text so the UI can
    /// drop it back into the composer for editing, or `nil` if `seq` isn't a user message or a
    /// turn is currently in flight (a transcript rewrite must never race a live run).
    public func revert(toSeq seq: UInt64) async -> String? {
        guard runTask == nil else { return nil }
        // The live backend owns only the native conversation created after the latest switch.
        // Reject an old user bubble rather than visually crossing the seam while leaving the new
        // harness attached to unrelated native state.
        if let seam = latestContextSwitchDividerSeq, seq <= seam { return nil }
        guard let target = history.first(where: { $0.seq == seq }),
            case .userText(let chunk) = target.kind
        else { return nil }

        let retained = history.filter { $0.seq < seq }
        let retainedUserTurns = retained.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        let nativeHistory = retained.filter { event in
            guard let seam = latestContextSwitchDividerSeq else { return true }
            return event.seq > seam
        }
        var retainedNativeUserTurns = nativeHistory.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        // Accepting without a draft starts one machine-authored "continue from the brief" turn
        // with no userText event. Its first sessionStarted appears before any visible post-seam
        // user bubble; count that native prompt so later reverts retain the handover context.
        if let seam = latestContextSwitchDividerSeq,
           let firstStart = retained.first(where: { event in
               guard event.seq > seam else { return false }
               if case .sessionStarted = event.kind { return true }
               return false
           }),
           !retained.contains(where: { event in
               guard event.seq > seam, event.seq < firstStart.seq else { return false }
               if case .userText = event.kind { return true }
               return false
           })
        {
            retainedNativeUserTurns += 1
        }

        // Best-effort native rewind so the agent truly forgets the reverted turns. If the
        // session file can't be located or its prompt count doesn't line up, we keep the
        // native session as-is: the visual revert + edit still work; only the agent's memory
        // of the reverted turns survives.
        if retainedNativeUserTurns == 0 {
            // Reverting the very first message: nothing to keep — let the next turn start a
            // fresh native session instead of resuming an emptied one.
            session.backendSessionID = nil
        } else if let nativePath = locateNativeTranscript() {
            _ = Self.truncateNativeTranscript(
                at: nativePath, keepingRealUserPrompts: retainedNativeUserTurns)
        }

        // Bump the revert epoch before the rewrite: the seq counter resets below, so the seqs
        // being dropped will be *reissued* with different content — the epoch is how a device
        // holding a copy (mirror/offline cache) that missed this revert tells its overlap is
        // stale (SessionSummary.revertEpoch; mirror/cache heal on mismatch). Stamp it into the
        // transcript header in the same rewrite so the file itself carries it to mirrors and
        // across transfers; if the header can't be read the row still advances and the owner's
        // serve path re-stamps the header epoch from the row.
        session.revertEpoch += 1
        let header = (try? TranscriptReader(url: URL(fileURLWithPath: session.transcriptPath))
            .readHeader()).map { h in
                var h = h
                h.revertEpoch = session.revertEpoch
                return h
            }
        // The cut is a byte prefix of the file through the last retained seq (incident S1, D10): a
        // line the decoder skipped inside it is kept verbatim, and nothing is re-encoded from
        // `retained`, so a history that failed to load can never be written back over the file.
        try? await transcript.replace(
            keepingThroughSeq: retained.last?.seq ?? 0, header: header,
            expectedRetainedEvents: retained.count)

        history = retained
        userTurnCount = retainedUserTurns
        pendingApprovals.removeAll()
        activeStalls.removeAll()
        session.lastSeq = retained.last?.seq ?? 0
        session.lastTurnDisposition = nil
        session.status = .awaitingInput
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
        return chunk.text
    }

    /// Locate the Claude Code native session JSONL for the current `backendSessionID`, trying
    /// the host `~/.claude` and (for a sandboxed project) the per-session writable claude-home,
    /// each against the raw and symlink-resolved worktree path (Claude names the project dir by
    /// replacing every non-alphanumeric character of its cwd with `-`). Returns the first that
    /// exists, else `nil`.
    /// The native agent transcript file for this session, if one exists on disk — for
    /// session-transfer memory carry (mesh P5). Wraps the private locator.
    public func nativeTranscriptURL() -> URL? {
        locateNativeTranscript().map { URL(fileURLWithPath: $0) }
    }

    /// The explicit transfer allowlist for backend-owned state. The UI transcript is always the
    /// source of truth; today the only opaque backend payload is Claude Code's native JSONL,
    /// located by the same host/sandbox rule used for undo. Credentials, auth files, caches, and
    /// every other backend-home entry are deliberately absent.
    public func transferPayloadInventory() -> TransferPayloadInventory {
        var payloads: [TransferBackendPayloadSource] = []
        if session.backend == .claudeCode, session.backendSessionID != nil,
           let native = locateNativeTranscript().map({ URL(fileURLWithPath: $0) }) {
            payloads.append(TransferBackendPayloadSource(
                itemID: TransferBackendPayloadSource.claudeNativeTranscriptItemID,
                backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
                restoresBackendSession: true, sourceURL: native))
        }
        return TransferPayloadInventory(
            transcript: TransferTranscriptSource(
                sourceURL: URL(fileURLWithPath: session.transcriptPath),
                headerVersion: SessionHeader.currentVersion),
            backendPayloads: payloads)
    }

    private func locateNativeTranscript() -> String? {
        guard let sid = session.backendSessionID, !sid.isEmpty else { return nil }
        let fm = FileManager.default
        let canon = GitWorktreeManager.canonical

        var homes: [String] = []
        // A sandboxed session (shared or per-session container) writes its native transcript
        // into the per-session claude-home — the same effective-sandbox gate the spawn path uses.
        if ContainerServiceSettings.serviceEnabled,
           let sandbox = project?.effectiveSandbox, sandbox.enabled {
            let claudeHome = canon(
                ((session.transcriptPath as NSString).deletingLastPathComponent as NSString)
                    .appendingPathComponent("claude-home"))
            homes.append(claudeHome)
        }
        homes.append((NSHomeDirectory() as NSString).appendingPathComponent(".claude"))

        let cwds = Set([worktreePath, canon(worktreePath)].filter { !$0.isEmpty })
        for home in homes {
            for cwd in cwds {
                let path = "\(home)/projects/\(Self.claudeProjectDirName(cwd))/\(sid).jsonl"
                if fm.fileExists(atPath: path) { return path }
            }
        }
        return nil
    }

    /// Claude Code's project-directory name for a working directory: every character that
    /// isn't an ASCII letter or digit becomes `-` (e.g. `/Users/me/proj` → `-Users-me-proj`).
    static func claudeProjectDirName(_ cwd: String) -> String {
        String(
            cwd.unicodeScalars.map { scalar in
                let v = scalar.value
                let isAlnum =
                    (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                return isAlnum ? Character(scalar) : "-"
            })
    }

    /// Truncate a Claude Code native session transcript so it ends just before its
    /// `(keep + 1)`-th real user prompt — dropping that turn and everything after, the clean
    /// turn boundary the next resume continues from. Tool-result and meta user records don't
    /// count as prompts. Returns `false` and leaves the file untouched if it can't be read or
    /// has fewer real prompts than expected (a mismatch we'd rather skip than corrupt).
    static func truncateNativeTranscript(at path: String, keepingRealUserPrompts keep: Int)
        -> Bool
    {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else { return false }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)

        var prompts = 0
        var cutLineIndex: Int?
        for (i, line) in lines.enumerated() where !line.isEmpty {
            if isRealUserPrompt(Data(line)) {
                prompts += 1
                if prompts == keep + 1 { cutLineIndex = i; break }
            }
        }
        guard let cut = cutLineIndex else { return false }

        var out = Data()
        for line in lines[..<cut] where !line.isEmpty {
            out.append(contentsOf: line)
            out.append(0x0A)
        }
        do {
            try out.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Whether a native transcript line is a real user prompt (type `user`, carrying text)
    /// rather than a tool-result echo (Claude stores those as user-role records too) or an
    /// injected meta message.
    static func isRealUserPrompt(_ lineData: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
            (obj["type"] as? String) == "user"
        else { return false }
        if (obj["isMeta"] as? Bool) == true { return false }
        guard let message = obj["message"] as? [String: Any] else { return false }
        if message["content"] is String { return true }
        if let blocks = message["content"] as? [[String: Any]] {
            if blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) { return false }
            return blocks.contains { ($0["type"] as? String) == "text" }
        }
        return false
    }

    /// In conversational mode a turn's terminal `runFinished` means "ready for the
    /// next message", not "session over".
    private func derivedStatus(_ current: SessionStatus, _ kind: AgentEvent.Kind) -> SessionStatus {
        if conversational, case .runFinished(let finished) = kind {
            if finished.waitingOnBackground { return .awaitingInput }
            switch finished.outcome {
            case .completed, .interrupted, .maxTurns: return .awaitingInput
            case .errored: return .error
            }
        }
        return SessionStatus.transition(current, on: kind)
    }

    /// Resolve an outstanding approval. First responder wins inside the backend's
    /// coordinator; the resulting `approvalResolved` flows back through `ingest`. `responder`
    /// is the resolving device's `ResponderLabel`, recorded as `ApprovalResolved.decidedBy`.
    public func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        if try await answerCarriedApproval(id, decision, by: responder) { return }
        try await backend.respond(to: id, decision, by: responder)
    }

    public func interrupt() async {
        await backend.interrupt()
    }

    /// Stop the current turn so its queued user follow-ups can run immediately. `finishRun` owns
    /// the actual queue drain; this method only records the distinct user intent and interrupts the
    /// backend, keeping message ordering identical to an ordinary naturally-finished turn.
    public func interruptAndSendQueuedMessages() async {
        guard runTask != nil, !currentRunFinished, !pendingQueue.isEmpty else { return }
        interruptingToSendQueuedMessages = true
        await backend.interrupt()
    }

    /// Interrupt, recording *why* in the transcript first. A remote presses Stop from a device that
    /// isn't showing this chat, so without the note the transcript would carry an unexplained gap;
    /// the note goes in before the interrupt so it lands ahead of the turn's terminal event.
    /// `reason == nil` (or blank) is exactly the plain `interrupt()`.
    public func interrupt(reason: String?) async {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { await note("Interrupted: \(trimmed)", icon: "stop.circle") }
        await backend.interrupt()
    }

    /// Abandon a single stuck tool call (the user tapped **Skip** on it) — the agent gets a "skipped"
    /// result and continues the turn. A no-op for calls that aren't abandonable exec calls.
    public func skipToolCall(_ call: ToolCall) async {
        await backend.skipToolCall(call)
    }

    /// The by-id form a remote uses: a device rendering the transcript has the card's `toolCallID`,
    /// not the decoded `ToolCall` the local Skip button hands over. Resolves against this session's
    /// still-unfinished calls and returns false when the id names nothing running — a card the
    /// pressing device was looking at after the call already returned.
    @discardableResult
    public func skipToolCall(toolCallID: String) async -> Bool {
        guard let call = unfinishedToolCall(toolCallID) else { return false }
        await backend.skipToolCall(call)
        return true
    }

    /// The most recent started-but-unresolved call with this id. Scanned newest-first because the
    /// tail is where a running call lives; a `toolResult` (or the completed restatement) for the id
    /// means the call is over and there is nothing left to abandon.
    private func unfinishedToolCall(_ toolCallID: String) -> ToolCall? {
        for event in history.reversed() {
            switch event.kind {
            case .toolResult(let result):
                if result.toolCallID == toolCallID { return nil }
            case .toolCallStarted(let call), .toolCallCompleted(let call):
                if call.toolCallID == toolCallID { return call }
            default:
                continue
            }
        }
        return nil
    }

    /// Resolve a "command looks hung" alert the harness raised: `kill` tears down the command's
    /// whole process tree; otherwise the alert is dismissed and the command keeps running.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        await backend.resolveProcessStall(stallID: stallID, kill: kill)
    }

    /// End a background wait on the user's say-so: tear down every armed `nucleic_monitor` watch and
    /// settle the turn that was parked on them. Returns each stopped watch's label (empty when none
    /// were armed) so the caller can name them in the transcript.
    ///
    /// The disposition move is the point. A turn that ended waiting on a watch is stamped
    /// `.waitingBackground` — "Monitoring…", neither done nor blocked on you — and nothing else would
    /// ever clear it once the watches are gone: the disposition classifier is skipped for a background
    /// wait, and the watch that would have re-invoked the agent no longer exists. Re-stamping it
    /// `.completed` here is what retires the sidebar label and the composer's card. Only that exact
    /// disposition is touched, so a turn that has since moved on (a new run, a fresh classification)
    /// is left alone.
    public func stopBackgroundWatches() async -> [String] {
        let stopped = await backend.stopArmedMonitors()
        // For a spawned worker this is also the end of its run: its supervisor is parked in
        // `joinSettled`, and with the watches gone nothing will start the turn that waiter is
        // waiting for. Release it here or the worker stays "Monitoring…" to its supervisor forever.
        // Only when no turn is in flight — a watch stopped mid-turn is settled by that turn's own
        // terminal event, and resolving here would report the worker before it has finished talking.
        if runTask == nil { abandonWorkerWait() }
        guard session.status == .awaitingInput,
              session.lastTurnDisposition == .waitingBackground
        else { return stopped }
        session.lastTurnDisposition = .completed
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
        return stopped
    }

    // MARK: - Config (applies to subsequent turns)

    /// Finish configuring a newly-created chat whose automatic model route was still pending when
    /// the user pressed Send. The transcript/controller already exist so the UI can reveal them,
    /// but no user event or backend run may have started yet. Replacing the provisional backend in
    /// that narrow window makes the resolved model the chat's creation-time engine rather than a
    /// context switch.
    func configureUnstartedSession(
        model: String?, effort: String?, backendID: BackendID,
        backend newBackend: any AgentBackend, routingNote: RoutingNote?
    ) async -> Bool {
        guard runTask == nil, !preparingTurn, history.isEmpty,
              userTurnCount == 0, session.backendSessionID == nil
        else {
            return false
        }

        // This is still creation-time configuration, so keep line 0 truthful. `replace` also
        // leaves the writer positioned immediately after the rewritten header for the first event.
        // An empty in-memory history is not proof the file holds no events (a transcript that
        // failed to decode hydrates empty), so the rewrite is refused, and logged by the writer,
        // when a scan of the file finds any event line (incident S1, D10).
        try? await transcript.replace(
            keepingThroughSeq: 0, header: SessionHeader(
                sessionID: session.id, backend: backendID,
                worktree: session.worktreePath ?? "", model: model,
                createdAt: session.createdAt, revertEpoch: session.revertEpoch),
            refuseToDropEvents: true)

        await backend.shutdown()
        backend = newBackend
        session.setBackendFromController(backendID)
        session.model = model
        session.effort = effort
        session.routedPurpose = routingNote?.purpose.rawValue
        session.routedLevel = routingNote?.level.rawValue
        session.routedReason = routingNote?.reason
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
        return true
    }

    public func rename(_ title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.title = trimmed
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Set the model (alias or full id; nil = CLI default) for the next turn.
    ///
    /// Refused while this chat is running Orchestra: a supervisor's model is a mode-wide setting
    /// (Settings › Agents › supervisor), not a per-chat pick, and `enterOrchestra` is its only
    /// writer. Enforced here rather than in each composer because every surface that can move a
    /// chat's model funnels through this one method — the Mac's Intelligence rail and its fallback
    /// menus, a typed `/override:`, a paired phone's rail, a peer Mac holding the session — so a
    /// gate here is one a surface can't forget. Without it, a chat opened at the supervisor model
    /// silently drifted onto whatever the rail resolved on its next turn.
    public func setModel(_ model: String?) async {
        guard !orchestraActive else { return }
        session.model = model
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Set the reasoning effort (low/medium/high/xhigh/max; nil = default) for the next turn.
    ///
    /// Orchestra is entered through `enterOrchestra` (which applies the configured supervisor
    /// model and this sentinel together) and, once entered, is fixed for the life of the chat:
    /// its workers, worktree scopes and consent were all granted for a fan-out, so dropping back
    /// to a plain effort mid-conversation would leave that arrangement behind. An ordinary effort
    /// aimed at an Orchestra chat is therefore ignored, as is the sentinel on a project that
    /// isn't Nucleic Control (the fan-out's hardened path). Enforced here so local and remote
    /// surfaces share the gate.
    public func setEffort(_ effort: String?) async {
        if OrchestrationMode.isOrchestra(effort), project?.isNucleicControlled != true {
            return
        }
        if orchestraActive, !OrchestrationMode.isOrchestra(effort) { return }
        session.effort = effort
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Put this chat into Orchestra at the host's configured supervisor selection — model and
    /// sentinel applied together, in one save.
    ///
    /// The single writer of a supervisor's model: `setModel` refuses while Orchestra is on, so
    /// this is the only way the Settings choice reaches the session. Callers resolve that choice
    /// once (`AppStore.orchestraSupervisorSelection`) and both entry points — a chat created in
    /// Orchestra and a chat switched into it later — pass through the same pair, which is what
    /// keeps the model the composer shows equal to the model the supervisor runs.
    ///
    /// `model: nil` leaves the current model in place (a store that never received Settings has
    /// no supervisor to apply). `effortSentinel` is normalized so a caller can't park a
    /// non-Orchestra effort here and end up with a chat that claims the mode without being in it.
    /// Control-gated exactly like `setEffort`.
    public func enterOrchestra(model: String?, effortSentinel: String) async {
        guard project?.isNucleicControlled == true else { return }
        if let model { session.model = model }
        session.effort = OrchestrationMode.isOrchestra(effortSentinel)
            ? effortSentinel : OrchestrationMode.effortSentinel
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Record why the Intelligence router picked this session's current model/effort (or
    /// clear it when the user switches to a manual pick). Transparency only — the routed
    /// fields never influence a run — so like `setKeywords` it doesn't bump `updatedAt`.
    public func setRoutingNote(_ note: RoutingNote?) async {
        guard session.routedPurpose != note?.purpose.rawValue
            || session.routedLevel != note?.level.rawValue
            || session.routedReason != note?.reason
        else { return }
        session.routedPurpose = note?.purpose.rawValue
        session.routedLevel = note?.level.rawValue
        session.routedReason = note?.reason
        try? await metadataStore?.saveSession(session)
    }

    /// Persist the per-chat Context Switch opt-out. This is view preference state, so changing it
    /// does not reorder the chat in the sidebar.
    public func setContextSwitchMuted(_ muted: Bool) async {
        guard session.contextSwitchMuted != muted else { return }
        session.contextSwitchMuted = muted
        try? await metadataStore?.saveSession(session)
    }

    /// Cache a generated summary on the session (persisted so it survives reopen).
    public func setSummary(_ summary: String) async {
        session.summary = summary
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Cache the intelligence provider's search keywords (comma-joined) for the session
    /// index (persisted so relaunch reuses them). Deliberately does NOT bump `updatedAt`:
    /// this runs as background backfill across many sessions on load, and touching
    /// `updatedAt` would reshuffle sidebar ordering and retrigger downstream activity for
    /// chats the user never touched.
    public func setKeywords(_ keywords: String) async {
        guard session.keywords != keywords else { return }
        session.keywords = keywords
        try? await metadataStore?.saveSession(session)
    }

    /// Record the Intelligence provider's classification of the last turn. Applied
    /// only while the session is idle at `.awaitingInput` (the state the disposition
    /// refines); ignored if a new turn has since started or the run reached a terminal
    /// state, so a slow/late classification can never clobber fresher state.
    public func setDisposition(_ disposition: TurnDisposition) async {
        guard session.status == .awaitingInput else { return }
        guard session.lastTurnDisposition != disposition else { return }
        session.lastTurnDisposition = disposition
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Settle a prepared Orchestra worker whose supervisor disappeared while it was queued for a
    /// concurrency slot. No backend run ever started, so there is no terminal event to derive this
    /// state from; leaving the creation-time `.running` value behind would create a permanently
    /// active ghost chat. The worker remains unarchived for inspection or explicit retirement.
    public func setUnstartedSubsessionInterrupted() async {
        guard runTask == nil, session.status.hasTurnInFlight else { return }
        session.status = .interrupted
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    public func setAuto(_ auto: Bool) async {
        session.auto = auto
        // Autoship can't run without auto-approval (an agent that blocks on every tool
        // call never reaches a clean "done" to ship from); turning auto off turns it off.
        if !auto { session.autoShip = false }
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Move this Orchestra worker into a different batch group (LOCKING §11.5) — the persisted half
    /// of `OrchestraWorkerCoordinator.reassign`, so the Workers panel regroups the row and the
    /// change survives a relaunch rather than living only in the supervisor's live coordinator.
    public func setOrchestraBatch(_ placement: OrchestraBatchPlacement?) async {
        session.orchestraBatch = placement
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Toggle autoship. Enabling it also enables `auto` (shipping implies autonomous
    /// approval). Disabling leaves `auto` as-is. Enabling clears any prior failure
    /// marker — the user is opting back in, so the "needs attention" icon goes away.
    ///
    /// Autoship is gated on Nucleic Control: a session may only *enable* autoship when its
    /// project is Nucleic-controlled (the hardened, sandboxed, Nucleic-managed path).
    /// Enabling on a non-controlled project is a no-op here — the single runtime chokepoint
    /// that backs every enable surface — so the UI gate and this guard can't drift. Disabling
    /// always works (so a flag persisted true from an older build, or before a project moved
    /// out of control, can still be cleared).
    public func setAutoShip(_ autoShip: Bool) async {
        if autoShip, project?.isNucleicControlled != true { return }
        session.autoShip = autoShip
        if autoShip {
            session.auto = true
            // Re-arming is an explicit "I've handled it": clear both the hard-failure marker
            // and any pending merge-conflict flag so the chat starts clean.
            session.autoShipFailed = false
            session.autoShipConflict = false
        }
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Turn fast mode on or off from the next turn. Allowed on any chat, a running Orchestra
    /// supervisor included: speed is not part of what the mode locks.
    public func setFastMode(_ fastMode: Bool) async {
        guard session.fastMode != fastMode else { return }
        session.fastMode = fastMode
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Set (or clear) this session's autoship destination override. `nil` (or an empty/
    /// whitespace string) clears it, so the session inherits the project's autoship branch
    /// (which itself defaults to the project root repo's default branch).
    public func setShipBranch(_ branch: String?) async {
        let cleaned = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.shipBranch = (cleaned?.isEmpty ?? true) ? nil : cleaned
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Records the pull request `AppStore.openPullRequest` opened for this session's work.
    public func setPullRequestInfo(url: String, number: Int?, base: String?) async {
        session.pullRequestURL = url
        session.pullRequestNumber = number
        session.pullRequestBase = base
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Record that this chat was opened *for* a pull request — the handoff decoded from its opening
    /// message. Distinct from ``setPullRequestInfo``, which records a PR this chat's own work
    /// opened. Persisted because it is read on every turn: it gates `nucleic_pull_request_review`
    /// and supplies the per-turn briefing that tells the agent what the chat is for.
    public func setPullRequestHandoff(_ handoff: PullRequestHandoff) async {
        session.pullRequestHandoff = handoff
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Record that autoship aborted on a failure (merge conflict or merge error): turn
    /// autoship off and set the sticky failure marker that drives the sidebar's
    /// "autoship needs attention" icon. Distinct from a clean user toggle-off, which
    /// leaves the marker untouched. Cleared when the user re-enables autoship or opens
    /// the chat (and so sees the failure note in the transcript).
    public func markAutoShipFailed() async {
        session.autoShip = false
        session.autoShipFailed = true
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Clear the sticky autoship-failure marker because the user opened the chat and so
    /// saw the failure note in the transcript — the sidebar's "needs attention" icon has
    /// served its purpose. Like `reconcileCompletionVisibility`, this is a view-state change and
    /// deliberately does not bump `updatedAt`, so seeing the error must not reorder the
    /// sidebar. Leaves `autoShip` off (the user must re-enable explicitly). A no-op when
    /// the marker isn't set.
    public func clearAutoShipFailed() async {
        guard session.autoShipFailed else { return }
        session.autoShipFailed = false
        try? await metadataStore?.saveSession(session)
    }

    /// Record that an autoship merge hit a *conflict* while autoship stays ARMED: set the
    /// sticky conflict marker (drives the same sidebar "needs attention" icon as
    /// `autoShipFailed`) but leave `autoShip` on, so the branch is left intact and the work
    /// re-ships on the next clean merge. Bumps `updatedAt` so the conflict surfaces in the
    /// sidebar's ordering, mirroring `markAutoShipFailed`. Distinct from a hard error, which
    /// disarms via `markAutoShipFailed`.
    public func markAutoShipConflict() async {
        session.autoShipConflict = true
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Clear the sticky autoship-conflict marker because the work finally landed (the merge
    /// queue's next merge, or the agent's own merge observed in-container). Like
    /// `clearAutoShipFailed`, this is a recovery/view-state change and deliberately does not
    /// bump `updatedAt`. A no-op when the marker isn't set.
    public func clearAutoShipConflict() async {
        guard session.autoShipConflict else { return }
        session.autoShipConflict = false
        try? await metadataStore?.saveSession(session)
    }

    /// Reconcile the current completion's visibility state. An off-screen completion stays
    /// unseen with no acknowledgement timestamp for as long as necessary. Once the completed
    /// chat is open, its unread cue clears and its sidebar-fold grace period starts. Starting a
    /// new turn clears the old completion's timestamp so a later completion gets a fresh cycle.
    ///
    /// Returns whether either persisted view-state field changed.
    @discardableResult
    public func reconcileCompletionVisibility(isCompleted: Bool, unseen: Bool) async -> Bool {
        let acknowledgedAt = isCompleted && !unseen
            ? (session.completionAcknowledgedAt ?? now())
            : nil
        guard session.unseenCompletion != unseen
                || session.completionAcknowledgedAt != acknowledgedAt
        else { return false }
        session.unseenCompletion = unseen
        session.completionAcknowledgedAt = acknowledgedAt
        // Deliberately does not bump `updatedAt`: an unread marker is a view-state
        // change, and opening a chat to clear it must not reorder the sidebar.
        try? await metadataStore?.saveSession(session)
        return true
    }

    public func setFavorite(_ favorite: Bool) async {
        session.favorite = favorite
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    public func setArchived(_ archived: Bool) async {
        session.archived = archived
        // Stamp when archiving (preserving an existing stamp if already archived), clear on
        // unarchive. The cleanup sweep measures "archived for longer than X" against this.
        session.archivedAt = archived ? (session.archivedAt ?? now()) : nil
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    /// Re-target this session's parent (LOCKING §5.2 cascade) — the release target +
    /// update-on-grant source. `rootRef` (the lock domain) is unchanged.
    func setParent(ref: String?, sessionID: SessionID?) async {
        session.parentRef = ref
        session.parentSessionID = sessionID
        session.updatedAt = now()
        try? await metadataStore?.saveSession(session)
    }

    public func shutdown() async {
        await LockWaitRecoveryMonitor.shared.unregister(session.id)
        runTask?.cancel()
        await backend.shutdown()
        if !session.status.isTerminal {
            session.status = .finished
            session.updatedAt = now()
        }
        try? await transcript.sync()
        try? await transcript.close()
        finishSubscribers()
    }

    // MARK: - Integration intents (delegate to the WorktreeManager)

    /// Refresh the live diff/status of the session's worktree.
    @discardableResult
    public func refreshStatus() async throws -> WorktreeStatus {
        let (manager, worktree) = try gitContext()
        let status = try await manager.status(of: worktree)
        session.diffStat = status.diffStat
        session.ahead = status.ahead
        session.behind = status.behind
        session.updatedAt = now()
        return status
    }

    /// Apply a diffstat computed outside the controller. An nvrsion session has no worktree to
    /// `refreshStatus` against (it shares the trunk, NVRSION §2), so the store measures its
    /// per-session trunk contribution (`NvrsionTrunk.sessionDiffStat`) and pushes it here to drive
    /// the sidebar's change-count — the worktree-less equivalent of `refreshStatus`'s diffstat update.
    func setLiveDiffStat(_ stat: DiffStat) {
        session.diffStat = stat
        session.updatedAt = now()
    }

    public func diff(_ options: DiffOptions = DiffOptions()) async throws -> Diff {
        let (manager, worktree) = try gitContext()
        return try await manager.diff(of: worktree, options)
    }

    /// The ref this session releases its locks against / merges into — its `parentRef`
    /// (LOCKING §3.3), falling back to the project default for legacy rows without one.
    private func parentTarget(_ project: Project) -> GitRef {
        session.parentRef.map { GitRef($0) } ?? project.defaultBranch
    }

    /// Repo-relative files this session has changed that aren't yet merged into its parent
    /// (`parentRef`, LOCKING §3.3; falls back to the project default) — its lock footprint.
    /// Empties once the work lands. Returns `[]` for a worktree-less session.
    public func unmergedFiles() async throws -> [String] {
        guard let worktreeManager, let worktree, let project else { return [] }
        return try await worktreeManager.unmergedFiles(of: worktree, into: parentTarget(project))
    }

    /// Blob shas for `paths` on this session's **parent** ref — the landed check's "has the parent
    /// itself moved?" input (LOCKING §4.4). Absent from the map ⇒ the path isn't in the parent.
    public func parentBlobSHAs(_ paths: [String]) async throws -> [String: String] {
        guard let worktreeManager, let worktree, let project else { return [:] }
        return try await worktreeManager.blobSHAs(
            of: worktree, ref: parentTarget(project), paths: paths)
    }

    /// A multi-step git operation in progress in this session's worktree (rebase/merge/
    /// cherry-pick/revert), or nil when settled. Mid-operation the working tree is transient and
    /// must not drive lock release (LOCKING §4.4).
    public func worktreeOperationInProgress() async throws -> String? {
        guard let worktreeManager, let worktree else { return nil }
        return try await worktreeManager.operationInProgress(of: worktree)
    }

    /// Stat-level fingerprint of the on-disk state the §4.4 landed check depends on (worktree tip
    /// + index + parent tip + the held working files) — the reconcile poll's "did anything move
    /// since last pass?" probe. Nil for a worktree-less session, a path that isn't a real git
    /// worktree, or a directory (area) hold; callers must treat nil as "recompute"
    /// (`GitWorktreeManager.lockStateFingerprint`).
    public func lockStateFingerprint(held: [String]) -> String? {
        guard let worktree, let project else { return nil }
        return GitWorktreeManager.lockStateFingerprint(
            worktreePath: worktree.path, parentRef: parentTarget(project).value, heldPaths: held)
    }

    /// The branch this session's work is measured and merged against when it ships
    /// (`Session.shipBaseBranch`): the per-session override, then the project's autoship branch,
    /// else the legacy default (`parentRef` / project default branch). Distinct from
    /// `parentTarget`, which stays anchored to the fork base for locking/update-on-grant.
    ///
    /// Push destinations (`ShipDestination.push`) name no branch, so they're skipped here and the
    /// precedence falls through to the next real branch: even when autoship publishes rather than
    /// merges, `shippableFiles` and the manual "Integrate" command still need a branch to compare
    /// against.
    private func shipTarget(_ project: Project) -> GitRef {
        session.shipBaseBranch(in: project)
    }

    /// Repo-relative files this session has changed that aren't yet merged into its **ship
    /// destination** — the footprint autoship checks to decide whether there's anything to
    /// ship (and which empties once the work lands there). Equals `unmergedFiles` when the
    /// ship destination matches the fork base (the default), and diverges only when the user
    /// points autoship at a different branch. Files autoship would keep out of the branch
    /// (`ShipExclusion`) don't count. Returns `[]` for a worktree-less session.
    public func shippableFiles() async throws -> [String] {
        guard let worktreeManager, let worktree, let project else { return [] }
        return try await worktreeManager.shippableFiles(of: worktree, into: shipTarget(project))
    }

    /// Finalize (commit) then land the session's branch into its ship destination. The hub
    /// the macOS "Integrate" flow and autoship both call (UX_MACOS).
    ///
    /// `onKeptOut`, when set, makes the commit autoship's: files the branch would add to its
    /// destination that aren't source (`ShipExclusion`) stay out of it, and are reported here.
    /// Left `nil` (a manual Integrate, or an explicit `commit` option) the commit takes everything.
    public func integrate(
        strategy: IntegrationStrategy, commit: CommitOption? = nil,
        onCommit: (@Sendable () async -> Void)? = nil,
        onKeptOut: (@Sendable ([String]) async -> Void)? = nil,
        onStash: (@Sendable () async -> Void)? = nil,
        onSync: (@Sendable () async -> Void)? = nil,
        onSigned: (@Sendable (String) async -> Void)? = nil
    ) async throws -> IntegrationResult {
        let (manager, worktree) = try gitContext()
        guard let project else { throw BackendError.unsupported("no project configured") }
        try await finalize(manager, worktree, commit: commit, against: shipTarget(project),
                           onCommit: onCommit, onKeptOut: onKeptOut)
        return try await manager.integrate(
            worktree, in: project, into: shipTarget(project), strategy: strategy, message: nil,
            onStash: onStash, onSync: onSync, onSigned: onSigned)
    }

    /// Finalize (commit) then publish the session's own branch to its default upstream — the
    /// `.push` ship destination's counterpart to `integrate`. Nothing is merged anywhere; the
    /// commit step is deliberately identical so both ship paths capture the turn's work the
    /// same way.
    public func pushUpstream(
        commit: CommitOption? = nil, onCommit: (@Sendable () async -> Void)? = nil,
        onKeptOut: (@Sendable ([String]) async -> Void)? = nil
    ) async throws -> PushOutcome {
        let (manager, worktree) = try gitContext()
        // H3 landing 1b (the origin pin): asked BEFORE the commit step, so a push that cannot run (a project whose
        // repository an agent can write and that has no pin: `HostGitOriginPinRequired`) commits nothing. nil: the
        // project is exempt and pushes to `origin` as before.
        let pin = try project.flatMap { try HostGitOriginPinRules.requiredPin(for: $0, action: .push) }
        let target = project.map(shipTarget) ?? GitRef(worktree.baseSHA)
        try await finalize(manager, worktree, commit: commit, against: target,
                           onCommit: onCommit, onKeptOut: onKeptOut)
        return try await manager.push(worktree, pin: pin)
    }

    /// The commit step `integrate` and `pushUpstream` share: autoship's filtered commit when the
    /// caller asked to hear what was kept out, else `commit` (default `.auto`) as given.
    private func finalize(
        _ manager: any WorktreeManaging, _ worktree: Worktree, commit: CommitOption?,
        against target: GitRef, onCommit: (@Sendable () async -> Void)?,
        onKeptOut: (@Sendable ([String]) async -> Void)?
    ) async throws {
        let message = "Nucleic: \(session.title)"
        guard commit == nil, let onKeptOut else {
            try await manager.finalize(
                worktree, commit: commit ?? .auto(message: message), onCommit: onCommit)
            return
        }
        let keptOut = try await manager.finalizeForShip(
            worktree, against: target, message: message, onCommit: onCommit)
        if !keptOut.isEmpty { await onKeptOut(keptOut) }
    }

    /// Whether this session holds work its upstream doesn't have yet — the push destination's
    /// "is there anything to ship?" gate, standing in for `shippableFiles` (which measures against
    /// a branch that push mode never merges into). `false` for a worktree-less session.
    public func hasUnpushedWork() async throws -> Bool {
        guard let worktreeManager, let worktree else { return false }
        // H3 landing 1b (the origin pin): a project that needs a pin and has none throws, which the caller reads as
        // "unknown" (its existing fail-open path).
        let pin = try project.flatMap { try HostGitOriginPinRules.requiredPin(for: $0, action: .push) }
        return try await worktreeManager.hasUnpushedWork(worktree, pin: pin)
    }

    /// `"<ref>:<path>"` → the parent-side blob sha this session was last re-grounded on. Makes the
    /// re-ground idempotent per parent content (LOCKING §4.5 "at most once per file per session")
    /// *independently of the lock staying held*: the §4.4 reconcile loop can release the lock
    /// between the re-ground (whose denied edit leaves the file matching the parent, so
    /// `unmergedFiles` drops it) and the agent's re-issue. The retried acquire then re-runs
    /// update-on-grant, and — when the merge dirty-refuses, so `HEAD` never advances past the
    /// detection diff — the same divergence would be re-detected forever, livelocking the agent in
    /// re-ground/release cycles. Detection is stateless; this memory is what terminates the loop.
    /// Mirrors `NvrsionTrunk.observed`, the trunk path's equivalent (NVRSION §3.2).
    private var regroundedParentBlobs: [String: String] = [:]

    /// Update-on-grant (LOCKING §4.5): bring the session's worktree up to date before it proceeds,
    /// reconciling against each ref in `updateOnGrantSources` in order — the fork base / cascade
    /// parent (`parentTarget`), then the ship destination (`shipTarget`) when it diverges — scoped to
    /// `requestedFiles` (the files it's acquiring). `.clean` when up to date, merged cleanly with none
    /// of those files touched, or worktree-less; `.changed` (lock kept) when a reconciled ref moved one
    /// of them past content this session was already re-grounded on — the host re-grounds the agent;
    /// `.conflicted` (lock kept, session paused) on the first real merge conflict (any earlier clean
    /// merge stays applied).
    func updateFromParent(requestedFiles: [String]) async -> LockUpdateResult {
        guard let (manager, worktree) = try? gitContext(), let project else { return .clean }
        var movedFiles: [String] = []
        var diffs: [String] = []
        for ref in updateOnGrantSources(project) {
            guard let update = try? await manager.updateFromParent(
                worktree, parentRef: ref, requestedFiles: requestedFiles)
            else { continue }
            if !update.conflicts.isEmpty { return .conflicted(update.conflicts.map(\.path)) }
            var fresh: [String] = []
            for file in update.changedFiles {
                let key = "\(ref.value):\(file)"
                let blob = update.changedBlobs[file] ?? ""
                guard regroundedParentBlobs[key] != blob else { continue }  // already re-grounded on it
                regroundedParentBlobs[key] = blob
                fresh.append(file)
            }
            movedFiles.append(contentsOf: fresh)
            // The diff is scoped to the ref's full changed set; surface it only when something
            // fresh survived (a wholly-filtered ref must read as clean, or the loop re-forms).
            if !fresh.isEmpty, !update.diff.isEmpty { diffs.append(update.diff) }
        }
        let moved = Array(Set(movedFiles)).sorted()
        if moved.isEmpty { return .clean }
        return .changed(files: moved, diff: diffs.joined(separator: "\n"))
    }

    /// The refs update-on-grant (LOCKING §4.5) brings into the worktree, in order: `parentTarget`
    /// — the fork base / cascade parent (§5.2), the anchor for the lock domain and release
    /// accounting, and the primary source — then `shipTarget` when the two **diverge** (a per-session
    /// `shipBranch` or the project's `autoShipBranch` is set). Reconciling against the ship
    /// destination closes the freshness gap where a sibling shipped its work there and released its
    /// lock, but the just-granted session — pulling only from `parentTarget` — could not see it (the
    /// staleness would otherwise surface only at this session's own ship time). It front-loads the
    /// same merge `WorktreeManager.resyncBranch` already runs *after* a ship. With no overrides the
    /// two coincide and this is the single historical `git merge <parentRef>`.
    private func updateOnGrantSources(_ project: Project) -> [GitRef] {
        let parent = parentTarget(project)
        let ship = shipTarget(project)
        return parent == ship ? [parent] : [parent, ship]
    }

    /// Inject a system-generated log line into the transcript (e.g. a user-triggered
    /// git action from the header). Appears in the chat as a muted note and is
    /// persisted/broadcast like any other event; never changes lifecycle state. An in-progress line
    /// passes `activity` (see ``NoteActivity``) so the transcript can settle it to past tense.
    public func note(_ text: String, icon: String? = nil, autoshipShipped: Bool = false, lockEvent: Bool = false, lock: NoteLock? = nil, toolCallID: String? = nil, activity: NoteActivity? = nil) async {
        await ingest(synthetic(.note(NoteEvent(text: text, icon: icon, autoshipShipped: autoshipShipped, lockEvent: lockEvent, lock: lock, toolCallID: toolCallID, activity: activity))))
    }

    public func discard(force: Bool) async throws {
        await shutdown()
        // A worktree-less session (ran in the main checkout) has nothing to remove.
        guard let worktreeManager, let worktree, let project else { return }
        try await worktreeManager.discard(worktree, in: project, force: force)
    }

    private func gitContext() throws -> (any WorktreeManaging, Worktree) {
        guard let worktreeManager, let worktree else {
            throw BackendError.unsupported("SessionController has no git context")
        }
        return (worktreeManager, worktree)
    }

    // MARK: - Step-boundary handoff (platform plan B2)

    /// Why this controller would not pause or continue a turn for a step handoff.
    public enum StepHandoffError: Error, Equatable, Sendable {
        /// A follow-up is queued behind the running turn; it would start a new turn here as soon
        /// as the paused one closed, so the move waits instead.
        case followUpQueued
        /// A turn is being prepared or the engine is switching, so there is no run to pause yet.
        case turnStarting
        /// A run is already going, so there is nothing to continue.
        case alreadyRunning
        /// The session has no native session to continue.
        case noBackendSession
    }

    /// Set while a turn is paused for a handoff, so `finishRun` keeps its pending approvals:
    /// they travel in the checkpoint instead of being denied as orphans.
    private var pausedForHandoff = false
    /// Approvals carried in from a checkpoint and shown again, by their original IDs, until the
    /// continued run raises the same call (B2: re-registered, never asked again).
    private var carriedApprovals: [ApprovalID: ApprovalRequest] = [:]
    /// Carried approval ID → the live request ID the continued run raised for the same call.
    private var carriedApprovalAliases: [ApprovalID: ApprovalID] = [:]
    /// Answers given on a carried card before the continued run raised its call; forwarded once
    /// when it does.
    private var heldCarriedDecisions: [ApprovalID: (decision: Decision, responder: String)] = [:]

    /// Whether this session's backend can park a turn at a durable step boundary (A4).
    public var supportsStepBoundaries: Bool { backend.supportsStepBoundaries }

    /// Pause the running turn at its next durable step boundary for a handoff, and return its
    /// checkpoint once the run has closed and every event is on disk. Nil when no turn is running,
    /// or the turn ended before reaching a boundary: the session is quiescent. The checkpoint is
    /// stamped with the turn index and the approvals still pending, which stay pending here.
    public func pauseForHandoff() async throws -> AgentStepCheckpoint? {
        guard !preparingTurn, !switchingEngine else { throw StepHandoffError.turnStarting }
        guard runTask != nil, !currentRunFinished else {
            await runTask?.value
            try await snapshotWorktreeForHandoff()  // a refused snapshot commit stops the handoff
            return nil
        }
        guard pendingQueue.isEmpty else { throw StepHandoffError.followUpQueued }
        pausedForHandoff = true
        let paused: AgentStepCheckpoint
        do {
            paused = try await backend.pauseAtNextStep()
        } catch BackendError.notRunning {
            // The turn ended before a boundary: it settles as an ordinary one.
            pausedForHandoff = false
            await runTask?.value
            try await snapshotWorktreeForHandoff()  // a refused snapshot commit stops the handoff
            return nil
        } catch {
            pausedForHandoff = false
            throw error
        }
        // The stream ended without `runFinished`; let `finishRun` settle so the transcript is
        // complete before the transfer copies it, then commit what the steps so far wrote (the
        // lease's quiesce commit ran while the turn was still going).
        await runTask?.value
        // H3 6e (review B6): a refused snapshot (an unfinished merge, cherry-pick, revert or rebase in this worktree)
        // stops the handoff: the paused turn continues here and the refusal is thrown to the move.
        let head: String?
        var snapshotRefusal: (any Error)?
        do {
            head = try await snapshotWorktreeForHandoff()
        } catch {
            head = nil
            snapshotRefusal = error
        }
        let approvals = paused.pendingApprovals.isEmpty
            ? pendingApprovals.values.sorted { $0.createdAt < $1.createdAt }
                .map { AgentStepCheckpoint.PendingApproval($0) }
            : paused.pendingApprovals
        let checkpoint = AgentStepCheckpoint(
            version: paused.version, sessionID: paused.sessionID, backend: paused.backend,
            turn: .init(
                turnIndex: paused.turn.turnIndex ?? userTurnCount,
                nativeTurnID: paused.turn.nativeTurnID),
            stepIndex: paused.stepIndex, native: paused.native,
            pendingToolCall: paused.pendingToolCall, pendingApprovals: approvals,
            worktree: .init(
                path: paused.worktree.path, branch: paused.worktree.branch ?? worktree?.branch,
                headCommit: paused.worktree.headCommit ?? head,
                uncommittedDigest: paused.worktree.uncommittedDigest),
            resume: paused.resume, createdAt: paused.createdAt)
        if let snapshotRefusal {
            _ = await resumeAfterHandoff(at: checkpoint)
            throw snapshotRefusal
        }
        return checkpoint
    }

    /// Commit the worktree as the transfer's quiesce does (best effort, commit only, never
    /// merged upward), and return `HEAD` afterwards.
    ///
    /// H3 6e (review B6): a commit refused because a merge, cherry-pick, revert or rebase is unfinished in this
    /// worktree (`HostGitRefusal.operationInProgress`) is thrown, and the handoff stops: moving the chat would leave its
    /// uncommitted work behind. The refusal also says so in this chat. Any other failure is swallowed as before (the
    /// snapshot is best effort: the move goes ahead with `HEAD` as it is, and a host-git refusal still posts its banner).
    @discardableResult
    private func snapshotWorktreeForHandoff() async throws -> String? {
        guard let worktreeManager, let worktree else { return nil }
        // H3 6d: an unfinished merge, cherry-pick, revert or rebase refuses this commit with a banner (M17) that says what
        // to do next by occasion: bind `.snapshot`.
        do {
            try await GitWorktreeManager.$commitOccasion.withValue(.snapshot) {
                try await worktreeManager.finalize(
                    worktree, commit: .auto(message: "nucleic: step handoff snapshot"), onCommit: nil)
            }
        } catch {
            // H3 6e (review B1, B6; the wiring step): every commit refusal stops the handoff
            // (`HostGitPlumbingCommit.isRefusal`): an unfinished operation (M17) and a worktree not on the branch the app
            // expects (M17b) alike.
            if HostGitPlumbingCommit.isRefusal(error) {
                await note(
                    error is HostGitUnexpectedHead
                        ? "This chat was not moved: its worktree is not on the branch Nucleic expects for it, so its "
                            + "uncommitted changes could not be committed first, and moving it now would leave them "
                            + "behind. Switch the worktree back to its branch, then move the chat again."
                        : "This chat was not moved: its worktree holds an unfinished git operation (a merge, "
                            + "cherry-pick, revert or rebase), and moving it now would leave its uncommitted changes "
                            + "behind. Finish or abort that operation, then move the chat again.",
                    icon: "exclamationmark.triangle")
                throw error
            }
        }
        return (try? await GitRunner().checked(["rev-parse", "HEAD"], in: worktree.path))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Continue a turn a handoff paused, with no new user message: on the destination after the
    /// move, or here after a move that failed before its tombstone. Carried approvals are shown
    /// again under their own IDs rather than asked again. Returns the error the backend refused
    /// the checkpoint with before running anything (`StepResumeError`, or `unsupported` when step
    /// boundaries are off here); the session is then left waiting for the user, who re-prompts.
    /// Nil once the continued run has started.
    @discardableResult
    public func resumeAfterHandoff(at checkpoint: AgentStepCheckpoint) async -> (any Error)? {
        guard runTask == nil, !preparingTurn, !switchingEngine else {
            return StepHandoffError.alreadyRunning
        }
        let nativeID = checkpoint.native.backendSessionID
        guard let backendSessionID = session.backendSessionID ?? (nativeID.isEmpty ? nil : nativeID)
        else { return StepHandoffError.noBackendSession }
        pausedForHandoff = false
        for carried in checkpoint.pendingApprovals {
            let request = ApprovalRequest(
                id: carried.approvalID, sessionID: session.id, toolCallID: carried.toolCallID,
                toolName: carried.toolName, input: carried.input, title: carried.title,
                risk: RiskClassifier.classify(toolName: carried.toolName, input: carried.input),
                createdAt: carried.createdAt)
            carriedApprovals[request.id] = request
            pendingApprovals[request.id] = request
        }

        preparingTurn = true
        await LockWaitRecoveryMonitor.shared.register(self, sessionID: session.id)
        session.status = .running
        session.lastTurnDisposition = nil
        session.updatedAt = now()
        let outcome = await prepareTurn(restartingAfterAutoship: false)
        preparingTurn = false
        guard runTask == nil, !session.status.isTerminal else {
            return StepHandoffError.alreadyRunning
        }
        // A refused session home never reaches the backend (on any placement): the continued run
        // is the refusal itself, which leaves the turn unstarted like a refused checkpoint.
        let stream: AsyncThrowingStream<AgentEvent, Error>
        switch outcome {
        case .refused:
            stream = refusedTurnStream()
        case .ready(let prepared):
            let spec = ResumeSpec(
                sessionID: session.id,
                backendSessionID: backendSessionID,
                worktree: worktreePath,
                model: runModel,
                effort: resolvedEffort,
                autoApprove: session.auto,
                container: prepared.container,
                allowHostExec: allowsHostExec,
                allowMacVMExec: allowsMacVMExec,
                allowMacVMComputer: allowsMacVMComputer,
                allowLinuxVMExec: allowsLinuxVMExec,
                allowLinuxVMComputer: allowsLinuxVMComputer,
                allowAgentContainers: allowsAgentContainers,
                vmShareRoots: vmShareRoots,
                orchestraActive: orchestraActive,
                orchestraWorkerSpawner: activeOrchestraWorkerSpawner,
                blockingWorkerSpawner: activeBlockingWorkerSpawner,
                orchestraPlanHandler: activeOrchestraPlanHandler,
                orchestraSuperviseHandler: activeOrchestraSuperviseHandler,
                orchestraReplyToWorkerHandler: activeOrchestraReplyToWorkerHandler,
                orchestraArchiveSubsessionHandler: activeOrchestraArchiveSubsessionHandler,
                orchestraUpdateWorkerHandler: activeOrchestraUpdateWorkerHandler,
                orchestraLedgerHandler: activeOrchestraLedgerHandler,
                orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
                meshMessaging: meshMessagingHandlers,
                knowledge: knowledgeHandlers,
                obsidian: obsidianWiring,
                obsidianEvents: obsidianEventSink,
                pullRequestReview: activePullRequestReviewHandlers,
                monitorEventSink: monitorEventSink,
                mcp: prepared.mcp, fastMode: runsFast,
                appendSystemPrompt: appendedSystemPrompt(knowledgeBriefing: prepared.knowledgeBriefing))
            stream = backend.resume(at: checkpoint, spec: spec)
        }

        // `consume`, with two differences: a refusal before the first event leaves the turn
        // unstarted instead of errored, and carried approvals are matched to the live ones.
        fanoutFinished = false
        currentRunFinished = false
        currentRunHistoryStart = history.count
        lockWaitRecoveryActive = false
        // A continued turn keeps the index it was paused in, so the destination's trace carries on
        // the source's turn rather than starting one.
        SessionTraceTap.emit(
            session.id, .turnStarted(turnIndex: checkpoint.turn.turnIndex ?? userTurnCount),
            at: now())
        let (gate, opener) = AsyncStream<(any Error)?>.makeStream()
        runTask = Task {
            var opened = false
            do {
                for try await event in stream {
                    if !opened { opened = true; opener.yield(nil) }
                    for forwarded in await carriedApprovalEvents(for: event) {
                        await ingest(forwarded)
                    }
                }
                if !opened { opened = true; opener.yield(nil) }
            } catch {
                if !opened, Self.refusesCheckpoint(error) {
                    opened = true
                    opener.yield(error)
                } else {
                    if !opened { opened = true; opener.yield(nil) }
                    await ingest(synthetic(.error(AgentError(recoverable: false, message: "\(error)"))))
                    await ingest(synthetic(.runFinished(RunFinished(outcome: .errored))))
                }
            }
            opener.finish()
            carriedApprovals.removeAll()
            carriedApprovalAliases.removeAll()
            heldCarriedDecisions.removeAll()
            await finishRun()
        }
        for await refusal in gate { return refusal }
        return nil
    }

    /// The backend declined the checkpoint before running anything: the A5 pre-flight, or step
    /// boundaries switched off on this host. A refused session home is the same shape: nothing ran.
    static func refusesCheckpoint(_ error: any Error) -> Bool {
        if error is StepResumeError { return true }
        if error is SessionHomeRefusal { return true }
        if error is ReadOnlyTurnRefusal { return true }
        // H3 round 6d: a turn refused for a linked project folder started nothing either.
        if let refusal = error as? HostGitRefusal, case .linkedFolder = refusal { return true }
        if let backendError = error as? BackendError, case .unsupported = backendError {
            return true
        }
        return false
    }

    /// One event of a continued run, with carried approvals folded in: the live request for a
    /// carried call is not shown again (the carried card stands for it, and an answer held for it
    /// goes to the backend now), and its resolution is recorded under the carried ID.
    private func carriedApprovalEvents(for event: AgentEvent) async -> [AgentEvent] {
        switch event.kind {
        case .approvalRequested(let request):
            guard let carried = carriedApprovals.values.first(where: {
                Self.sameCall($0, request)
            }) else { return [event] }
            carriedApprovals[carried.id] = nil
            carriedApprovalAliases[carried.id] = request.id
            if let held = heldCarriedDecisions.removeValue(forKey: carried.id) {
                try? await backend.respond(to: request.id, held.decision, by: held.responder)
            }
            return []
        case .approvalResolved(let resolved):
            guard let carriedID = carriedApprovalAliases.first(where: { $0.value == resolved.id })?.key
            else { return [event] }
            carriedApprovalAliases[carriedID] = nil
            return [AgentEvent(
                sessionID: event.sessionID, seq: event.seq, at: event.at, backend: event.backend,
                nativeType: event.nativeType,
                kind: .approvalResolved(ApprovalResolved(
                    id: carriedID, decision: resolved.decision, decidedBy: resolved.decidedBy,
                    decidedAt: resolved.decidedAt)))]
        default:
            return [event]
        }
    }

    /// A carried approval and a live request are for the same call: the same tool call ID when
    /// both have one, else the same tool and input.
    static func sameCall(_ carried: ApprovalRequest, _ live: ApprovalRequest) -> Bool {
        if let a = carried.toolCallID, let b = live.toolCallID { return a == b }
        return carried.toolName == live.toolName
            && carried.input.canonicalString() == live.input.canonicalString()
    }

    /// `respondToApproval`'s first step: an answer on a carried card. Forwarded to the live
    /// request once the continued run has raised it, else held (first answer wins) and the card
    /// dismissed until then. False for any other ID.
    private func answerCarriedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws -> Bool {
        if let live = carriedApprovalAliases[id] {
            try await backend.respond(to: live, decision, by: responder)
            return true
        }
        guard carriedApprovals[id] != nil else { return false }
        if heldCarriedDecisions[id] == nil {
            heldCarriedDecisions[id] = (decision, responder)
            pendingApprovals[id] = nil
        }
        return true
    }

    // MARK: - The single-writer ingest pipeline (RUNTIME §2)

    /// Event kinds that count as user-visible session activity — the ones that restamp
    /// `updatedAt` (the sidebar's "updated X ago", Recents and archived ordering).
    /// Streaming-progress kinds don't qualify: they arrive at token cadence and their only
    /// UI effect is the transcript, which never reads `updatedAt`. Account-level pushes
    /// (`rateLimit`, `codexUsage`) aren't *session* activity either — a quota window
    /// arriving out of band must not float an idle chat up the Recents list.
    private static func stampsActivity(_ kind: AgentEvent.Kind) -> Bool {
        switch kind {
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta,
            .toolCallCompleted, .toolResult, .fileChange, .usage, .raw,
            .rateLimit, .codexUsage:
            return false
        case .sessionStarted, .userText, .approvalRequested, .approvalResolved,
            .turnCompleted, .runFinished, .error, .note:
            return true
        case .stepStarted, .stepCompleted:
            return false  // A4 step markers: tool-cadence bookkeeping, not session activity
        }
    }

    private func ingest(_ incoming: AgentEvent) async {
        // A private turn (Context Switch's handover author) is diverted before anything can make it
        // canonical: its prose is handed to the requesting caller and dropped here, so it never gets
        // a seq, never reaches the JSONL or `history`, and never fans out. Skipping status
        // derivation is safe — `SessionStatus.transition` maps every diverted kind to `.running`,
        // which the session already is, and none of them restamp `updatedAt`.
        if privateRun, Self.isPrivate(incoming.kind) {
            for continuation in privateRunSubscribers.values { continuation.yield(incoming) }
            return
        }
        // A managed worker's interrupted turn is a failed delegated task, not a successful return.
        // Record that failure before the terminal event releases `join()`, so the Orchestra runner
        // reports `.failed` through its existing last-error path. Keep it recoverable: interruption
        // remains a resumable chat outcome and must not be rewritten into a fatal session error.
        if isOrchestraWorker,
           case .runFinished(let finished) = incoming.kind,
           finished.outcome == .interrupted
        {
            await ingest(synthetic(.error(AgentError(
                recoverable: true, message: "The subagent was interrupted before it completed."))))
        }
        // Read before the terminal event can end a private turn: the trace skips the whole of one.
        let tracesThisEvent = !privateRun
        let queuedEvent = eventMarkingQueuedInterruption(incoming)
        var event = await eventMarkingLockWait(queuedEvent)
        // A private turn's non-diverted events (lifecycle, usage, errors) are recorded normally,
        // but the caller still needs them verbatim, and the terminal event closes the turn out.
        if privateRun {
            for continuation in privateRunSubscribers.values { continuation.yield(event) }
            if case .runFinished = event.kind {
                event = Self.eventWithoutFinalText(event)
                endPrivateRun()
            }
        }
        // 1. Canonical seq — the single serialization point (RUNTIME §2.1).
        let canonical: AgentEvent
        do {
            canonical = try await transcript.append(event)
        } catch {
            canonical = event  // degrade: keep the provisional event rather than drop it
        }

        // 2. Derived status + metadata.
        let statusBefore = session.status
        // `runFinished` is the lifecycle boundary even when a backend leaks trailing transport or
        // cleanup events before closing its stream. In particular, an interrupted conversational
        // worker settles to `.awaitingInput`; without this guard a late raw/tool event would promote
        // that non-terminal presentation state back to `.running`, leaving Orchestra convinced the
        // worker was still in progress forever. A real queued follow-up explicitly sets `.running`
        // in `sendInput`, and preserving the current value here keeps that close-window behavior.
        if !currentRunFinished {
            session.status = derivedStatus(session.status, canonical.kind)
        }
        session.lastSeq = canonical.seq
        // Background waiting is structural, not an AI classification. Persist it at the same
        // single-writer boundary as the terminal event itself so monitor-backed turns never spend
        // a durability/UI window looking like an ordinary unclassified completion. AppStore still
        // handles resource pins and broadcasts when it observes this event; the canonical session
        // record is already truthfully "Monitoring…" even if that observer is delayed or detached.
        if case .runFinished(let finished) = canonical.kind, finished.waitingOnBackground {
            session.lastTurnDisposition = .waitingBackground
        }
        if case .runFinished(let finished) = canonical.kind, finished.waitingOnLock {
            lockWaitRecoveryActive = true
        }
        // Canonical freshness (`lastSeq`) and sidebar-visible freshness (`updatedAt`) are
        // deliberately separate (docs/MAIN_THREAD_PERFORMANCE_PLAN.md item 3): a streaming
        // delta advances `lastSeq` without restamping `updatedAt`, so a token burst no
        // longer rewrites the session record every event — which is what kept every
        // `SessionSummary` "changed" and re-invalidated the whole sidebar, Recents, and
        // dashboard at streaming cadence. Real activity (turn boundaries, user text,
        // approvals, errors, notes) and any status transition still restamp, so "updated
        // X ago", Recents order, and archived order stay honest at turn granularity.
        if Self.stampsActivity(canonical.kind) || session.status != statusBefore {
            session.updatedAt = now()
        }

        // Track whether the most recent thing to happen here was a *successful* autoship
        // merge: true only when the newest event is the merge-queue's success note, and
        // cleared by anything else — a later turn, a user message, or even a subsequent
        // failed/conflict autoship note (the marker reflects the latest outcome, not just
        // that autoship ran). Drives the sidebar's shipped-package icon.
        if case .note(let note) = canonical.kind {
            session.lastEventWasAutoship = note.autoshipShipped
        } else {
            session.lastEventWasAutoship = false
        }

        switch canonical.kind {
        case .sessionStarted(let started):
            session.backendSessionID = started.backendSessionID
            if session.model == nil { session.model = started.model }
            session.nativeTranscriptPath = started.nativeTranscriptPath
        case .approvalRequested(let request):
            pendingApprovals[request.id] = request
        case .approvalResolved(let resolved):
            pendingApprovals[resolved.id] = nil
        case .note(let note):
            // A hang alert opens (`resolution == nil`) or closes out. Both notes stay in the
            // transcript as the historical record; this set is what the composer presents live.
            if let stall = note.processStall {
                if stall.resolution == nil {
                    if !activeStalls.contains(where: { $0.id == stall.id }) {
                        activeStalls.append(stall)
                    }
                } else {
                    activeStalls.removeAll { $0.id == stall.id }
                }
            }
        case .runFinished:
            currentRunFinished = true
            // Nothing the agent launched this turn is still in flight, so any alert still open has
            // no process left to kill (its closing note can be lost if the monitor's cancel races
            // the process exit). Retire them with the turn rather than leaving a dead popup pinned
            // over the composer — the transcript keeps the alert either way.
            activeStalls.removeAll()
        default:
            break
        }

        // Durability at meaningful boundaries (RUNTIME open-Q #2: batched fsync).
        switch canonical.kind {
        case .turnCompleted, .runFinished, .approvalRequested, .approvalResolved:
            try? await transcript.sync()
        default:
            break
        }

        // 3. Metadata persistence at meaningful boundaries (best-effort — a store
        //    failure must not break the canonical transcript or fan-out).
        if let metadataStore {
            switch canonical.kind {
            case .approvalRequested(let request):
                try? await metadataStore.saveApproval(request)
                try? await metadataStore.saveSession(session)
            case .approvalResolved(let resolved):
                try? await metadataStore.resolveApproval(resolved)
                try? await metadataStore.saveSession(session)
            case .sessionStarted, .turnCompleted, .runFinished, .error:
                try? await metadataStore.saveSession(session)
            default:
                break
            }
        }

        // 4. Fan-out to in-process subscribers.
        history.append(canonical)
        if case .runFinished(let finished) = canonical.kind {
            // A terminal outcome, especially `.interrupted`, is the turn boundary. Do not make
            // Orchestra wait for a harness transport that lingers after reporting it.
            resolveTurnEndWaiters(finished)
        } else if isOrchestraWorker, statusBefore != .error, session.status == .error {
            // Some backends can emit a fatal error without a `runFinished` bookend (or can linger
            // indefinitely before emitting it). The worker is already terminal in the session state
            // machine, so release its Orchestra runner now. It will turn the transcript error into a
            // failed coordinator event, waking a supervisor parked in `nucleic_supervise`.
            resolveTurnEndWaiters(nil)
        }
        if Self.isContextSwitchDivider(canonical) {
            latestContextSwitchDividerSeq = canonical.seq
        }
        for continuation in subscribers.values {
            continuation.yield(canonical)
        }
        // The trace follows the same canonical stream (a private turn's prose never gets here).
        if tracesThisEvent, let signal = SessionTraceTap.signal(for: canonical.kind) {
            SessionTraceTap.emit(session.id, signal, at: canonical.at)
        }
    }

    /// Attach the queue-specific reason to the backend's terminal interrupt before it is made
    /// canonical. Any other terminal result wins a completion race and clears the pending marker,
    /// so it can never leak onto a later turn.
    private func eventMarkingQueuedInterruption(_ event: AgentEvent) -> AgentEvent {
        guard interruptingToSendQueuedMessages,
              case .runFinished(let finished) = event.kind
        else { return event }
        interruptingToSendQueuedMessages = false
        guard finished.outcome == .interrupted else { return event }
        return AgentEvent(
            sessionID: event.sessionID, seq: event.seq, at: event.at, backend: event.backend,
            nativeType: event.nativeType,
            kind: .runFinished(RunFinished(
                outcome: finished.outcome, finalText: finished.finalText,
                totalUsage: finished.totalUsage, durationMs: finished.durationMs,
                waitingOnBackground: finished.waitingOnBackground,
                waitingOnLock: finished.waitingOnLock,
                interruptionReason: .sendQueuedMessages)))
    }

    /// Strip a private turn's final message before its terminal event becomes canonical.
    /// `RunFinished.finalText` is the agent's last reply repeated — `TranscriptRenderIndex` turns
    /// it into a searchable excerpt and payload — so leaving it would put the very prose the
    /// diversion exists to hide back into the record. An `.errored` outcome is left intact: its
    /// `finalText` is the harness's failure reason, not agent prose, and both the transcript's
    /// auth-error banner and the fleet feed read it to explain what went wrong.
    private static func eventWithoutFinalText(_ event: AgentEvent) -> AgentEvent {
        guard case .runFinished(let finished) = event.kind,
              finished.finalText != nil, finished.outcome != .errored
        else { return event }
        return AgentEvent(
            sessionID: event.sessionID, seq: event.seq, at: event.at, backend: event.backend,
            nativeType: event.nativeType,
            kind: .runFinished(RunFinished(
                outcome: finished.outcome, finalText: nil,
                totalUsage: finished.totalUsage, durationMs: finished.durationMs,
                waitingOnBackground: finished.waitingOnBackground,
                waitingOnLock: finished.waitingOnLock,
                interruptionReason: finished.interruptionReason)))
    }

    /// A blocking edit gate can outlive the provider turn which called it. Convert that turn-end
    /// into the same structural background-wait signal used by `nucleic_monitor`; AppStore then
    /// suppresses Done/autoship/teardown while the lock queue watches for the availability edge.
    private func eventMarkingLockWait(_ event: AgentEvent) async -> AgentEvent {
        guard case .runFinished(let finished) = event.kind,
              await LockWaitRecoveryMonitor.shared.turnStopped(sessionID: session.id)
        else { return event }
        return AgentEvent(
            sessionID: event.sessionID, seq: event.seq, at: event.at, backend: event.backend,
            nativeType: event.nativeType,
            kind: .runFinished(RunFinished(
                outcome: finished.outcome, finalText: finished.finalText,
                totalUsage: finished.totalUsage, durationMs: finished.durationMs,
                waitingOnBackground: true,
                waitingOnLock: true,
                interruptionReason: finished.interruptionReason)))
    }

    /// Whether lock reconciliation must preserve this session's existing locks while a stopped
    /// edit gate watches for its queued lock. The flag clears only when the recovery run begins.
    var retainingLocksForLockWait: Bool { lockWaitRecoveryActive }

    /// Resolve every approval still pending now that the run has ended. With the backend
    /// stream closed there is no live waiter left to answer — the request cards are orphaned
    /// (their Allow/Deny buttons would call into a coordinator that no longer holds the
    /// continuation, so clicking changes nothing on screen). This happens when a run ends
    /// before an approval is answered: the agent deny-resolves at teardown but the
    /// `approvalResolved` races the stream close and is dropped, or the waiter is lost
    /// outright when the transport drops (e.g. the Mac sleeps mid-approval and the CLI gives
    /// up). Emit a synthetic `approvalResolved` (deny, by "system") for each so the normal
    /// `ingest` path dismisses the card, records the resolution, and tells any connected
    /// phone to dismiss it too. A no-op when nothing is pending; `ingest`'s per-id removal
    /// keeps this from double-resolving an approval whose real `approvalResolved` already
    /// arrived (that id is gone from the set, so it isn't iterated).
    private func resolveOrphanedApprovals(reason: String) async {
        guard !pendingApprovals.isEmpty else { return }
        for request in pendingApprovals.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            await ingest(
                synthetic(
                    .approvalResolved(
                        ApprovalResolved(
                            id: request.id,
                            decision: .deny(reason: reason),
                            decidedBy: "system",
                            decidedAt: now()))))
        }
    }

    /// Retire the approvals a controller was rebuilt with. A request's continuation lives only in
    /// the process that raised it, so once Nucleic has relaunched (or the controller was dropped and
    /// re-hydrated) the freshly built backend has no waiter for any of them: the agent process that
    /// asked is gone, and every backend answers a response for such an id with "No outstanding
    /// approval". Left pending, the card is a dead Allow/Deny that reappears after each click.
    /// Goes through the same synthetic-deny `ingest` path as a run ending unanswered, so the
    /// transcript, `approval.resolved_at`, the UI and any connected phone all converge.
    public func retireApprovalsOrphanedByRelaunch() async {
        await resolveOrphanedApprovals(reason: "Nucleic was closed before this request was answered.")
    }

    private func finishRun() async {
        // Before `runTask` clears: a private turn whose stream died without a terminal event must
        // still stop diverting and release its caller, and `beginPrivateTurn` reads the two
        // together to tell "the turn never started" from "the turn already ended".
        endPrivateRun()
        runTask = nil
        // A backend stream should carry its terminal event, but if an interrupted process exits
        // without one, preserve both lifecycle settlement and the queue-specific transcript label.
        if interruptingToSendQueuedMessages {
            interruptingToSendQueuedMessages = false
            await ingest(synthetic(.runFinished(RunFinished(
                outcome: .interrupted, interruptionReason: .sendQueuedMessages))))
        }
        if !currentRunFinished {
            // Preserve the old `join()` fallback for a malformed conversational stream that closes
            // without a terminal event: turn-boundary waiters must not become a different hang.
            resolveTurnEndWaiters(nil)
        }
        // Dismiss any approval cards orphaned by this run ending — the single choke point
        // every run passes through, so a lost/raced `approvalResolved` can never leave a
        // dead Allow/Deny card on screen. Runs before any conversational follow-up turn
        // starts, so a stale approval can't bleed into the next turn.
        if !pausedForHandoff || currentRunFinished { await resolveOrphanedApprovals(reason: "The run ended before this request was answered.") }
        // H2-G0: a read-only data root ran no agent, so there is no login to adopt from a home.
        if readOnlyDataRootRefusal() == nil {
            syncCodexLoginBack()
            syncGrokLoginBack()
        }
        if conversational {
            // Follow-ups that arrived mid-close run now — never dropped. (Guarded on
            // non-terminal so messages queued just as the session is shutting down or
            // erroring out are discarded rather than resurrecting a dead session.) The whole
            // queue coalesces into one combined turn: the discrete items exist for the
            // composer's per-message display; the agent still sees a single follow-up.
            if !pendingQueue.isEmpty, !session.status.isTerminal {
                let restartingAfterAutoship = session.lastEventWasAutoship
                let combined = AgentInput(parts: pendingQueue.flatMap { $0.input.parts })
                // Silent (machine-injected) items steer the backend but are never echoed, so the
                // transcript reflects only what the user actually sent.
                let visibleText = pendingQueue
                    .filter { !$0.silent }
                    .compactMap { $0.input.plainText }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                pendingQueue.removeAll()
                refreshQueuedState()
                // The queued messages weren't injected when they arrived (so they wouldn't
                // interleave with the just-finished turn). Inject the combined text now, as the
                // turn it actually drives begins.
                if !visibleText.isEmpty {
                    await ingest(synthetic(.userText(makeUserChunk(visibleText))))
                }
                await startConversationalTurn(
                    combined, restartingAfterAutoship: restartingAfterAutoship)
                return
            }
            pendingQueue.removeAll()
            refreshQueuedState()
            // A turn ended; the session stays alive for the next message. Keep
            // subscribers attached. Status was set to awaitingInput/error by the
            // turn's runFinished; if the stream died without one, settle to awaiting.
            if !session.status.isTerminal && session.status != .awaitingInput {
                session.status = .awaitingInput
                session.updatedAt = now()
            }
            try? await transcript.sync()
            return
        }
        // One-shot: a well-behaved backend already emitted a terminal runFinished; if
        // not (backend died mid-turn), synthesize one so the session never lingers
        // non-terminal with the process gone.
        if !session.status.isTerminal {
            await ingest(synthetic(.runFinished(RunFinished(outcome: .interrupted))))
        }
        try? await transcript.sync()
        finishSubscribers()
    }

    private func finishSubscribers() {
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
        fanoutFinished = true
    }

    /// Whether `finishSubscribers()` has closed the fan-out with no run since. Read by
    /// `subscribe()` so a stream handed out after the end is born finished rather than
    /// parked forever; cleared by `consume` when a new run reopens the fan-out.
    private var fanoutFinished = false

    /// Builds a synthetic event the adapter never produced (errors, lifecycle
    /// markers). Provisional seq is 0 — `TranscriptWriter` assigns the canonical one.
    private func synthetic(_ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: session.id, seq: 0, at: now(),
            backend: session.backend, nativeType: nil, kind: kind)
    }

    /// Shared by every divider that detaches the native conversation (an engine switch or a
    /// compaction). The transcript's context-usage fold resets at one, and `revert` refuses to
    /// cross one.
    private static let contextSwitchDividerIcon = "arrow.triangle.2.circlepath"
    private static let contextSwitchDividerPrefix = "⇄ Context switched"
    private static let contextCompactionDividerPrefix = "⇄ Context compacted"

    public static func isContextSwitchDivider(_ event: AgentEvent) -> Bool {
        guard case .note(let note) = event.kind else { return false }
        return note.icon == contextSwitchDividerIcon
            && (note.text.hasPrefix(contextSwitchDividerPrefix)
                || note.text.hasPrefix(contextCompactionDividerPrefix))
    }
}
