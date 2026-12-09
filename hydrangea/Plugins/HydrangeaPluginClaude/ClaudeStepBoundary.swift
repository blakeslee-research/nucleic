import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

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
public enum ClaudeStepBoundary {
    /// The control-server route the http hook posts to.
    public static let hookPath = "/claude-pre-tool-use"
    /// The Claude Code build the F4 spike verified `defer` and the deferred-result shape against.
    public static let verifiedCLIVersion = "2.1.293"
    /// Seconds the CLI waits on the hook. The route answers immediately, so this only bounds a
    /// wedged control server; a timed-out http hook is a non-blocking error and the call proceeds.
    public static let hookTimeoutSeconds = 30
    /// The `stop_reason` / `terminal_reason` of a turn that ended on a `defer` answer.
    public static let deferredTerminalReason = "tool_deferred"

    public typealias HookHandler = @Sendable (HookCall) async -> HookAnswer

    /// The fields of a `PreToolUse` hook input this adapter reads.
    public struct HookCall: Sendable, Equatable {
        public let toolUseID: String
        public let toolName: String
        public let input: JSONValue
        public let backendSessionID: String?
        /// Absolute path of the session JSONL on the CLI's filesystem.
        public let transcriptPath: String?

        public init(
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
        public init?(hookInput: JSONValue) {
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
    public enum HookAnswer: Sendable, Equatable {
        /// No decision: the call continues to the normal permission flow.
        case proceed
        /// Park the run in front of this call (the CLI's headless `defer`).
        case deferCall
        /// A5: the re-fired hook of a resumed call, with its absolute paths rewritten to the
        /// destination worktree (F4: `updatedInput` landed the write in the new cwd). `allow`
        /// when the run is auto-approve; otherwise `ask`, so the rewritten call still goes through
        /// `--permission-prompt-tool` instead of being approved by the rewrite itself.
        case updateInput(JSONValue, autoApprove: Bool)

        /// The hook's JSON answer. `deferReason` is the `permissionDecisionReason` a `defer` carries,
        /// the host's own wording (it names the host to the user), so it is host data.
        public func wireJSON(deferReason: String) -> String {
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
                        "permissionDecisionReason": .string(deferReason),
                    ])
                ]).canonicalString()
            }
        }
    }

    // MARK: - Settings

    /// The `--settings` hooks block that installs the http hook for every tool.
    public static func hookSettings(baseURL: String, token: String) -> JSONValue {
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
    public static func mergedSettings(base: String?, hookSettings: JSONValue) -> JSONValue {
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
    public static func deferredToolUse(inResultLine line: String) -> AgentStepCheckpoint.PendingToolCall? {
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
    public static func isResultLine(_ line: String) -> Bool {
        guard line.contains("\"result\"") else { return false }
        return (try? JSONValue(parsing: line))?["type"]?.stringValue == "result"
    }

    // MARK: - Transcript position

    /// `projects/<hash>/<id>.jsonl`: the part of the JSONL path under the CLI's config home, which
    /// is what differs between hosts. Nil when the path does not have that shape.
    public static func relativeTranscriptPath(_ absolute: String?) -> String? {
        guard let absolute, let range = absolute.range(of: "/projects/", options: .backwards)
        else { return nil }
        return "projects/" + absolute[range.upperBound...]
    }

    /// The size and SHA-256 of a native transcript as this process sees it. Nil when the file is
    /// not readable here (a container-only path).
    public static func filePosition(_ path: String?) -> (length: UInt64, sha256: String)? {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (UInt64(data.count), digest)
    }

    public static func fileLength(_ path: String?) -> UInt64? {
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
    public struct ResumePlan: Sendable, Equatable {
        public let backendSessionID: String
        public let pending: AgentStepCheckpoint.PendingToolCall
        /// Steps already durable in the turn; the pending call is step `stepIndex`.
        public let stepIndex: Int
        public let sourceWorktree: String
        public let destinationWorktree: String
        public let autoApprove: Bool

        /// The launch arguments this adds: `--resume <id>` and nothing else (no `--fork-session`,
        /// no prompt).
        public var arguments: [String] { ["--resume", backendSessionID] }

        public func matches(_ call: HookCall) -> Bool { call.toolUseID == pending.toolCallID }

        /// The answer to the re-fired hook of the pending call. Nil means "no decision" (the
        /// normal permission flow decides, exactly as for any other call). A path rewrite is the
        /// only reason to answer anything else: an unconditional `allow` would approve a call the
        /// user never saw approved, because the `defer` fired before the permission gate.
        public func hookAnswer(for call: HookCall) -> HookAnswer? {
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
    public static func resumePlan(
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
        if let transcriptPath {
            // OPT-0.9 fix round 1 (9-1, 9-2, 9-4): the file is reached through `CheckpointFile` (below the home, no
            // link followed, a regular file, reads bounded), and the path is shown escaped. A file that is not
            // there is skipped, as before; one that is a link, a directory, a FIFO or outside the home is
            // a mismatching file (the resume throws, as an unreadable transcript did before the package).
            let shown = HydrangeaPathBytes.printable(transcriptPath, limit: CheckpointPath.maxBytes * 2)
            switch CheckpointFile.at(
                path: transcriptPath, relativePath: checkpoint.native.relativePath)
            {
            case .absent:
                break
            case .refused:
                throw StepResumeError.rolloutMismatch(path: shown)
            case .opened(let file):
                // OPT-0.9.2: the transcript here is the one the checkpoint recorded, or a longer one that starts with
                // it (the CLI appends; the Codex rule, `CodexStepBoundary.resumePlan`). `rolloutMismatch` is the one
                // typed case for "the saved session file does not match" (the name says rollout; the text is neutral).
                // The size is the descriptor's, compared before anything is read.
                if let length = checkpoint.native.byteLength, file.size < length {
                    throw StepResumeError.rolloutMismatch(path: shown)
                }
                // The marker check needs the whole file, up to `CheckpointFile.readLimit` (1 GiB, as the app's own
                // rollout read). A bigger transcript is refused without being read. Read ONCE: the digest below is
                // taken over these very bytes, so what is hashed is what is scanned (a second read could differ).
                guard let data = file.bytes(firstBytes: file.size) else {
                    throw StepResumeError.rolloutMismatch(path: shown)
                }
                if let length = checkpoint.native.byteLength, let expected = checkpoint.native.sha256 {
                    var hasher = SHA256()
                    data.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<Int(length)])) }
                    guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
                        throw StepResumeError.rolloutMismatch(path: shown)
                    }
                }
                guard hasDeferMarker(in: data, toolUseID: toolUseID) else {
                    throw StepResumeError.markerMissing(toolUseID: toolUseID, transcript: shown)
                }
            }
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
    public static func localTranscriptPath(
        checkpoint: AgentStepCheckpoint, spec: ResumeSpec,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        // OPT-0.9.1: the relative path can come from a peer's checkpoint. Only `projects/<dir>/<file>…` (the app's own
        // rule, `AppStore+Transfer`: `isPlainRelative(minComponents: 3)` under `projects`) is joined to the home.
        guard let relative = checkpoint.native.relativePath,
            CheckpointPath.isValid(
                relative, allowedFirstComponents: ["projects"], minComponents: 3)
        else { return nil }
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
    public static func hasDeferMarker(transcriptPath: String, toolUseID: String) -> Bool {
        // OPT-0.9 fix round 1 (9-1): no link followed, a regular file only, at most `CheckpointFile.readLimit` bytes.
        guard case .opened(let file) = CheckpointFile.at(path: transcriptPath, relativePath: nil),
            let data = file.bytes(firstBytes: file.size)
        else { return false }
        return hasDeferMarker(in: data, toolUseID: toolUseID)
    }

    /// `hasDeferMarker` on a transcript already read. OPT-0.9.3: a line after the marker is that call's result only
    /// when it is JSON and holds a `tool_result` block whose `tool_use_id` IS `toolUseID` (parsed, compared as
    /// strings). Before, any later line holding the text `"tool_use_id":"<id>"` hid the marker, whatever it was.
    static func hasDeferMarker(in data: Data, toolUseID: String) -> Bool {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard let markerIndex = lines.lastIndex(where: { $0.contains("hook_deferred_tool") }),
            let marker = try? JSONValue(parsing: String(lines[markerIndex])),
            marker["attachment"]?["type"]?.stringValue == "hook_deferred_tool",
            marker["attachment"]?["toolUseID"]?.stringValue == toolUseID
        else { return false }
        return !lines[(markerIndex + 1)...].contains { line in
            guard let parsed = try? JSONValue(parsing: String(line)) else { return false }
            return holdsResult(parsed, forToolUseID: toolUseID)
        }
    }

    /// Whether `value`, or anything nested in it, is a `tool_result` block for `toolUseID`.
    private static func holdsResult(_ value: JSONValue, forToolUseID toolUseID: String) -> Bool {
        switch value {
        case .object(let fields):
            if fields["type"]?.stringValue == "tool_result",
                fields["tool_use_id"]?.stringValue == toolUseID
            {
                return true
            }
            return fields.values.contains { holdsResult($0, forToolUseID: toolUseID) }
        case .array(let items):
            return items.contains { holdsResult($0, forToolUseID: toolUseID) }
        default:
            return false
        }
    }

    /// `value` with every string that is `from`, or a path under it, moved to `to`. Whole-path
    /// matching only (`/w` does not match `/work2`), and free text such as a Bash command is left
    /// alone: only a string that *is* an absolute path under the source worktree is rewritten.
    public static func rewritePaths(in value: JSONValue, from: String, to: String) -> JSONValue {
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
    public static func isMarkerMissingMessage(_ text: String) -> Bool {
        text.contains("No deferred tool marker found")
    }

    /// A stream that fails with `error` and yields nothing (a refused resume).
    public static func failedStream(_ error: Error) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    // MARK: - Tracker

    /// The per-run step state machine. Pure: it maps hook calls and the turn's end to step events
    /// and hook answers; the backend feeds it and emits what it returns.
    public struct Tracker: Sendable {
        public private(set) var completedSteps = 0
        private var nextIndex = 0
        private var open: (index: Int, toolUseID: String, toolName: String)?
        /// Set by `pauseAtNextStep()`; the next hook answers `defer`.
        public var pauseArmed = false
        /// The call the run was parked in front of, once a hook answered `defer`.
        public private(set) var deferred: AgentStepCheckpoint.PendingToolCall?
        public private(set) var backendSessionID: String?
        public private(set) var transcriptPath: String?

        public init() {}

        /// A resumed turn (A5): `completedSteps` calls are already durable, so the next step
        /// (the pending call re-fired by the CLI) continues the numbering.
        public init(resumingAfter completedSteps: Int) {
            self.completedSteps = completedSteps
            self.nextIndex = completedSteps
        }

        /// A `PreToolUse` hook fired. `transcriptLength` is the JSONL's size right now, if
        /// readable: everything before this call is durable at that length.
        public mutating func preToolUse(_ call: HookCall, transcriptLength: UInt64?)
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
        public mutating func turnEnded(transcriptLength: UInt64?) -> [AgentEvent.Kind] {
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
        public func checkpoint(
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
