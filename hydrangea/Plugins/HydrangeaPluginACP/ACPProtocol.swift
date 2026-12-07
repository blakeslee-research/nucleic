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

    // MARK: - Model selection (ACP session config options)

    /// One option the agent offers for a session setting.
    public struct ConfigChoice: Sendable, Equatable {
        public let configId: String
        public let value: String
        /// Whether `value` already carries the requested effort (a combined slug such as
        /// `gemini-4-neon-high`), so no separate thinking-level option needs setting.
        public let includesEffort: Bool
        /// Whether the agent already has this value selected.
        public let isCurrent: Bool
    }

    /// The model option to select for `model` (and `effort`), from a `configOptions` array as an ACP
    /// agent returns it from `session/new`, `session/load` or `session/set_config_option`.
    ///
    /// Antigravity documents both shapes, so both are matched: separate "Model" and "Thinking level"
    /// pickers (an option whose value is `model`), and combined slugs (`<model>-<effort>`, as `agy
    /// models` lists them). A combined slug for the exact effort wins; otherwise the bare model. An
    /// effort of `xhigh` also matches agy's "extra" spelling. Nil when the agent offers no matching
    /// model, so the caller leaves the agent's own choice alone rather than guess.
    public static func modelOptionChoice(
        configOptions: JSONValue?, model: String, effort: String?
    ) -> ConfigChoice? {
        let target = model.lowercased()
        let efforts = effortSpellings(effort)
        for option in configOptions?.arrayValue ?? [] where isModelOption(option) {
            guard let configId = option["id"]?.stringValue else { continue }
            let current = option["currentValue"]?.stringValue
            let values = optionValues(option)
            if let combined = values.first(where: { value in
                efforts.contains { value.lowercased() == "\(target)-\($0)" }
            }) {
                return ConfigChoice(
                    configId: configId, value: combined, includesEffort: true, isCurrent: current == combined)
            }
            if let bare = values.first(where: { $0.lowercased() == target }) {
                return ConfigChoice(configId: configId, value: bare, includesEffort: false, isCurrent: current == bare)
            }
        }
        return nil
    }

    /// The thinking-level option to select for `effort`, or nil when the agent offers none, the
    /// effort is "auto", or no option matches.
    public static func thoughtLevelChoice(configOptions: JSONValue?, effort: String?) -> ConfigChoice? {
        let efforts = effortSpellings(effort)
        guard !efforts.isEmpty else { return nil }
        for option in configOptions?.arrayValue ?? [] where isThoughtLevelOption(option) {
            guard let configId = option["id"]?.stringValue else { continue }
            let current = option["currentValue"]?.stringValue
            if let value = optionValues(option).first(where: { efforts.contains($0.lowercased()) }) {
                return ConfigChoice(configId: configId, value: value, includesEffort: true, isCurrent: current == value)
            }
        }
        return nil
    }

    /// The `session/set_model` model id for `model`/`effort` from an agent's `models` record
    /// (`availableModels` / `currentModelId`), for agents that offer that method instead of config
    /// options. Same matching as ``modelOptionChoice(configOptions:model:effort:)``.
    public static func setModelChoice(models: JSONValue?, model: String, effort: String?) -> String? {
        let target = model.lowercased()
        let efforts = effortSpellings(effort)
        let ids = (models?["availableModels"]?.arrayValue ?? []).compactMap {
            $0["modelId"]?.stringValue ?? $0["id"]?.stringValue
        }
        if let combined = ids.first(where: { id in
            efforts.contains { id.lowercased() == "\(target)-\($0)" }
        }) {
            return combined
        }
        return ids.first { $0.lowercased() == target }
    }

    /// `session/set_config_option` params.
    public static func setConfigOptionParams(sessionId: String, choice: ConfigChoice) -> JSONValue {
        .object([
            "sessionId": .string(sessionId),
            "configId": .string(choice.configId),
            "value": .string(choice.value),
        ])
    }

    private static func effortSpellings(_ effort: String?) -> [String] {
        guard let effort = effort?.lowercased(), !effort.isEmpty, effort != "auto" else { return [] }
        return effort == "xhigh" ? ["xhigh", "extra", "extra-high", "extra_high"] : [effort]
    }

    private static func isModelOption(_ option: JSONValue) -> Bool {
        option["category"]?.stringValue == "model" || option["id"]?.stringValue?.lowercased() == "model"
    }

    private static func isThoughtLevelOption(_ option: JSONValue) -> Bool {
        let category = option["category"]?.stringValue?.lowercased() ?? ""
        let id = option["id"]?.stringValue?.lowercased() ?? ""
        return category == "thought_level" || id.contains("thinking") || id.contains("thought")
            || id.contains("effort") || id.contains("reasoning")
    }

    /// An option's selectable values as the agent spells them, whether listed flat or in groups.
    private static func optionValues(_ option: JSONValue) -> [String] {
        (option["options"]?.arrayValue ?? []).flatMap { entry -> [String] in
            if let nested = entry["options"]?.arrayValue {
                return nested.compactMap { $0["value"]?.stringValue }
            }
            return [entry["value"]?.stringValue].compactMap { $0 }
        }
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
