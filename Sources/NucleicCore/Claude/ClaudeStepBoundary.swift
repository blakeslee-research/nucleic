import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Claude Code's durable step boundary (platform plan A4; hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §4.2; evidence in docs/spikes/F4_CLAUDE_RESUME.md).
///
/// **The boundary is `PreToolUse`, not `PostToolUse`.** The CLI writes a tool's result into the
/// session JSONL only after every `PostToolUse` hook has returned, so nothing observable at
/// `PostToolUse` time is durable. When the `PreToolUse` hook for call N+1 fires, results 1..N are
/// on disk; when the turn's `result` line arrives, all of them are. So:
///
/// - `stepStarted(N)` fires when the hook for call N fires (and the call is allowed to proceed);
/// - `stepCompleted(N)` fires when the hook for call N+1 fires, or at the turn's `result`;
/// - a pause answers the next hook with `permissionDecision: "defer"`. The CLI then writes a
///   `hook_deferred_tool` marker, ends the turn with `terminal_reason: "tool_deferred"` plus the
///   pending `deferred_tool_use`, and `claude -p --resume <id>` (no prompt) runs that call and
///   continues the same turn (A5).
///
/// The hook is an **http** hook posting to the run's own control server (`hookPath`), so it needs
/// no script in the container and no extra process per call. Its answer is either `{}` (proceed:
/// no decision, so `--permission-prompt-tool` still gates the call exactly as before; answering
/// `allow` here would *bypass* that gate) or `defer`.
///
/// **CLI-version coupled.** `defer`, the `tool_deferred` result fields and the marker are
/// undocumented-in-detail CLI behavior; http hooks are a newer hook type. Verified against
/// `verifiedCLIVersion` only (the F4 spike). That is why the whole mechanism sits behind
/// `ClaudeCodeBackend.Configuration.stepBoundaries` (default off) until B2's real-CLI end-to-end.
///
/// Known limits (F4): `defer` exists only at tool-call boundaries (sudden death is not covered);
/// with parallel tool calls only the last deferred call survives the resume; subagent tool calls
/// fire the same hook and are counted as steps of the parent turn.
enum ClaudeStepBoundary {
    /// The control-server route the http hook posts to.
    static let hookPath = "/claude-pre-tool-use"
    /// The Claude Code build the F4 spike verified `defer` and the deferred-result shape against.
    static let verifiedCLIVersion = "2.1.293"
    /// Seconds the CLI waits on the hook. The route answers immediately, so this only bounds a
    /// wedged control server; a timed-out http hook is a non-blocking error and the call proceeds.
    static let hookTimeoutSeconds = 30
    /// The `stop_reason` / `terminal_reason` of a turn that ended on a `defer` answer.
    static let deferredTerminalReason = "tool_deferred"

    typealias HookHandler = @Sendable (HookCall) async -> HookAnswer

    /// The fields of a `PreToolUse` hook input this adapter reads.
    struct HookCall: Sendable, Equatable {
        let toolUseID: String
        let toolName: String
        let input: JSONValue
        let backendSessionID: String?
        /// Absolute path of the session JSONL on the CLI's filesystem.
        let transcriptPath: String?

        init(
            toolUseID: String, toolName: String, input: JSONValue,
            backendSessionID: String?, transcriptPath: String?
        ) {
            self.toolUseID = toolUseID
            self.toolName = toolName
            self.input = input
            self.backendSessionID = backendSessionID
            self.transcriptPath = transcriptPath
        }

        /// Parse the CLI's hook input. Nil for anything that is not a `PreToolUse` call with a
        /// tool id and name, which the route answers with "proceed".
        init?(hookInput: JSONValue) {
            if let event = hookInput["hook_event_name"]?.stringValue, event != "PreToolUse" {
                return nil
            }
            guard let id = hookInput["tool_use_id"]?.stringValue,
                let name = hookInput["tool_name"]?.stringValue
            else { return nil }
            self.init(
                toolUseID: id, toolName: name, input: hookInput["tool_input"] ?? .object([:]),
                backendSessionID: hookInput["session_id"]?.stringValue,
                transcriptPath: hookInput["transcript_path"]?.stringValue)
        }
    }

    /// The hook's answer.
    enum HookAnswer: Sendable, Equatable {
        /// No decision: the call continues to the normal permission flow.
        case proceed
        /// Park the run in front of this call (the CLI's headless `defer`).
        case deferCall
        /// A5: the re-fired hook of a resumed call, with its absolute paths rewritten to the
        /// destination worktree (F4: `updatedInput` landed the write in the new cwd). `allow`
        /// when the run is auto-approve; otherwise `ask`, so the rewritten call still goes through
        /// `--permission-prompt-tool` instead of being approved by the rewrite itself.
        case updateInput(JSONValue, autoApprove: Bool)

        func wireJSON() -> String {
            switch self {
            case .proceed:
                return JSONValue.object([:]).canonicalString()
            case .updateInput(let input, let autoApprove):
                return JSONValue.object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PreToolUse"),
                        "permissionDecision": .string(autoApprove ? "allow" : "ask"),
                        "updatedInput": input,
                    ])
                ]).canonicalString()
            case .deferCall:
                return JSONValue.object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PreToolUse"),
                        "permissionDecision": .string("defer"),
                        "permissionDecisionReason": .string(
                            "Nucleic paused this session at a step boundary to move it."),
                    ])
                ]).canonicalString()
            }
        }
    }

    // MARK: - Settings

    /// The `--settings` hooks block that installs the http hook for every tool.
    static func hookSettings(baseURL: String, token: String) -> JSONValue {
        .object([
            "hooks": .object([
                "PreToolUse": .array([
                    .object([
                        "matcher": .string("*"),
                        "hooks": .array([
                            .object([
                                "type": .string("http"),
                                "url": .string(baseURL + hookPath),
                                "headers": .object([
                                    "Authorization": .string("Bearer \(token)")
                                ]),
                                "timeout": .number(Double(hookTimeoutSeconds)),
                            ])
                        ]),
                    ])
                ])
            ])
        ])
    }

    /// `base` (the configured `--settings`, inline JSON or a file path, or nil) with the hook
    /// block merged in: an existing `hooks.PreToolUse` list is kept and ours appended. A base that
    /// cannot be read as a JSON object is ignored rather than passed alongside, because the CLI
    /// takes one `--settings`.
    static func mergedSettings(base: String?, hookSettings: JSONValue) -> JSONValue {
        var document: [String: JSONValue] = [:]
        if let base, !base.isEmpty {
            let text: String? =
                base.trimmingCharacters(in: .whitespaces).hasPrefix("{")
                ? base : (try? String(contentsOfFile: base, encoding: .utf8))
            if let text, case .object(let object)? = try? JSONValue(parsing: text) {
                document = object
            }
        }
        var hooks = document["hooks"]?.objectValue ?? [:]
        let existing = hooks["PreToolUse"]?.arrayValue ?? []
        let ours = hookSettings["hooks"]?["PreToolUse"]?.arrayValue ?? []
        hooks["PreToolUse"] = .array(existing + ours)
        document["hooks"] = .object(hooks)
        return .object(document)
    }

    // MARK: - Result line

    /// The pending call of a turn that ended on a `defer`, read from the CLI's `result` line
    /// (`terminal_reason`/`stop_reason == "tool_deferred"` plus `deferred_tool_use`). Nil for
    /// every other line.
    static func deferredToolUse(inResultLine line: String) -> AgentStepCheckpoint.PendingToolCall? {
        guard line.contains(deferredTerminalReason),
            let root = try? JSONValue(parsing: line), root["type"]?.stringValue == "result",
            root["terminal_reason"]?.stringValue == deferredTerminalReason
                || root["stop_reason"]?.stringValue == deferredTerminalReason,
            let pending = root["deferred_tool_use"],
            let id = pending["id"]?.stringValue, let name = pending["name"]?.stringValue
        else { return nil }
        return .init(toolCallID: id, toolName: name, input: pending["input"] ?? .object([:]))
    }

    /// Whether `line` is the CLI's turn-ending `result` line.
    static func isResultLine(_ line: String) -> Bool {
        guard line.contains("\"result\"") else { return false }
        return (try? JSONValue(parsing: line))?["type"]?.stringValue == "result"
    }

    // MARK: - Transcript position

    /// `projects/<hash>/<id>.jsonl`: the part of the JSONL path under the CLI's config home, which
    /// is what differs between hosts. Nil when the path does not have that shape.
    static func relativeTranscriptPath(_ absolute: String?) -> String? {
        guard let absolute, let range = absolute.range(of: "/projects/", options: .backwards)
        else { return nil }
        return "projects/" + absolute[range.upperBound...]
    }

    /// The size and SHA-256 of a native transcript as this process sees it. Nil when the file is
    /// not readable here (a container-only path).
    static func filePosition(_ path: String?) -> (length: UInt64, sha256: String)? {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (UInt64(data.count), digest)
    }

    static func fileLength(_ path: String?) -> UInt64? {
        guard let path,
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size]
                as? NSNumber
        else { return nil }
        return size.uint64Value
    }

    // MARK: - Resume (A5)

    /// What `resume(at:spec:)` needs to continue a deferred turn, derived and validated from the
    /// checkpoint (F4_CLAUDE_RESUME):
    ///
    /// - the CLI is launched as `claude -p --resume <backendSessionID>` with **no prompt** (stdin
    ///   is closed with nothing written), plus the same permission flags, `--allowedTools` and
    ///   `--settings` hook a fresh run gets (none of them persist across `--resume`);
    /// - the CLI re-fires `PreToolUse` for the deferred `tool_use` id and runs that call without a
    ///   model round trip first; the marker is consumed, so a second resume of the same
    ///   checkpoint fails ("No deferred tool marker found") instead of executing twice;
    /// - absolute paths in the replayed input name the source worktree, so the re-fired hook
    ///   answers with `updatedInput` when the destination worktree differs.
    struct ResumePlan: Sendable, Equatable {
        let backendSessionID: String
        let pending: AgentStepCheckpoint.PendingToolCall
        /// Steps already durable in the turn; the pending call is step `stepIndex`.
        let stepIndex: Int
        let sourceWorktree: String
        let destinationWorktree: String
        let autoApprove: Bool

        /// The launch arguments this adds: `--resume <id>` and nothing else (no `--fork-session`,
        /// no prompt).
        var arguments: [String] { ["--resume", backendSessionID] }

        func matches(_ call: HookCall) -> Bool { call.toolUseID == pending.toolCallID }

        /// The answer to the re-fired hook of the pending call. Nil means "no decision" (the
        /// normal permission flow decides, exactly as for any other call). A path rewrite is the
        /// only reason to answer anything else: an unconditional `allow` would approve a call the
        /// user never saw approved, because the `defer` fired before the permission gate.
        func hookAnswer(for call: HookCall) -> HookAnswer? {
            guard matches(call), sourceWorktree != destinationWorktree else { return nil }
            let rewritten = ClaudeStepBoundary.rewritePaths(
                in: call.input, from: sourceWorktree, to: destinationWorktree)
            guard rewritten != call.input else { return nil }
            return .updateInput(rewritten, autoApprove: autoApprove)
        }
    }

    /// Validate `checkpoint` against `spec` and derive the plan. `transcriptPath` is where the
    /// session JSONL lives on this host, when known; if it is readable, the deferred marker is
    /// checked there so a missing or already-consumed marker is a typed error before any process
    /// is spawned (the CLI would only say "No deferred tool marker found" and exit 1).
    static func resumePlan(
        checkpoint: AgentStepCheckpoint, spec: ResumeSpec, transcriptPath: String?
    ) throws -> ResumePlan {
        guard checkpoint.backend == .claudeCode else {
            throw StepResumeError.wrongBackend(checkpoint.backend)
        }
        guard case .claudeDeferMarker(let toolUseID) = checkpoint.native.boundary else {
            throw StepResumeError.wrongBoundary
        }
        guard let pending = checkpoint.pendingToolCall, pending.toolCallID == toolUseID else {
            throw StepResumeError.missingPendingCall(toolUseID)
        }
        guard spec.backendSessionID == checkpoint.native.backendSessionID else {
            throw StepResumeError.sessionMismatch(
                checkpoint: checkpoint.native.backendSessionID, spec: spec.backendSessionID)
        }
        guard spec.prompt == nil || spec.prompt?.parts.isEmpty == true else {
            throw StepResumeError.promptNotAllowed
        }
        guard !spec.fork else { throw StepResumeError.forkNotAllowed }
        if let transcriptPath, FileManager.default.isReadableFile(atPath: transcriptPath),
            !hasDeferMarker(transcriptPath: transcriptPath, toolUseID: toolUseID)
        {
            throw StepResumeError.markerMissing(toolUseID: toolUseID, transcript: transcriptPath)
        }
        return ResumePlan(
            backendSessionID: checkpoint.native.backendSessionID, pending: pending,
            stepIndex: checkpoint.stepIndex, sourceWorktree: checkpoint.worktree.path,
            destinationWorktree: spec.worktree, autoApprove: spec.autoApprove)
    }

    /// Where the checkpoint's transcript is on this host: `<config home>/<relativePath>`. The
    /// config home is `CLAUDE_CONFIG_DIR` (the container's env, else this process's for a host
    /// run), else `~/.claude`. Nil when the checkpoint has no relative path, or the run is
    /// containerized with no config home it names (the file is not visible from here).
    static func localTranscriptPath(
        checkpoint: AgentStepCheckpoint, spec: ResumeSpec,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let relative = checkpoint.native.relativePath else { return nil }
        let home: String
        if let named = spec.container?.env["CLAUDE_CONFIG_DIR"], !named.isEmpty {
            home = named
        } else if spec.container == nil {
            if let named = environment["CLAUDE_CONFIG_DIR"], !named.isEmpty {
                home = named
            } else {
                home = NSHomeDirectory() + "/.claude"
            }
        } else if let containerHome = spec.container?.env["HOME"], !containerHome.isEmpty {
            home = containerHome + "/.claude"
        } else {
            return nil
        }
        return home + "/" + relative
    }

    /// Whether the transcript still holds a live `hook_deferred_tool` marker for `toolUseID`: the
    /// last marker in the file names it, and nothing after it is that call's result (a result
    /// after the marker means the call already ran, the "stale marker" case F4 recorded).
    static func hasDeferMarker(transcriptPath: String, toolUseID: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: transcriptPath) else { return false }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard let markerIndex = lines.lastIndex(where: { $0.contains("hook_deferred_tool") }),
            let marker = try? JSONValue(parsing: String(lines[markerIndex])),
            marker["attachment"]?["type"]?.stringValue == "hook_deferred_tool",
            marker["attachment"]?["toolUseID"]?.stringValue == toolUseID
        else { return false }
        let resultMark = "\"tool_use_id\":\"\(toolUseID)\""
        return !lines[(markerIndex + 1)...].contains { $0.contains(resultMark) }
    }

    /// `value` with every string that is `from`, or a path under it, moved to `to`. Whole-path
    /// matching only (`/w` does not match `/work2`), and free text such as a Bash command is left
    /// alone: only a string that *is* an absolute path under the source worktree is rewritten.
    static func rewritePaths(in value: JSONValue, from: String, to: String) -> JSONValue {
        guard !from.isEmpty, from != to else { return value }
        let root = from.hasSuffix("/") ? String(from.dropLast()) : from
        let base = to.hasSuffix("/") ? String(to.dropLast()) : to
        switch value {
        case .string(let text):
            if text == root { return .string(base) }
            if text.hasPrefix(root + "/") { return .string(base + text.dropFirst(root.count)) }
            return value
        case .array(let items):
            return .array(items.map { rewritePaths(in: $0, from: from, to: to) })
        case .object(let object):
            return .object(object.mapValues { rewritePaths(in: $0, from: from, to: to) })
        default:
            return value
        }
    }

    /// The CLI's stderr when a no-prompt resume finds no live marker. It does not distinguish
    /// "no marker" from "no such session" (F4 surprise 3).
    static func isMarkerMissingMessage(_ text: String) -> Bool {
        text.contains("No deferred tool marker found")
    }

    /// A stream that fails with `error` and yields nothing (a refused resume).
    static func failedStream(_ error: Error) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    // MARK: - Tracker

    /// The per-run step state machine. Pure: it maps hook calls and the turn's end to step events
    /// and hook answers; the backend feeds it and emits what it returns.
    struct Tracker: Sendable {
        private(set) var completedSteps = 0
        private var nextIndex = 0
        private var open: (index: Int, toolUseID: String, toolName: String)?
        /// Set by `pauseAtNextStep()`; the next hook answers `defer`.
        var pauseArmed = false
        /// The call the run was parked in front of, once a hook answered `defer`.
        private(set) var deferred: AgentStepCheckpoint.PendingToolCall?
        private(set) var backendSessionID: String?
        private(set) var transcriptPath: String?

        init() {}

        /// A resumed turn (A5): `completedSteps` calls are already durable, so the next step
        /// (the pending call re-fired by the CLI) continues the numbering.
        init(resumingAfter completedSteps: Int) {
            self.completedSteps = completedSteps
            self.nextIndex = completedSteps
        }

        /// A `PreToolUse` hook fired. `transcriptLength` is the JSONL's size right now, if
        /// readable: everything before this call is durable at that length.
        mutating func preToolUse(_ call: HookCall, transcriptLength: UInt64?)
            -> (events: [AgentEvent.Kind], answer: HookAnswer)
        {
            if let id = call.backendSessionID { backendSessionID = id }
            if let path = call.transcriptPath { transcriptPath = path }
            var events = closeOpenStep(transcriptLength: transcriptLength)
            if pauseArmed {
                pauseArmed = false
                deferred = .init(
                    toolCallID: call.toolUseID, toolName: call.toolName, input: call.input)
                return (events, .deferCall)
            }
            open = (nextIndex, call.toolUseID, call.toolName)
            events.append(.stepStarted(StepStarted(
                stepIndex: nextIndex, toolCallID: call.toolUseID, toolName: call.toolName)))
            nextIndex += 1
            return (events, .proceed)
        }

        /// The turn's `result` line arrived: every result is in the JSONL now.
        mutating func turnEnded(transcriptLength: UInt64?) -> [AgentEvent.Kind] {
            closeOpenStep(transcriptLength: transcriptLength)
        }

        private mutating func closeOpenStep(transcriptLength: UInt64?) -> [AgentEvent.Kind] {
            guard let step = open else { return [] }
            open = nil
            completedSteps += 1
            return [.stepCompleted(StepCompleted(
                stepIndex: step.index, toolCallID: step.toolUseID, toolName: step.toolName,
                durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: transcriptLength)))]
        }

        /// The checkpoint for a run parked on a `defer`. Nil until a hook has answered `defer`.
        func checkpoint(
            sessionID: SessionID, fallbackBackendSessionID: String?, run: RunSpec, createdAt: Date
        ) -> AgentStepCheckpoint? {
            guard let deferred,
                let backendSessionID = backendSessionID ?? fallbackBackendSessionID
            else { return nil }
            let position = ClaudeStepBoundary.filePosition(transcriptPath)
            return AgentStepCheckpoint(
                sessionID: sessionID, backend: .claudeCode,
                turn: .init(turnIndex: nil, nativeTurnID: nil), stepIndex: completedSteps,
                native: .init(
                    backendSessionID: backendSessionID,
                    relativePath: ClaudeStepBoundary.relativeTranscriptPath(transcriptPath),
                    byteLength: position?.length, sha256: position?.sha256,
                    boundary: .claudeDeferMarker(toolUseID: deferred.toolCallID)),
                pendingToolCall: deferred, pendingApprovals: [],
                worktree: .init(
                    path: run.worktree, branch: nil, headCommit: nil, uncommittedDigest: nil),
                resume: .init(
                    model: run.model, effort: run.effort, autoApprove: run.autoApprove,
                    sandbox: nil),
                createdAt: createdAt)
        }
    }
}

/// Why `resume(at:spec:)` refused a checkpoint (A5). Typed so B2 can tell "this checkpoint cannot
/// be resumed here" (fall back to a quiescent move or a prompted resume) from a CLI failure.
/// Shared by the Claude and Codex adapters.
public enum StepResumeError: Error, Equatable, Sendable {
    case wrongBackend(BackendID)
    /// The checkpoint's boundary is the other backend's kind.
    case wrongBoundary
    /// Claude: the checkpoint names a deferred `tool_use` but carries no matching pending call.
    case missingPendingCall(String)
    case sessionMismatch(checkpoint: String, spec: String)
    /// A step resume continues the turn; a new user message would make it a different turn.
    case promptNotAllowed
    /// `--fork-session` mints a new session id, which the deferred marker does not follow.
    case forkNotAllowed
    /// Claude: the transcript here has no live `hook_deferred_tool` marker for the call (never
    /// shipped, truncated, or already resumed once).
    case markerMissing(toolUseID: String, transcript: String)
    /// Codex: the rollout is not at `<CODEX_HOME>/<relativePath>` here.
    case rolloutMissing(path: String)
    /// Codex: the rollout here is shorter than, or differs from, what the checkpoint recorded.
    case rolloutMismatch(path: String)
    /// Codex: the checkpoint's call output is not in the rollout's first `byteLength` bytes.
    case boundaryMissing(callID: String)
}

extension StepResumeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .wrongBackend(let backend):
            return "Checkpoint is for \(backend.rawValue), not this backend."
        case .wrongBoundary:
            return "Checkpoint's step boundary does not belong to this backend."
        case .missingPendingCall(let id):
            return "Checkpoint defers tool call \(id) but carries no pending call."
        case .sessionMismatch(let checkpoint, let spec):
            return "Resume targets session \(spec) but the checkpoint is for \(checkpoint)."
        case .promptNotAllowed:
            return "A step resume continues the paused turn and takes no new prompt."
        case .forkNotAllowed:
            return "A step resume cannot fork the session."
        case .markerMissing(let id, let transcript):
            return "No deferred-tool marker for \(id) in \(transcript); the session was never "
                + "paused there or was already resumed."
        case .rolloutMissing(let path):
            return "The shipped Codex rollout is not at \(path)."
        case .rolloutMismatch(let path):
            return "The Codex rollout at \(path) does not match the checkpoint."
        case .boundaryMissing(let id):
            return "The checkpoint's call output \(id) is not in the shipped rollout."
        }
    }
}
