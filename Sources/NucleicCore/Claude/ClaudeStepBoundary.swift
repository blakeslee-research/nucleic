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

        func wireJSON() -> String {
            switch self {
            case .proceed:
                return JSONValue.object([:]).canonicalString()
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
