import Foundation

/// Translates Grok Build's `--output-format streaming-json` stdout lines into the normalized
/// `AgentEvent.Kind`s (GROK_ADAPTER §2/§5). Structurally a sibling of `ClaudeStreamDecoder`,
/// but decoding xAI's **own** event vocab — `session.start` / `model.thinking` /
/// `model.message` / `tool.call` / `tool.result` / `session.end` — rather than Anthropic's
/// `{"type":"assistant","message":{…}}` envelope (GROK_ADAPTER §1, observed 🟡).
///
/// Lenient by contract: any line that isn't recognized becomes `.raw`, never a trap — that is
/// the CLI-drift early-warning signal (OBSERVABILITY A.5), and doubly important here because
/// the per-event field names are **inferred** (GROK_ADAPTER §2, item 1) and must be re-pinned
/// against a real capture under `fixtures/grok/<version>/`. The exact field names live in one
/// place — this file — so re-pinning after the Phase 0 spike is a local edit.
public final class GrokStreamDecoder {
    public struct Decoded: Sendable, Equatable {
        public let nativeType: String?
        public let kind: AgentEvent.Kind

        public init(nativeType: String?, kind: AgentEvent.Kind) {
            self.nativeType = nativeType
            self.kind = kind
        }
    }

    /// Whether `session.start` has been surfaced (it may repeat per streaming turn, as
    /// Claude's `system/init` does); surface it once and suppress repeats.
    private var sawStart = false
    /// tool.call ids already announced via `toolCallStarted` (dedup across start/complete).
    private var startedToolCallIDs: Set<String> = []
    /// Editing-tool calls awaiting their result; `fileChange` is synthesized only once the
    /// `tool.result` confirms success (a denied/failed write changed nothing — mirrors Claude).
    private var pendingFileChanges: [String: FileChange] = [:]

    public init() {}

    public func decode(line: Data) -> [Decoded] {
        guard !line.isEmpty else { return [] }
        guard let root = try? JSONValue(parsing: line), root.objectValue != nil else {
            // Not JSON — pass the raw text through (e.g. a stray log line on stdout).
            let text = String(decoding: line, as: UTF8.self)
            return [Decoded(nativeType: nil, kind: .raw(Raw(native: .string(text))))]
        }

        let type = root["type"]?.stringValue
        switch type {
        case "session.start":
            return decodeSessionStart(root)
        case "model.message":
            return decodeMessage(root)
        case "model.thinking":
            return decodeThinking(root)
        case "model.delta":
            return decodeDelta(root)
        case "tool.call":
            return decodeToolCall(root)
        case "tool.result":
            return decodeToolResult(root)
        case "session.end":
            return decodeSessionEnd(root)
        case "error":
            return [decodeError(root)]
        default:
            return [Decoded(nativeType: type, kind: .raw(Raw(native: root)))]
        }
    }

    // MARK: session lifecycle

    private func decodeSessionStart(_ root: JSONValue) -> [Decoded] {
        // Suppress the repeat at the head of each streamed turn, as Claude's `system/init`.
        guard !sawStart else { return [] }
        sawStart = true
        let started = SessionStarted(
            // The resumable id surfaces under one of these keys (inferred — GROK_ADAPTER §2.4).
            backendSessionID: root["session_id"]?.stringValue
                ?? root["id"]?.stringValue ?? "",
            model: root["model"]?.stringValue ?? "",
            cwd: root["cwd"]?.stringValue ?? root["workspace"]?.stringValue ?? "",
            toolNames: root["tools"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            nativeTranscriptPath: root["transcript_path"]?.stringValue)
        return [Decoded(nativeType: "session.start", kind: .sessionStarted(started))]
    }

    private func decodeSessionEnd(_ root: JSONValue) -> [Decoded] {
        var out: [Decoded] = []
        let usage = Self.usage(from: root["usage"], costUSD: root["cost_usd"]?.numberValue)
        if let usage { out.append(Decoded(nativeType: "session.end", kind: .usage(usage))) }

        // Like Claude's `result`, `session.end` marks the end of a TURN, not the run: a
        // successful end → `turnCompleted` (→ awaitingInput, resumable); the run's terminal
        // `runFinished` is synthesized by the adapter when the process exits. Only an error /
        // max-turns end actually finishes the run here.
        let outcome = root["outcome"]?.stringValue ?? "completed"
        switch outcome {
        case "completed", "success", "ok", "stop", "end_turn":
            out.append(
                Decoded(
                    nativeType: "session.end",
                    kind: .turnCompleted(
                        TurnCompleted(stopReason: outcome, usage: usage))))
        default:
            let resolved: RunFinished.Outcome =
                (outcome == "max_turns" || outcome == "maxTurns") ? .maxTurns
                : (outcome == "interrupted" || outcome == "cancelled") ? .interrupted
                : .errored
            out.append(
                Decoded(
                    nativeType: "session.end",
                    kind: .runFinished(
                        RunFinished(
                            outcome: resolved,
                            finalText: root["result"]?.stringValue ?? root["message"]?.stringValue,
                            totalUsage: usage,
                            durationMs: root["duration_ms"]?.intValue))))
        }
        return out
    }

    // MARK: assistant / thinking text

    private func decodeMessage(_ root: JSONValue) -> [Decoded] {
        let chunk = TextChunk(
            messageID: Self.messageID(root),
            text: root["text"]?.stringValue ?? root["content"]?.stringValue ?? "",
            isPartial: false)
        return [Decoded(nativeType: "model.message", kind: .assistantText(chunk))]
    }

    private func decodeThinking(_ root: JSONValue) -> [Decoded] {
        let chunk = TextChunk(
            messageID: Self.messageID(root),
            text: root["text"]?.stringValue ?? root["thinking"]?.stringValue ?? "",
            isPartial: false)
        return [Decoded(nativeType: "model.thinking", kind: .thinking(chunk))]
    }

    /// Partial-message streaming (the Grok analog of Claude's `--include-partial-messages`):
    /// a `model.delta` carries a `kind` of `text` (assistant) or `thinking` and the delta text.
    private func decodeDelta(_ root: JSONValue) -> [Decoded] {
        let chunk = TextChunk(
            messageID: Self.messageID(root),
            text: root["text"]?.stringValue ?? "",
            isPartial: true)
        switch root["kind"]?.stringValue ?? "text" {
        case "thinking", "reasoning":
            return [Decoded(nativeType: "model.delta", kind: .thinking(chunk))]
        default:
            return [Decoded(nativeType: "model.delta", kind: .assistantText(chunk))]
        }
    }

    // MARK: tools

    private func decodeToolCall(_ root: JSONValue) -> [Decoded] {
        let call = ToolCall(
            toolCallID: root["id"]?.stringValue ?? root["call_id"]?.stringValue ?? "call-unknown",
            name: root["name"]?.stringValue ?? "unknown",
            input: root["input"] ?? root["arguments"] ?? .object([:]),
            parentToolCallID: root["parent_id"]?.stringValue)
        var out: [Decoded] = []
        if startedToolCallIDs.insert(call.toolCallID).inserted {
            out.append(Decoded(nativeType: "tool.call", kind: .toolCallStarted(call)))
        }
        out.append(Decoded(nativeType: "tool.call", kind: .toolCallCompleted(call)))
        if let change = Self.inferredFileChange(for: call) {
            pendingFileChanges[call.toolCallID] = change
        }
        return out
    }

    private func decodeToolResult(_ root: JSONValue) -> [Decoded] {
        let id = root["id"]?.stringValue ?? root["call_id"]?.stringValue ?? "call-unknown"
        let isError = root["is_error"]?.boolValue
            ?? (root["status"]?.stringValue == "error")
        let result = ToolResult(
            toolCallID: id,
            content: root["output"] ?? root["result"] ?? root["content"] ?? .null,
            isError: isError)
        var out: [Decoded] = [Decoded(nativeType: "tool.result", kind: .toolResult(result))]
        if let change = pendingFileChanges.removeValue(forKey: id), !isError {
            out.append(Decoded(nativeType: "tool.result", kind: .fileChange(change)))
        }
        return out
    }

    private func decodeError(_ root: JSONValue) -> Decoded {
        let message = root["message"]?.stringValue ?? root["error"]?.stringValue ?? "Error"
        // A `recoverable` flag (API retry vs fatal) if Grok reports one; default fatal.
        let recoverable = root["recoverable"]?.boolValue ?? false
        return Decoded(
            nativeType: "error",
            kind: .error(AgentError(recoverable: recoverable, message: message, native: root)))
    }

    // MARK: helpers

    /// Grok has no native file_change events; infer them from editing tools, exactly as the
    /// Claude decoder does (`emitsFileChangeEvents = false` marks them non-authoritative). Tool
    /// names are inferred (GROK_ADAPTER §2.1) — accept the xAI snake_case forms *and* the
    /// Claude-style names, since Grok reads `CLAUDE.md` and mirrors that surface.
    static func inferredFileChange(for call: ToolCall) -> FileChange? {
        let path =
            call.input["path"]?.stringValue
            ?? call.input["file_path"]?.stringValue
            ?? call.input["filename"]?.stringValue
            ?? call.input["notebook_path"]?.stringValue
        guard let path else { return nil }
        let kind: FileChange.ChangeKind
        switch call.name {
        case "write_file", "create_file", "Write":
            kind = .add
        case "edit_file", "str_replace", "str_replace_editor", "apply_patch",
            "Edit", "MultiEdit", "NotebookEdit":
            kind = .update
        case "delete_file", "remove_file":
            kind = .delete
        default:
            return nil
        }
        return FileChange(path: path, kind: kind, toolCallID: call.toolCallID, diffHint: nil)
    }

    private static func messageID(_ root: JSONValue) -> String {
        root["message_id"]?.stringValue ?? root["id"]?.stringValue ?? "msg-unknown"
    }

    /// Normalize a Grok `usage` object → the shared `Usage`. Field names are inferred
    /// (GROK_ADAPTER §2.1); `contextInputTokens` is the live context occupancy (regular +
    /// cache-read + cache-creation), the same derivation the other decoders use.
    static func usage(from usage: JSONValue?, costUSD: Double?) -> Usage? {
        guard let usage else { return costUSD.map { Usage(costUSD: $0) } }
        let input = usage["input_tokens"]?.intValue
        let cached = usage["cached_input_tokens"]?.intValue ?? usage["cache_read_input_tokens"]?.intValue
        let cacheCreation = usage["cache_creation_input_tokens"]?.intValue
        let context = usage["context_input_tokens"]?.intValue
            ?? ((input != nil || cached != nil || cacheCreation != nil)
                ? (input ?? 0) + (cached ?? 0) + (cacheCreation ?? 0) : nil)
        return Usage(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheCreationInputTokens: cacheCreation,
            outputTokens: usage["output_tokens"]?.intValue,
            reasoningTokens: usage["reasoning_tokens"]?.intValue
                ?? usage["reasoning_output_tokens"]?.intValue,
            costUSD: costUSD ?? usage["cost_usd"]?.numberValue,
            contextInputTokens: context)
    }
}
