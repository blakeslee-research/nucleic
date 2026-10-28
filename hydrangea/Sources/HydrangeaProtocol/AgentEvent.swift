import Foundation

/// The normalized event model (BACKEND_PROTOCOL §3). Every backend translates its
/// native output into this; UI, sync, and persistence consume only this.
public struct AgentEvent: Sendable, Codable, Equatable {
    public let sessionID: SessionID
    /// Monotonic per session. Adapters stamp a provisional value; the canonical
    /// seq is (re)assigned by TranscriptWriter at append (RUNTIME §2.1).
    public let seq: UInt64
    public let at: Date
    public let backend: BackendID
    /// Original CLI type, for debugging/forensics.
    public let nativeType: String?
    public let kind: Kind

    public init(
        sessionID: SessionID,
        seq: UInt64,
        at: Date,
        backend: BackendID,
        nativeType: String?,
        kind: Kind
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.at = at
        self.backend = backend
        self.nativeType = nativeType
        self.kind = kind
    }

    /// Copy with a different seq — used by TranscriptWriter to assign the canonical value.
    public func withSeq(_ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq, at: at, backend: backend,
            nativeType: nativeType, kind: kind)
    }

    /// Copy with a different kind at the same seq — used by the transcript projections to show an
    /// activity note's settled form in the started note's row.
    public func replacingKind(_ kind: Kind) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq, at: at, backend: backend,
            nativeType: nativeType, kind: kind)
    }
}

extension AgentEvent {
    public enum Kind: Sendable, Equatable {
        case sessionStarted(SessionStarted)
        /// A user turn we injected (the agent CLI doesn't echo input in stream mode);
        /// part of the transcript so chat history is complete and replayable.
        case userText(TextChunk)
        case assistantText(TextChunk)
        case thinking(TextChunk)
        case toolCallStarted(ToolCall)
        case toolCallInputDelta(ToolInputDelta)
        case toolCallCompleted(ToolCall)
        case toolResult(ToolResult)
        case fileChange(FileChange)
        case approvalRequested(ApprovalRequest)
        case approvalResolved(ApprovalResolved)
        case usage(Usage)
        case rateLimit(RateLimit)
        /// A Codex (ChatGPT-subscription) rate-limit snapshot read at startup or pushed out of
        /// band (`account/rateLimits/updated`) — the weekly window the quota cards render. The
        /// Codex analog of `rateLimit`; carried as telemetry (hidden from the transcript, folded
        /// into `AppStore.codexUsage`).
        case codexUsage(CodexUsage)
        case turnCompleted(TurnCompleted)
        case runFinished(RunFinished)
        case error(AgentError)
        /// A system-generated log line injected into the transcript — e.g. a
        /// user-triggered git action from the header, or the backend narrating a
        /// host-command wait (HOST_EXEC §concurrency). Rendered as a muted note so it
        /// reads as app chatter, not the agent's words.
        case note(NoteEvent)
        /// Unrecognized native event, passthrough (drift signal — OBSERVABILITY A.5).
        case raw(Raw)
        /// A tool-call step began (platform plan A4). **Capability-gated on the wire**: an older
        /// peer's decoder throws on the tag (see `Kind.init(from:)`), so a host sends it only to a
        /// client that advertised `WireClientCapabilities.canReceiveStepEvents` and downconverts it
        /// to `raw` for everyone else.
        case stepStarted(StepStarted)
        /// A tool-call step's result is durable in the backend's native transcript, so a pause
        /// here resumes the same turn (A4). Gated exactly like `stepStarted`.
        case stepCompleted(StepCompleted)

        /// Stable tag, used as the Codable discriminator and in logs/metrics.
        public var tag: String {
            switch self {
            case .sessionStarted: "sessionStarted"
            case .userText: "userText"
            case .assistantText: "assistantText"
            case .thinking: "thinking"
            case .toolCallStarted: "toolCallStarted"
            case .toolCallInputDelta: "toolCallInputDelta"
            case .toolCallCompleted: "toolCallCompleted"
            case .toolResult: "toolResult"
            case .fileChange: "fileChange"
            case .approvalRequested: "approvalRequested"
            case .approvalResolved: "approvalResolved"
            case .usage: "usage"
            case .rateLimit: "rateLimit"
            case .codexUsage: "codexUsage"
            case .turnCompleted: "turnCompleted"
            case .runFinished: "runFinished"
            case .error: "error"
            case .note: "note"
            case .raw: "raw"
            case .stepStarted: "stepStarted"
            case .stepCompleted: "stepCompleted"
            }
        }

        /// The A4 step markers, the kinds an older peer cannot decode. The mesh gate keys on this.
        public var isStepBoundary: Bool {
            switch self {
            case .stepStarted, .stepCompleted: true
            default: false
            }
        }
    }

    /// This event as a peer that did not advertise `canReceiveStepEvents` may receive it: a step
    /// marker becomes `raw` carrying the marker's own JSON, at the **same** seq and `nativeType`;
    /// every other kind is returned unchanged. Downconverted rather than dropped, because the
    /// receiving mirror (`TranscriptMirrorStore.append`) accepts only seq-contiguous runs and would
    /// stall at the first hole for good; `raw` is a kind every deployed decoder knows, and the
    /// transcript projections hide it outside debug views.
    public func downconvertingStepBoundary() -> AgentEvent {
        guard kind.isStepBoundary else { return self }
        let native = (try? JSONEncoder().encode(kind)).flatMap { try? JSONValue(parsing: $0) }
            ?? .object(["type": .string(kind.tag)])
        return replacingKind(.raw(Raw(native: native)))
    }
}

// MARK: - Payloads (BACKEND_PROTOCOL §3.1)

public struct SessionStarted: Sendable, Codable, Equatable {
    /// Native session id — captured for resume.
    public let backendSessionID: String
    public let model: String
    public let cwd: String
    public let toolNames: [String]
    public let nativeTranscriptPath: String?

    public init(
        backendSessionID: String, model: String, cwd: String,
        toolNames: [String], nativeTranscriptPath: String? = nil
    ) {
        self.backendSessionID = backendSessionID
        self.model = model
        self.cwd = cwd
        self.toolNames = toolNames
        self.nativeTranscriptPath = nativeTranscriptPath
    }
}

public struct TextChunk: Sendable, Codable, Equatable {
    /// Groups deltas of one assistant message.
    public let messageID: String
    /// Delta if isPartial, else full text.
    public let text: String
    public let isPartial: Bool
    /// When this message was produced *inside* a spawned subagent, the id of the parent `Task`
    /// tool call (Claude's `parent_tool_use_id`); nil for the main agent's own turns. Lets the
    /// transcript nest a subagent's prose/thinking under its card instead of leaking it into
    /// the top-level conversation. Optional, so older transcripts (which lack it) decode as nil.
    public let parentToolCallID: String?

    /// The Intelligence router decision that selected the chat's fixed backend. Present only on
    /// the opening Nucleic-injected `userText` event when automatic routing chose the model;
    /// follow-up user messages, assistant text, and thinking chunks leave it nil. Captured on the
    /// event rather than read from mutable session metadata so the opening transcript row stays
    /// truthful after the slider or model changes.
    public let routing: PromptRoutingDecision?

    public init(
        messageID: String, text: String, isPartial: Bool,
        parentToolCallID: String? = nil, routing: PromptRoutingDecision? = nil
    ) {
        self.messageID = messageID
        self.text = text
        self.isPartial = isPartial
        self.parentToolCallID = parentToolCallID
        self.routing = routing
    }
}

/// Immutable, display-ready provenance for one automatically routed prompt. Strings keep this
/// wire/transcript type independent of NucleicCore's routing matrix while preserving enough
/// information for every client to explain both the classification and the concrete choice.
public struct PromptRoutingDecision: Sendable, Codable, Equatable {
    /// `PromptPurpose.rawValue` at the time the prompt was sent.
    public let purpose: String
    /// `IntelligenceLevel.rawValue` selected by the user.
    public let level: Int
    /// Concrete model SKU and provider effort that actually drove the turn.
    public let model: String
    public let effort: String
    /// Human-readable classifier provenance plus the router's model-choice rationale.
    public let reason: String

    public init(purpose: String, level: Int, model: String, effort: String, reason: String) {
        self.purpose = purpose
        self.level = level
        self.model = model
        self.effort = effort
        self.reason = reason
    }
}

public struct ToolCall: Sendable, Codable, Equatable {
    public let toolCallID: String
    public let name: String
    public let input: JSONValue
    public let parentToolCallID: String?

    public init(toolCallID: String, name: String, input: JSONValue, parentToolCallID: String? = nil) {
        self.toolCallID = toolCallID
        self.name = name
        self.input = input
        self.parentToolCallID = parentToolCallID
    }
}

public struct ToolInputDelta: Sendable, Codable, Equatable {
    public let toolCallID: String
    public let partialJSON: String

    public init(toolCallID: String, partialJSON: String) {
        self.toolCallID = toolCallID
        self.partialJSON = partialJSON
    }
}

public struct ToolResult: Sendable, Codable, Equatable {
    public let toolCallID: String
    public let content: JSONValue
    public let isError: Bool

    public init(toolCallID: String, content: JSONValue, isError: Bool) {
        self.toolCallID = toolCallID
        self.content = content
        self.isError = isError
    }
}

public struct FileChange: Sendable, Codable, Equatable {
    public enum ChangeKind: String, Sendable, Codable {
        case add, update, delete, rename
    }
    public let path: String
    public let kind: ChangeKind
    public let toolCallID: String?
    public let diffHint: String?

    public init(path: String, kind: ChangeKind, toolCallID: String? = nil, diffHint: String? = nil) {
        self.path = path
        self.kind = kind
        self.toolCallID = toolCallID
        self.diffHint = diffHint
    }
}

public struct Usage: Sendable, Codable, Equatable {
    public let inputTokens: Int?
    public let cachedInputTokens: Int?
    /// Tokens written to the prompt cache this turn (`cache_creation_input_tokens`).
    /// Billed at a premium; a healthy multi-turn session writes the stable prefix
    /// once and then reads it. A large value on *every* turn is the signature of a
    /// prefix that keeps changing (cache thrash) — see token-cost diagnostics.
    public let cacheCreationInputTokens: Int?
    public let outputTokens: Int?
    public let reasoningTokens: Int?
    public let costUSD: Double?
    /// The input size (regular + cache-read + cache-creation) of the turn's *final*
    /// model call — i.e. the live context-window occupancy. Distinct from the token
    /// fields above, which are summed across every call in an agentic turn (and so far
    /// exceed the window): use this, not their sum, for context-usage %. From the result
    /// `usage.iterations` last entry; nil if the backend doesn't report per-call usage.
    public let contextInputTokens: Int?

    public init(
        inputTokens: Int? = nil, cachedInputTokens: Int? = nil,
        cacheCreationInputTokens: Int? = nil, outputTokens: Int? = nil,
        reasoningTokens: Int? = nil, costUSD: Double? = nil,
        contextInputTokens: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.costUSD = costUSD
        self.contextInputTokens = contextInputTokens
    }

    /// Every token this turn moved — new input, cache reads, cache writes, output, and any
    /// separately-reported reasoning — folded into one "tokens used" figure. The categories are
    /// disjoint (a provider's `inputTokens` excludes the cached portion, and `reasoningTokens` is
    /// reported apart from `outputTokens` only when it isn't already folded into it), so summing
    /// them never double-counts. This is what the home dashboard totals and what shades the
    /// activity grid by day. Distinct from ``contextInputTokens``, which is a single call's
    /// window occupancy, not the turn's throughput.
    public var totalTokens: Int {
        (inputTokens ?? 0) + (cachedInputTokens ?? 0) + (cacheCreationInputTokens ?? 0)
            + (outputTokens ?? 0) + (reasoningTokens ?? 0)
    }

    /// New input plus output — the narrower figure the chat header's "N tok" readout reports.
    /// Lives here rather than at each call site because an Orchestra supervisor's header adds its
    /// workers' spend to its own (see `AppStore.workerTokenRollup(for:)`), and the two tallies
    /// have to be folded by the same rule or the sum means nothing.
    public var headerTokens: Int { (inputTokens ?? 0) + (outputTokens ?? 0) }
}

/// Rate-limit telemetry the CLI emits out of band (`rate_limit_event`, claude
/// 2.1.167 — M0 finding 6). Surfaced as a first-class event so the UI can warn the
/// user before a window resets rather than letting it pass through as `.raw`.
public struct RateLimit: Sendable, Codable, Equatable {
    /// e.g. "allowed" | "allowed_warning" | "rejected".
    public let status: String?
    /// e.g. "five_hour".
    public let rateLimitType: String?
    /// When the current window resets.
    public let resetsAt: Date?
    public let isUsingOverage: Bool?
    public let overageStatus: String?

    public init(
        status: String? = nil, rateLimitType: String? = nil, resetsAt: Date? = nil,
        isUsingOverage: Bool? = nil, overageStatus: String? = nil
    ) {
        self.status = status
        self.rateLimitType = rateLimitType
        self.resetsAt = resetsAt
        self.isUsingOverage = isUsingOverage
        self.overageStatus = overageStatus
    }
}

public struct TurnCompleted: Sendable, Codable, Equatable {
    public let stopReason: String?
    public let usage: Usage?

    public init(stopReason: String?, usage: Usage?) {
        self.stopReason = stopReason
        self.usage = usage
    }
}

public struct RunFinished: Sendable, Codable, Equatable {
    public enum Outcome: String, Sendable, Codable {
        case completed, interrupted, errored, maxTurns
    }
    /// Why an interrupted run was stopped. `nil` is the ordinary Stop action; a value lets
    /// transcript surfaces explain a more specific user intent without adding a new lifecycle
    /// outcome that older readers would reject.
    public enum InterruptionReason: String, Sendable, Codable {
        case sendQueuedMessages
    }
    public let outcome: Outcome
    public let finalText: String?
    public let totalUsage: Usage?
    public let durationMs: Int?
    public let interruptionReason: InterruptionReason?
    /// The turn ended with a background watch (`nucleic_monitor`) still armed: the agent isn't
    /// done and isn't blocked on the user — it's waiting to be re-invoked when the watch fires.
    /// Refines the settled `.awaitingInput` into a "Monitoring…" disposition and suppresses the
    /// turn-end notification (see `TurnDisposition.waitingBackground`). Defaults false. The Claude
    /// backend sets it for `nucleic_monitor`; the session controller may also set it when a queued
    /// edit lock outlives the provider turn and becomes that session's availability monitor.
    public let waitingOnBackground: Bool
    /// This background wait is specifically a stopped edit-gate lock request. Unlike a general
    /// `nucleic_monitor` wait, the session is still inside one logical edit sequence and must retain
    /// locks it acquired earlier in that sequence until the recovery turn starts.
    public let waitingOnLock: Bool

    public init(
        outcome: Outcome, finalText: String? = nil, totalUsage: Usage? = nil,
        durationMs: Int? = nil, waitingOnBackground: Bool = false, waitingOnLock: Bool = false,
        interruptionReason: InterruptionReason? = nil
    ) {
        self.outcome = outcome
        self.finalText = finalText
        self.totalUsage = totalUsage
        self.durationMs = durationMs
        self.waitingOnBackground = waitingOnBackground
        self.waitingOnLock = waitingOnLock
        self.interruptionReason = interruptionReason
    }

    private enum CodingKeys: String, CodingKey {
        case outcome, finalText, totalUsage, durationMs, waitingOnBackground, waitingOnLock,
             interruptionReason
    }

    // Custom decode so background-wait flags default to false when absent — older persisted
    // transcripts (and peers on a prior build) predate these keys, and a synthesized decoder would
    // reject them for missing non-optional fields. Encode stays synthesized.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try c.decode(Outcome.self, forKey: .outcome)
        finalText = try c.decodeIfPresent(String.self, forKey: .finalText)
        totalUsage = try c.decodeIfPresent(Usage.self, forKey: .totalUsage)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        waitingOnBackground = try c.decodeIfPresent(Bool.self, forKey: .waitingOnBackground) ?? false
        waitingOnLock = try c.decodeIfPresent(Bool.self, forKey: .waitingOnLock) ?? false
        interruptionReason = try c.decodeIfPresent(
            InterruptionReason.self, forKey: .interruptionReason)
    }
}

/// Structured file-lock lifecycle detail carried on a lock `NoteEvent` (LOCKING §4): which
/// moment it records and the repo-relative paths it concerns. Lets the transcript projection
/// **fold the event onto the edit's tool card** it brackets (by path overlap) so the lock reads
/// as part of that edit — rather than as a free-floating row that, because the card is anchored
/// at the tool-use *start* (before the lock is acquired at the permission gate), always sorts
/// *after* the call. `nil` on non-lock notes and on the re-ground / update-conflict notes, which
/// carry no structured paths.
public struct NoteLock: Sendable, Codable, Equatable {
    public enum State: String, Sendable, Codable {
        /// Queued — blocked waiting for these paths, which another session holds.
        case waiting
        /// Newly granted — the session now holds these paths and may edit.
        case acquired
        /// Released these paths.
        case released
    }
    public let state: State
    /// Repo-relative, normalized, sorted paths this lock moment concerns.
    public let paths: [String]
    public init(state: State, paths: [String]) {
        self.state = state
        self.paths = paths
    }
}

/// Payload for a "this command looks hung" alert note (and its later resolution). The harness
/// raises one when a running platform command goes silent with near-zero CPU (see `ProcessStallMonitor`);
/// `resolution == nil` is the live alert (the transcript renders it with a Kill button), and a
/// non-nil `resolution` ("killed" / "dismissed" / "exited" / "resumed") is the follow-up marker that
/// closes it out. `id` correlates the two so the UI can retire the alert's button once resolved.
public struct ProcessStallNote: Sendable, Codable, Equatable {
    /// Stable id shared by the alert note and its resolution note.
    public let id: String
    /// Short human label for the command (e.g. `swift test`).
    public let label: String
    /// How many processes the kill would reap (the command + its descendants), for the alert copy.
    public let pidCount: Int
    /// Seconds of silence observed when the alert fired.
    public let idleSeconds: Int
    /// User-facing execution location (`"Host"`, `"Linux container"`). Nil decodes legacy host
    /// alerts and keeps old transcript exports wire-compatible.
    public let location: String?
    /// `nil` for the live alert; otherwise how it ended.
    public let resolution: String?

    public init(
        id: String, label: String, pidCount: Int, idleSeconds: Int,
        location: String? = nil, resolution: String? = nil
    ) {
        self.id = id
        self.label = label
        self.pidCount = pidCount
        self.idleSeconds = idleSeconds
        self.location = location
        self.resolution = resolution
    }
}

/// Ties an in-progress *activity line* ("Suspending the macOS VM…") to its outcome, so the
/// transcript can switch it to past tense once the activity is over instead of leaving a present-
/// progressive line in the record forever.
///
/// An activity is two notes sharing `id`: a `.started` note — the live line, which also declares
/// `settledText`, its past-tense form — and, when the work ends, a `.finished` note carrying the
/// actual outcome ("Suspended the macOS VM.", or "Couldn't suspend the macOS VM."). The display
/// projections rewrite the started row in place with the finished note and drop the finished row.
/// If no `.finished` note ever arrives (the process died, a code path forgot it), the next turn
/// boundary (`turnCompleted`, `runFinished`, or the user's next message) settles the row to its
/// `settledText` — so a started line can never stay present-tense past the turn that began it.
///
/// A client predating this field shows both notes as plain lines (the live one, then the outcome),
/// which still ends the activity in past tense.
public struct NoteActivity: Sendable, Codable, Equatable {
    public enum Phase: String, Sendable, Codable {
        case started
        case finished
    }

    /// Shared by an activity's `.started` and `.finished` notes.
    public let id: String
    public let phase: Phase
    /// The past-tense line a `.started` note settles to when no `.finished` note supersedes it.
    /// `nil` on `.finished` notes, whose own text is the outcome.
    public let settledText: String?

    public init(id: String, phase: Phase, settledText: String? = nil) {
        self.id = id
        self.phase = phase
        self.settledText = settledText
    }

    /// The coalescing key the incremental projectors chain an activity's notes by, namespaced so
    /// it can never collide with a message or tool-call id.
    public var ref: String { Self.refPrefix + id }
    public static let refPrefix = "activity-"
}

public struct NoteEvent: Sendable, Codable, Equatable {
    /// The log line to show in the transcript.
    public let text: String
    /// Optional SF Symbol for the row's leading glyph (defaults to a git-branch icon).
    public let icon: String?
    /// Whether this note records a *successful* autoship merge — as opposed to an
    /// in-progress, conflict, or failure note (which all share `autoshipPrefix`).
    /// Only a success lights the sidebar's shipped-package marker, which must track
    /// the most recent autoship's *outcome*, not merely that autoship ran. `false`
    /// for every non-autoship note.
    public let autoshipShipped: Bool
    /// Whether this note records a file-lock lifecycle moment (waiting/acquired/released).
    /// Lets the transcript hide the whole class when the "Show lock events" setting is off,
    /// without coupling the view to the notes' exact wording or glyphs. `false` for every
    /// non-lock note.
    public let lockEvent: Bool
    /// Structured lock detail when this is a lock note, so the transcript can fold it onto the
    /// edit's tool card instead of leaving it as a standalone row. `nil` for non-lock notes and
    /// for the re-ground / update-conflict notes (which set `lockEvent` but carry no paths).
    public let lock: NoteLock?
    /// The edit tool call this note is *about*, when known — the id of the Edit/Write whose lock
    /// this note records, or of the file change that drove an nvrsion land. Lets the transcript
    /// route a subagent-caused lock/nvrsion note into that subagent's card, reusing the same
    /// tool-call→parent map the projection already uses to nest a subagent's own edits, instead of
    /// leaking the note into the main transcript. `nil` for a note not tied to one edit — a
    /// turn-end lock *release* (session-level, fired after the subagent returned) or a
    /// user-triggered git note.
    public let toolCallID: String?
    /// Whether this note records a *VM just opened* for the session — the one-time line the backend
    /// drops when a `mac_vm_exec` / `linux_vm_exec` (or a computer-use / operator call) boots a fresh
    /// guest. Lets the transcript render it with an "Open VM Monitor" button (which surfaces the
    /// monitor panel for the chat) instead of a plain log line. `false` for every other note.
    public let vmMonitor: Bool
    /// Whether this note *is* the pretty inline narration of a tool call — the friendly line the
    /// backend drops for a `mac_vm_control` / `linux_vm_control` op ("Shutting down the macOS VM…").
    /// Its own generic tool card would just repeat the call, so the display projection drops that
    /// card and keeps this line (see `TranscriptProjection.dropNarratedToolCards`). `false` for
    /// every note that isn't standing in for a tool card.
    public let narratesTool: Bool
    /// Set when this note is a "command looks hung" alert (or its resolution) — the transcript
    /// renders it as a distinct alert row with a Kill button while `resolution == nil`, instead of a
    /// plain log line. `nil` for every other note.
    public let processStall: ProcessStallNote?
    /// Set when this note is one end of an in-progress activity line (see ``NoteActivity``):
    /// the transcript rewrites a `.started` line to past tense once it finishes or its turn ends.
    /// `nil` for a plain log line.
    public let activity: NoteActivity?

    public init(
        text: String, icon: String? = nil, autoshipShipped: Bool = false,
        lockEvent: Bool = false, lock: NoteLock? = nil, toolCallID: String? = nil,
        vmMonitor: Bool = false, narratesTool: Bool = false, processStall: ProcessStallNote? = nil,
        activity: NoteActivity? = nil
    ) {
        self.text = text
        self.icon = icon
        self.autoshipShipped = autoshipShipped
        self.lockEvent = lockEvent
        self.lock = lock
        self.toolCallID = toolCallID
        self.vmMonitor = vmMonitor
        self.narratesTool = narratesTool
        self.processStall = processStall
        self.activity = activity
    }

    private enum CodingKeys: String, CodingKey {
        case text, icon, autoshipShipped, lockEvent, lock, toolCallID, vmMonitor, narratesTool
        case processStall, activity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try c.decode(String.self, forKey: .text)
        self.icon = try c.decodeIfPresent(String.self, forKey: .icon)
        // Tolerate notes persisted before this field existed: they predate the
        // success marker and default to "not a successful ship".
        self.autoshipShipped = try c.decodeIfPresent(Bool.self, forKey: .autoshipShipped) ?? false
        // Likewise tolerate notes predating the lock-event flag (default "not a lock note").
        self.lockEvent = try c.decodeIfPresent(Bool.self, forKey: .lockEvent) ?? false
        // Older lock notes have no structured detail; they render as plain standalone rows.
        self.lock = try c.decodeIfPresent(NoteLock.self, forKey: .lock)
        // Notes predating owner-tagging default to untagged (route to the main transcript).
        self.toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        // Notes predating the VM-monitor marker default to "not a VM-opened note".
        self.vmMonitor = try c.decodeIfPresent(Bool.self, forKey: .vmMonitor) ?? false
        // Notes predating the tool-narration marker default to "not a tool narration".
        self.narratesTool = try c.decodeIfPresent(Bool.self, forKey: .narratesTool) ?? false
        // Notes predating the stall-alert payload default to "not a stall alert".
        self.processStall = try c.decodeIfPresent(ProcessStallNote.self, forKey: .processStall)
        // Notes predating activity lines are plain log lines.
        self.activity = try c.decodeIfPresent(NoteActivity.self, forKey: .activity)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(icon, forKey: .icon)
        // Keep transcript lines lean — only emit each flag when it's actually set.
        if autoshipShipped { try c.encode(autoshipShipped, forKey: .autoshipShipped) }
        if lockEvent { try c.encode(lockEvent, forKey: .lockEvent) }
        try c.encodeIfPresent(lock, forKey: .lock)
        try c.encodeIfPresent(toolCallID, forKey: .toolCallID)
        if vmMonitor { try c.encode(vmMonitor, forKey: .vmMonitor) }
        if narratesTool { try c.encode(narratesTool, forKey: .narratesTool) }
        try c.encodeIfPresent(processStall, forKey: .processStall)
        try c.encodeIfPresent(activity, forKey: .activity)
    }

    /// The `.started` end of an activity line: `text` is the live, present-progressive line and
    /// `settledText` the past-tense line it becomes when no `.finished` note supersedes it.
    public static func activityStarted(
        id: String, text: String, settledText: String, icon: String? = nil,
        lockEvent: Bool = false, lock: NoteLock? = nil, toolCallID: String? = nil,
        narratesTool: Bool = false
    ) -> NoteEvent {
        NoteEvent(
            text: text, icon: icon, lockEvent: lockEvent, lock: lock, toolCallID: toolCallID,
            narratesTool: narratesTool,
            activity: NoteActivity(id: id, phase: .started, settledText: settledText))
    }

    /// The `.finished` end of activity `id`: `text` is the outcome the started row is rewritten to.
    public static func activityFinished(
        id: String, text: String, icon: String? = nil, autoshipShipped: Bool = false
    ) -> NoteEvent {
        NoteEvent(
            text: text, icon: icon, autoshipShipped: autoshipShipped,
            activity: NoteActivity(id: id, phase: .finished))
    }

    /// How a `.started` activity row reads once it's over: the `finished` note's outcome when one
    /// arrived, otherwise this note's declared `settledText`. Keeps the row's own placement-bearing
    /// fields (`narratesTool`, lock detail, tool tag) so the projections' later passes — dropping a
    /// narrated card, folding a lock line — treat the settled row exactly as they did the live one;
    /// takes the outcome's own presentation (icon, ship marker, VM Monitor button).
    /// Identity on a note that isn't a started activity.
    public func settled(by finished: NoteEvent? = nil) -> NoteEvent {
        guard let activity, activity.phase == .started else { return self }
        let settledActivity = NoteActivity(id: activity.id, phase: .finished)
        if let finished {
            return NoteEvent(
                text: finished.text, icon: finished.icon ?? icon,
                autoshipShipped: finished.autoshipShipped, lockEvent: lockEvent, lock: lock,
                toolCallID: toolCallID, vmMonitor: vmMonitor || finished.vmMonitor,
                narratesTool: narratesTool, processStall: processStall, activity: settledActivity)
        }
        return NoteEvent(
            text: activity.settledText ?? text, icon: icon, autoshipShipped: autoshipShipped,
            lockEvent: lockEvent, lock: lock, toolCallID: toolCallID, vmMonitor: vmMonitor,
            narratesTool: narratesTool, processStall: processStall, activity: settledActivity)
    }

    /// Prefix shared by every autoship transcript note (merging/merged/conflict/failed).
    /// Lets the event pipeline recognize when autoship was the most recent thing to
    /// happen in a session without coupling to each outcome's exact wording.
    public static let autoshipPrefix = "Autoship:"

    /// Whether this note records autoship activity of any outcome. Use
    /// `autoshipShipped` to single out a *successful* merge.
    public var isAutoship: Bool { text.hasPrefix(Self.autoshipPrefix) }

    /// Prefix shared by every nvrsion transcript note (landed / pre-land-rejected /
    /// could-not-land). The nvrsion-mode analog of `autoshipPrefix`: where autoship logs
    /// commit/merge lines into a worktree session's chat, nvrsion logs its per-edit
    /// trunk lands here, so the pipeline/UI can recognize them as a class without coupling
    /// to each line's exact wording.
    public static let nvrsionPrefix = "nvrsion:"

    /// Whether this note records nvrsion trunk activity of any outcome.
    public var isNvrsion: Bool { text.hasPrefix(Self.nvrsionPrefix) }
}

public struct AgentError: Sendable, Codable, Equatable {
    /// e.g. api_retry (true) vs fatal (false).
    public let recoverable: Bool
    public let message: String
    public let native: JSONValue?

    public init(recoverable: Bool, message: String, native: JSONValue? = nil) {
        self.recoverable = recoverable
        self.message = message
        self.native = native
    }
}

public struct Raw: Sendable, Codable, Equatable {
    public let native: JSONValue

    public init(native: JSONValue) { self.native = native }
}

/// A tool-call step began (A4). `stepIndex` is 0-based within the turn and counts the steps this
/// adapter observed; the same index rides the matching `StepCompleted`.
public struct StepStarted: Sendable, Codable, Equatable {
    public let stepIndex: Int
    public let toolCallID: String?
    public let toolName: String?

    public init(stepIndex: Int, toolCallID: String?, toolName: String?) {
        self.stepIndex = stepIndex
        self.toolCallID = toolCallID
        self.toolName = toolName
    }
}

/// A tool-call step whose result is durable in the native transcript (A4).
public struct StepCompleted: Sendable, Codable, Equatable {
    public let stepIndex: Int
    public let toolCallID: String?
    public let toolName: String?
    /// Where the native transcript stood when the adapter knew the result was on disk.
    public let durability: StepDurabilityMarker

    public init(
        stepIndex: Int, toolCallID: String?, toolName: String?, durability: StepDurabilityMarker
    ) {
        self.stepIndex = stepIndex
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.durability = durability
    }
}

/// The durability evidence on a `StepCompleted`: which native transcript, and how far into it the
/// step's result is known to be persisted.
public struct StepDurabilityMarker: Sendable, Codable, Equatable {
    public enum Source: String, Sendable, Codable {
        /// Claude Code's session JSONL. Results 1..N are on disk once the `PreToolUse` hook for
        /// call N+1 fires, or once the turn's `result` arrives (F4: never at `PostToolUse`).
        case claudeJSONL
        /// Codex's rollout JSONL: the call's `function_call_output` line has landed (F4:
        /// `item/completed` precedes it and is only a hint).
        case codexRollout
    }
    public let source: Source
    /// The native file's byte length when the boundary was observed (the file is valid up to here).
    /// Nil when the adapter could not read the file (e.g. it lives only inside a container).
    public let byteOffset: UInt64?

    public init(source: Source, byteOffset: UInt64?) {
        self.source = source
        self.byteOffset = byteOffset
    }
}

extension AgentEvent {
    /// Disk decoders only (`TranscriptLineDecoder`): set to a `@Sendable (String) -> Void`, it
    /// makes an unknown kind tag decode as `raw` (the callback receives the tag) instead of
    /// throwing. Wire decoders never set it, so a peer still refuses kinds it cannot understand.
    public static let tolerateUnknownKindsKey = CodingUserInfoKey(
        rawValue: "com.nucleic.agentEvent.tolerateUnknownKinds")!
}

// MARK: - Kind Codable
// Wire shape: {"type":"assistantText", ...payload fields merged at the same level}.
// Payload key sets are disjoint from "type", so encoding the payload into the same
// encoder flattens cleanly and keeps transcript lines readable.

extension AgentEvent.Kind: Codable {
    private enum TypeKey: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: TypeKey.self)
        let tag = try container.decode(String.self, forKey: .type)
        switch tag {
        case "sessionStarted": self = .sessionStarted(try SessionStarted(from: decoder))
        case "userText": self = .userText(try TextChunk(from: decoder))
        case "assistantText": self = .assistantText(try TextChunk(from: decoder))
        case "thinking": self = .thinking(try TextChunk(from: decoder))
        case "toolCallStarted": self = .toolCallStarted(try ToolCall(from: decoder))
        case "toolCallInputDelta": self = .toolCallInputDelta(try ToolInputDelta(from: decoder))
        case "toolCallCompleted": self = .toolCallCompleted(try ToolCall(from: decoder))
        case "toolResult": self = .toolResult(try ToolResult(from: decoder))
        case "fileChange": self = .fileChange(try FileChange(from: decoder))
        case "approvalRequested": self = .approvalRequested(try ApprovalRequest(from: decoder))
        case "approvalResolved": self = .approvalResolved(try ApprovalResolved(from: decoder))
        case "usage": self = .usage(try Usage(from: decoder))
        case "rateLimit": self = .rateLimit(try RateLimit(from: decoder))
        case "codexUsage": self = .codexUsage(try CodexUsage(from: decoder))
        case "turnCompleted": self = .turnCompleted(try TurnCompleted(from: decoder))
        case "runFinished": self = .runFinished(try RunFinished(from: decoder))
        case "error": self = .error(try AgentError(from: decoder))
        case "note": self = .note(try NoteEvent(from: decoder))
        case "raw": self = .raw(try Raw(from: decoder))
        case "stepStarted": self = .stepStarted(try StepStarted(from: decoder))
        case "stepCompleted": self = .stepCompleted(try StepCompleted(from: decoder))
        default:
            // Strict on purpose, and the reason new kinds are capability-gated: a build that
            // predates a tag throws here, which fails the *whole* batch (`EventBatch`, a snapshot's
            // `recentEvents`, a `TranscriptChunk`) it rides in. So a kind added after the fleet
            // shipped (`stepStarted`/`stepCompleted`, A4) reaches only peers that advertised it;
            // the host downconverts it to `raw` for the rest (`ConnectionHandler`).
            // A transcript on disk is the exception: step kinds are written there ungated, so a
            // disk decoder opts in to keeping the line as `raw` rather than losing the history.
            if let unknownKind = decoder.userInfo[AgentEvent.tolerateUnknownKindsKey]
                as? @Sendable (String) -> Void
            {
                unknownKind(tag)
                self = .raw(Raw(native: try JSONValue(from: decoder)))
                return
            }
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "Unknown event kind \(tag)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        try container.encode(tag, forKey: .type)
        switch self {
        case .sessionStarted(let p): try p.encode(to: encoder)
        case .userText(let p): try p.encode(to: encoder)
        case .assistantText(let p): try p.encode(to: encoder)
        case .thinking(let p): try p.encode(to: encoder)
        case .toolCallStarted(let p): try p.encode(to: encoder)
        case .toolCallInputDelta(let p): try p.encode(to: encoder)
        case .toolCallCompleted(let p): try p.encode(to: encoder)
        case .toolResult(let p): try p.encode(to: encoder)
        case .fileChange(let p): try p.encode(to: encoder)
        case .approvalRequested(let p): try p.encode(to: encoder)
        case .approvalResolved(let p): try p.encode(to: encoder)
        case .usage(let p): try p.encode(to: encoder)
        case .rateLimit(let p): try p.encode(to: encoder)
        case .codexUsage(let p): try p.encode(to: encoder)
        case .turnCompleted(let p): try p.encode(to: encoder)
        case .runFinished(let p): try p.encode(to: encoder)
        case .error(let p): try p.encode(to: encoder)
        case .note(let p): try p.encode(to: encoder)
        case .raw(let p): try p.encode(to: encoder)
        case .stepStarted(let p): try p.encode(to: encoder)
        case .stepCompleted(let p): try p.encode(to: encoder)
        }
    }
}
