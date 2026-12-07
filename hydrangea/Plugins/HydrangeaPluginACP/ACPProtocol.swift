import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The client side of the Agent Client Protocol handshake and turn, as plain values: what the
/// host-side `ACPBackend` sends (`initialize`, `session/new`, `session/load`, the `session/prompt`
/// content) and how it reads the answers (stop reason, which permission requests concern a server
/// the host already gates). JSON-RPC 2.0 over stdio, carried by the kit's `JSONRPCConnection`.
///
/// Everything brand-specific arrives as data: the client name and version, the label the host's
/// environment instructions are prefixed with, and the MCP server names the host gates.
public enum ACPProtocol {
    /// The ACP protocol version this client speaks.
    public static let protocolVersion = 1

    /// `initialize` params. The client advertises no file-system or terminal capabilities, so the
    /// agent performs both itself and asks permission through `session/request_permission`.
    public static func initializeParams(clientName: String, clientVersion: String) -> JSONValue {
        .object([
            "protocolVersion": .number(Double(protocolVersion)),
            "clientCapabilities": .object([
                "fs": .object(["readTextFile": .bool(false), "writeTextFile": .bool(false)]),
                "terminal": .bool(false),
            ]),
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
        ])
    }

    /// The ACP `authenticate` method the handshake selects, or nil to send none.
    ///
    /// An API-key method the agent advertises wins when its variable is in `launchEnvironment`.
    /// Otherwise a profile that authenticates on the handshake takes the first advertised method;
    /// one that doesn't (Antigravity) keeps whatever sign-in the agent already holds.
    public static func handshakeAuthMethod(
        agent: ACPAgent, initializeResult: JSONValue, launchEnvironment: [String: String]
    ) -> String? {
        let advertised = (initializeResult["authMethods"]?.arrayValue ?? [])
            .compactMap { $0["id"]?.stringValue }
        if let apiKey = agent.apiKeyAuthentication?.methodID(in: launchEnvironment),
            advertised.contains(apiKey)
        {
            return apiKey
        }
        guard agent.authenticatesOnHandshake else { return nil }
        return advertised.first
    }

    /// `session/new` params: the working directory and the session-scoped MCP descriptors
    /// (`MCPClientConfig.acpServers`).
    public static func sessionNewParams(cwd: String, mcpServers: JSONValue) -> JSONValue {
        .object([
            "cwd": .string(cwd),
            "mcpServers": mcpServers,
        ])
    }

    /// `session/load` params: reattach `sessionId` (only for an agent that advertised `loadSession`).
    public static func sessionLoadParams(
        sessionId: String, cwd: String, mcpServers: JSONValue
    ) -> JSONValue {
        .object([
            "sessionId": .string(sessionId),
            "cwd": .string(cwd),
            "mcpServers": mcpServers,
        ])
    }

    /// ACP `ContentBlock[]` for a turn. Context parts render as labeled text blocks; the host's
    /// system prompt, when present, leads as a text block prefixed with `[<instructionsLabel>]`.
    public static func promptContent(
        for input: AgentInput, systemPrompt: String?, instructionsLabel: String
    ) -> JSONValue {
        var blocks: [JSONValue] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            blocks.append(.object([
                "type": .string("text"),
                "text": .string("[\(instructionsLabel)]\n" + systemPrompt),
            ]))
        }
        for part in input.parts {
            switch part {
            case .text(let text):
                blocks.append(.object(["type": .string("text"), "text": .string(text)]))
            case .context(let label, let body):
                blocks.append(.object(["type": .string("text"), "text": .string("[\(label)]\n\(body)")]))
            case .attachment(let attachment):
                // Defensive: a host materializes attachments and folds them into text before they
                // reach a backend; reference by name if one leaks.
                blocks.append(.object(["type": .string("text"), "text": .string("[Attached file: \(attachment.filename)]")]))
            }
        }
        return .array(blocks)
    }

    /// Map an ACP `stopReason` onto a run outcome. `end_turn` is a normal turn end (→ awaitingInput,
    /// resumable); token/request limits → maxTurns; an explicit cancel → interrupted.
    public static func outcome(forStopReason stopReason: String?, interrupted: Bool) -> RunFinished.Outcome {
        if interrupted { return .interrupted }
        switch stopReason {
        case "end_turn", "completed": return .completed
        case "cancelled": return .interrupted
        case "max_tokens", "max_turn_requests": return .maxTurns
        case "refusal": return .completed  // the model declined; the turn ended cleanly
        default: return .completed
        }
    }

    /// Whether an ACP permission request concerns one of `serverNames`, servers whose calls the host
    /// already gates. Container-local names are deliberately not supplied and retain ACP's normal
    /// permission UI.
    ///
    /// Matching is deliberately narrow, because a false positive here *skips a user approval*:
    ///
    /// * `serverName`/`server`/`mcpServer` are server fields — exact equality, nothing else.
    /// * `name`/`toolName` are machine tool identities, so both the qualified `mcp__<server>__<tool>`
    ///   and the bare `<server>__<tool>` spelling count.
    /// * `title`/`kind` are free-form prose the agent composes, so only the unambiguous
    ///   `mcp__<server>__` prefix counts there.
    ///
    /// Separator-shaped prefixes (`<server>.`, `<server>:`) are matched nowhere: for a server named
    /// `git` they silently swallowed every `git: push` title and `git.push` label.
    public static func concernsGatedServer(_ toolCall: JSONValue, serverNames: Set<String>) -> Bool {
        for key in ["serverName", "server", "mcpServer"] {
            if let name = toolCall[key]?.stringValue, serverNames.contains(name) { return true }
        }
        for key in ["name", "toolName"] {
            if let value = toolCall[key]?.stringValue {
                for name in serverNames where value == name
                    || value.hasPrefix("mcp__\(name)__")
                    || value.hasPrefix("\(name)__")
                {
                    return true
                }
            }
        }
        for key in ["title", "kind"] {
            if let value = toolCall[key]?.stringValue {
                for name in serverNames where value.hasPrefix("mcp__\(name)__") {
                    return true
                }
            }
        }
        return false
    }
}
