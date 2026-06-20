import Foundation

/// Translates `codex app-server` JSON-RPC notifications into normalized event kinds
/// (ADAPTERS §2.5). Lenient by contract: anything unrecognized becomes `.raw`, never a
/// trap — the CLI-drift early-warning signal (OBSERVABILITY A.5).
///
/// The wire is camelCase (serde `rename_all = "camelCase"`); items are tagged objects
/// `{ "type": "agentMessage", "id": …, … }` (serde `tag = "type"`) nested under a
/// notification's `item` field — both CONFIRMED from `openai/codex` source
/// (`codex-rs/app-server-protocol/src/protocol/v2/{item,turn}.rs`). Per-item lifecycle is
/// `item/started → (deltas) → item/completed`.
///
/// Equivalent operations are normalized onto Claude's tool vocabulary (`Bash`,
/// `WebSearch`, `mcp__server__tool`) so the UI, risk classifier, and command summaries
/// are shared across backends — the cross-adapter symmetry the protocol is designed for
/// (ADAPTERS §5).
public final class CodexAppServerDecoder {
    public struct Decoded: Sendable, Equatable {
        public let nativeType: String?
        public let kind: AgentEvent.Kind
        public init(nativeType: String?, kind: AgentEvent.Kind) {
            self.nativeType = nativeType
            self.kind = kind
        }
    }

    private enum Phase { case started, updated, completed }

    /// Tool-call item ids already announced via `toolCallStarted`, so `item/completed`
    /// for a call whose `item/started` we already saw doesn't double-announce it.
    private var startedToolCallIDs: Set<String> = []
    /// `thread/started` is surfaced once; resume can re-announce the thread.
    private var sawSessionStarted = false

    public init() {}

    public func decode(method: String, params: JSONValue) -> [Decoded] {
        switch method {
        case "thread/started":
            return decodeThreadStarted(params, method: method)
        case "turn/started":
            return []  // status only; the run is already `running`
        case "turn/completed":
            return decodeTurnCompleted(params, method: method)
        case "turn/failed":
            return decodeTurnFailed(params, method: method)
        case "item/started":
            return decodeItem(params["item"], phase: .started, method: method)
        case "item/updated":
            return decodeItem(params["item"], phase: .updated, method: method)
        case "item/completed":
            return decodeItem(params["item"], phase: .completed, method: method)
        case "item/agentMessage/delta":
            return [textDelta(params, kind: .assistant, method: method)]
        case "item/reasoning/delta", "item/reasoning/textDelta",
            "item/reasoning/summaryDelta", "item/reasoning/contentDelta":
            return [textDelta(params, kind: .reasoning, method: method)]
        case "item/commandExecution/outputDelta", "item/fileChange/patchUpdated":
            // Authoritative content arrives on `item/completed`; deltas are advisory.
            return []
        case "thread/tokenUsage/updated":
            return decodeTokenUsage(params, method: method)
        case "error":
            return decodeError(params, method: method)
        default:
            return [Decoded(nativeType: method, kind: .raw(Raw(native: params)))]
        }
    }

    // MARK: - thread / turn

    private func decodeThreadStarted(_ params: JSONValue, method: String) -> [Decoded] {
        guard !sawSessionStarted else { return [] }
        sawSessionStarted = true
        let thread = params["thread"] ?? params
        let started = SessionStarted(
            backendSessionID: thread["id"]?.stringValue
                ?? params["threadId"]?.stringValue ?? "",
            model: thread["model"]?.stringValue ?? "",
            cwd: thread["cwd"]?.stringValue ?? "",
            toolNames: [],
            nativeTranscriptPath: thread["path"]?.stringValue)
        return [Decoded(nativeType: method, kind: .sessionStarted(started))]
    }

    private func decodeTurnCompleted(_ params: JSONValue, method: String) -> [Decoded] {
        let status = (params["turn"] ?? params)["status"]?.stringValue
        return [
            Decoded(
                nativeType: method,
                kind: .turnCompleted(TurnCompleted(stopReason: status, usage: nil)))
        ]
    }

    private func decodeTurnFailed(_ params: JSONValue, method: String) -> [Decoded] {
        let message = params["error"]?["message"]?.stringValue
            ?? params["error"]?.stringValue
            ?? params["message"]?.stringValue
            ?? "Turn failed"
        return [
            Decoded(
                nativeType: method,
                kind: .error(AgentError(recoverable: false, message: message, native: params)))
        ]
    }

    // MARK: - items

    private func decodeItem(_ item: JSONValue?, phase: Phase, method: String) -> [Decoded] {
        guard let item, let type = item["type"]?.stringValue else {
            return [Decoded(nativeType: method, kind: .raw(Raw(native: item ?? .string(method))))]
        }
        switch type {
        case "agentMessage":
            // Final text lands on completion; the in-flight body streams as deltas.
            guard phase == .completed else { return [] }
            let chunk = TextChunk(
                messageID: item["id"]?.stringValue ?? "msg-unknown",
                text: item["text"]?.stringValue ?? "", isPartial: false)
            return [Decoded(nativeType: "item/\(type)", kind: .assistantText(chunk))]

        case "reasoning":
            guard phase == .completed else { return [] }
            let chunk = TextChunk(
                messageID: item["id"]?.stringValue ?? "msg-unknown",
                text: Self.joinedReasoning(item), isPartial: false)
            return [Decoded(nativeType: "item/\(type)", kind: .thinking(chunk))]

        case "commandExecution":
            return decodeCommandExecution(item, phase: phase)

        case "fileChange":
            return decodeFileChange(item, phase: phase)

        case "mcpToolCall":
            return decodeMCPToolCall(item, phase: phase)

        case "webSearch":
            return decodeWebSearch(item, phase: phase)

        case "error":
            guard phase == .completed else { return [] }
            let message = item["message"]?.stringValue ?? item["text"]?.stringValue ?? "Error"
            return [
                Decoded(
                    nativeType: "item/\(type)",
                    kind: .error(AgentError(recoverable: false, message: message, native: item)))
            ]

        case "userMessage":
            // We inject user turns into the transcript ourselves (RUNTIME §2.1).
            return []

        default:
            // plan / todoList / hookPrompt / imageView / unknown — pass through.
            guard phase == .completed else { return [] }
            return [Decoded(nativeType: "item/\(type)", kind: .raw(Raw(native: item)))]
        }
    }

    /// `commandExecution` → a `Bash` tool call (normalized name) so it shares the
    /// command-summary UI + risk classifier. started → `toolCallStarted`; completed →
    /// `toolCallCompleted` + `toolResult` (isError from exit code / status).
    private func decodeCommandExecution(_ item: JSONValue, phase: Phase) -> [Decoded] {
        let id = item["id"]?.stringValue ?? "cmd-unknown"
        var input: [String: JSONValue] = ["command": .string(item["command"]?.stringValue ?? "")]
        if let cwd = item["cwd"]?.stringValue { input["cwd"] = .string(cwd) }
        let call = ToolCall(toolCallID: id, name: "Bash", input: .object(input))

        var out: [Decoded] = []
        if startedToolCallIDs.insert(id).inserted {
            out.append(Decoded(nativeType: "item/commandExecution", kind: .toolCallStarted(call)))
        }
        guard phase == .completed else { return out }
        out.append(Decoded(nativeType: "item/commandExecution", kind: .toolCallCompleted(call)))
        let exitCode = item["exitCode"]?.intValue
        let isError = (item["status"]?.stringValue == "failed") || (exitCode != nil && exitCode != 0)
        out.append(
            Decoded(
                nativeType: "item/commandExecution",
                kind: .toolResult(
                    ToolResult(
                        toolCallID: id,
                        content: item["aggregatedOutput"] ?? .string(""),
                        isError: isError))))
        return out
    }

    /// `fileChange` is native + authoritative (`emitsFileChangeEvents = true`); emit one
    /// `fileChange` per change once the patch is applied (`status: completed`).
    private func decodeFileChange(_ item: JSONValue, phase: Phase) -> [Decoded] {
        guard phase == .completed, item["status"]?.stringValue != "declined",
            item["status"]?.stringValue != "failed"
        else { return [] }
        let id = item["id"]?.stringValue
        return (item["changes"]?.arrayValue ?? []).compactMap { change in
            guard let path = change["path"]?.stringValue else { return nil }
            let kind: FileChange.ChangeKind
            if change["movePath"]?.stringValue != nil {
                kind = .rename
            } else {
                switch change["kind"]?.stringValue {
                case "add": kind = .add
                case "delete": kind = .delete
                default: kind = .update
                }
            }
            return Decoded(
                nativeType: "item/fileChange",
                kind: .fileChange(FileChange(path: path, kind: kind, toolCallID: id, diffHint: nil)))
        }
    }

    /// `mcpToolCall` → a `mcp__server__tool` call mirroring Claude's MCP naming.
    private func decodeMCPToolCall(_ item: JSONValue, phase: Phase) -> [Decoded] {
        let id = item["id"]?.stringValue ?? "mcp-unknown"
        let server = item["server"]?.stringValue ?? "server"
        let tool = item["tool"]?.stringValue ?? "tool"
        let call = ToolCall(
            toolCallID: id, name: "mcp__\(server)__\(tool)",
            input: item["arguments"] ?? .object([:]))

        var out: [Decoded] = []
        if startedToolCallIDs.insert(id).inserted {
            out.append(Decoded(nativeType: "item/mcpToolCall", kind: .toolCallStarted(call)))
        }
        guard phase == .completed else { return out }
        out.append(Decoded(nativeType: "item/mcpToolCall", kind: .toolCallCompleted(call)))
        out.append(
            Decoded(
                nativeType: "item/mcpToolCall",
                kind: .toolResult(
                    ToolResult(
                        toolCallID: id, content: item["result"] ?? .null,
                        isError: item["status"]?.stringValue == "failed"))))
        return out
    }

    private func decodeWebSearch(_ item: JSONValue, phase: Phase) -> [Decoded] {
        let id = item["id"]?.stringValue ?? "web-unknown"
        let call = ToolCall(
            toolCallID: id, name: "WebSearch",
            input: .object(["query": .string(item["query"]?.stringValue ?? "")]))
        var out: [Decoded] = []
        if startedToolCallIDs.insert(id).inserted {
            out.append(Decoded(nativeType: "item/webSearch", kind: .toolCallStarted(call)))
        }
        if phase == .completed {
            out.append(Decoded(nativeType: "item/webSearch", kind: .toolCallCompleted(call)))
        }
        return out
    }

    // MARK: - deltas / usage / errors

    private enum DeltaKind { case assistant, reasoning }

    private func textDelta(_ params: JSONValue, kind: DeltaKind, method: String) -> Decoded {
        let text = params["delta"]?.stringValue
            ?? params["text"]?.stringValue
            ?? params["chunk"]?.stringValue ?? ""
        let chunk = TextChunk(
            messageID: params["itemId"]?.stringValue ?? params["item_id"]?.stringValue ?? "msg-unknown",
            text: text, isPartial: true)
        switch kind {
        case .assistant: return Decoded(nativeType: method, kind: .assistantText(chunk))
        case .reasoning: return Decoded(nativeType: method, kind: .thinking(chunk))
        }
    }

    private func decodeTokenUsage(_ params: JSONValue, method: String) -> [Decoded] {
        let tokenUsage = params["tokenUsage"] ?? params["usage"] ?? params
        let last = tokenUsage["last"] ?? tokenUsage
        let input = last["inputTokens"]?.intValue
        let cached = last["cachedInputTokens"]?.intValue
        let context = (input != nil || cached != nil) ? (input ?? 0) + (cached ?? 0) : nil
        let usage = Usage(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheCreationInputTokens: nil,
            outputTokens: last["outputTokens"]?.intValue,
            reasoningTokens: last["reasoningOutputTokens"]?.intValue,
            costUSD: nil,  // app-server does not report dollar cost (ADAPTERS §2.5)
            contextInputTokens: context)
        return [Decoded(nativeType: method, kind: .usage(usage))]
    }

    private func decodeError(_ params: JSONValue, method: String) -> [Decoded] {
        let message = params["error"]?["message"]?.stringValue
            ?? params["error"]?.stringValue
            ?? params["message"]?.stringValue ?? "Error"
        let recoverable = params["willRetry"]?.boolValue ?? false
        return [
            Decoded(
                nativeType: method,
                kind: .error(AgentError(recoverable: recoverable, message: message, native: params)))
        ]
    }

    // MARK: - helpers

    private static func joinedReasoning(_ item: JSONValue) -> String {
        let summary = (item["summary"]?.arrayValue ?? []).compactMap(\.stringValue)
        let content = (item["content"]?.arrayValue ?? []).compactMap(\.stringValue)
        let pieces = summary + content
        if !pieces.isEmpty { return pieces.joined(separator: "\n") }
        return item["text"]?.stringValue ?? ""
    }
}
