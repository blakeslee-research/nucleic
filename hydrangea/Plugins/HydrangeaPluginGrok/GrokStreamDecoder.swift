import Foundation
import HydrangeaPluginACP
import HydrangeaProtocol

/// Decodes `grok -p --output-format streaming-json` NDJSON into the host's provider-neutral
/// event stream. Grok's headless stream is a projection of its native agent updates, but unlike
/// ACP it also includes first-class lifecycle, session, usage, and model metadata.
public final class GrokStreamDecoder {
    public struct Decoded: Sendable, Equatable {
        public let nativeType: String?
        public let kind: AgentEvent.Kind

        public init(nativeType: String?, kind: AgentEvent.Kind) {
            self.nativeType = nativeType
            self.kind = kind
        }
    }

    private let fallbackModel: String
    private let fallbackCWD: String
    private var sawStart = false
    private var sawTerminal = false
    private var acp = ACPDecoder()

    public init(fallbackModel: String = "", fallbackCWD: String = "") {
        self.fallbackModel = fallbackModel
        self.fallbackCWD = fallbackCWD
    }

    public var emittedTerminal: Bool { sawTerminal }

    public func decode(line: Data) -> [Decoded] {
        guard !line.isEmpty else { return [] }
        guard let root = try? JSONValue(parsing: line), root.objectValue != nil else {
            return [Decoded(
                nativeType: nil,
                kind: .raw(Raw(native: .string(String(decoding: line, as: UTF8.self)))))]
        }

        let type = root["type"]?.stringValue
        switch type {
        case "text":
            return [Decoded(nativeType: type, kind: .assistantText(TextChunk(
                messageID: root["messageId"]?.stringValue ?? "msg-unknown",
                text: root["data"]?.stringValue ?? "", isPartial: true)))]
        case "thought":
            return [Decoded(nativeType: type, kind: .thinking(TextChunk(
                messageID: root["messageId"]?.stringValue ?? "thought-unknown",
                text: root["data"]?.stringValue ?? "", isPartial: true)))]
        case "tool_call", "tool_call_update":
            var fields = root.objectValue ?? [:]
            fields["sessionUpdate"] = .string(type ?? "tool_call")
            return acp.decode(method: "session/update", params: .object(fields)).map {
                Decoded(nativeType: type, kind: $0.kind)
            }
        case "usage":
            guard let usage = Self.usage(from: root["usage"], costUSD: nil) else { return [] }
            return [Decoded(nativeType: type, kind: .usage(usage))]
        case "end":
            return decodeEnd(root)
        case "error":
            sawTerminal = true
            let message = root["message"]?.stringValue ?? root["error"]?.stringValue ?? "Grok failed"
            let usage = Self.usage(from: root["usage"], costUSD: root["total_cost_usd"]?.numberValue)
            var output: [Decoded] = [Decoded(
                nativeType: type,
                kind: .error(AgentError(recoverable: false, message: message, native: root)))]
            output.append(Decoded(nativeType: type, kind: .runFinished(RunFinished(
                outcome: .errored, finalText: root["text"]?.stringValue,
                totalUsage: usage, durationMs: root["duration_ms"]?.intValue))))
            return output
        case "plan", "available_commands", "max_turns_reached", "auto_compact_start",
            "auto_compact_end":
            return []
        default:
            return [Decoded(nativeType: type, kind: .raw(Raw(native: root)))]
        }
    }

    private func decodeEnd(_ root: JSONValue) -> [Decoded] {
        guard !sawTerminal else { return [] }
        sawTerminal = true
        let sessionID = root["sessionId"]?.stringValue ?? root["session_id"]?.stringValue ?? ""
        let usage = Self.usage(
            from: root["usage"], costUSD: root["total_cost_usd"]?.numberValue)
        let stopReason = root["stopReason"]?.stringValue ?? root["stop_reason"]?.stringValue
        let finalText = root["text"]?.stringValue ?? root["result"]?.stringValue

        var output: [Decoded] = []
        if !sawStart {
            sawStart = true
            output.append(Decoded(nativeType: "end", kind: .sessionStarted(SessionStarted(
                backendSessionID: sessionID,
                model: root["model"]?.stringValue ?? fallbackModel,
                cwd: root["cwd"]?.stringValue ?? fallbackCWD,
                toolNames: [], nativeTranscriptPath: nil))))
        }
        if let usage { output.append(Decoded(nativeType: "end", kind: .usage(usage))) }
        output.append(Decoded(nativeType: "end", kind: .turnCompleted(TurnCompleted(
            stopReason: stopReason, usage: usage))))
        output.append(Decoded(nativeType: "end", kind: .runFinished(RunFinished(
            outcome: Self.outcome(for: stopReason), finalText: finalText,
            totalUsage: usage, durationMs: root["duration_ms"]?.intValue))))
        return output
    }

    static func outcome(for stopReason: String?) -> RunFinished.Outcome {
        switch stopReason {
        case "cancelled", "interrupted": return .interrupted
        case "max_tokens", "max_turn_requests", "max_turns", "max_turns_reached": return .maxTurns
        case "error", "failed": return .errored
        default: return .completed
        }
    }

    static func usage(from value: JSONValue?, costUSD: Double?) -> Usage? {
        guard let value else { return costUSD.map { Usage(costUSD: $0) } }
        let input = value["input_tokens"]?.intValue
        let cached = value["cache_read_input_tokens"]?.intValue
            ?? value["cached_input_tokens"]?.intValue
        let cacheCreation = value["cache_creation_input_tokens"]?.intValue
        let context = value["context_input_tokens"]?.intValue
            ?? ((input != nil || cached != nil || cacheCreation != nil)
                ? (input ?? 0) + (cached ?? 0) + (cacheCreation ?? 0) : nil)
        return Usage(
            inputTokens: input, cachedInputTokens: cached,
            cacheCreationInputTokens: cacheCreation,
            outputTokens: value["output_tokens"]?.intValue,
            reasoningTokens: value["reasoning_tokens"]?.intValue,
            costUSD: costUSD ?? value["cost_usd"]?.numberValue,
            contextInputTokens: context)
    }
}
