import Foundation

/// Heuristic risk classification computed from `toolName` + `input`
/// (BACKEND_PROTOCOL §4). Drives UI emphasis; never decides on its own in
/// interactive mode.
///
/// The shared tools (files, web, `Bash`, subagents, tool discovery, plan review) are the SDK's
/// ``GenericRiskClassifier``. This type adds Nucleic's own tools — the Obsidian bridge — as
/// ``hostToolRisks`` and their approval titles and details, and is what the app's
/// ``NucleicApprovalPolicyAdapter`` composes behind `host.approvalPolicy`.
public enum RiskClassifier {
    /// The risks of Nucleic's host tools, by both their bare and MCP-qualified names.
    public static let hostToolRisks: ToolRiskTable = {
        let readOnly = ToolRiskTable(
            [
                MCPApprovalServer.obsidianStatusToolName,
                MCPApprovalServer.qualifiedObsidianStatusToolName,
                MCPApprovalServer.obsidianListToolName,
                MCPApprovalServer.qualifiedObsidianListToolName,
                MCPApprovalServer.obsidianReadToolName,
                MCPApprovalServer.qualifiedObsidianReadToolName,
                MCPApprovalServer.obsidianSearchToolName,
                MCPApprovalServer.qualifiedObsidianSearchToolName,
                MCPApprovalServer.obsidianGraphToolName,
                MCPApprovalServer.qualifiedObsidianGraphToolName,
                MCPApprovalServer.obsidianWatchToolName,
                MCPApprovalServer.qualifiedObsidianWatchToolName,
            ], risk: .readOnly)
        let write = ToolRiskTable(
            [
                MCPApprovalServer.obsidianWriteToolName,
                MCPApprovalServer.qualifiedObsidianWriteToolName,
                MCPApprovalServer.obsidianPatchToolName,
                MCPApprovalServer.qualifiedObsidianPatchToolName,
                MCPApprovalServer.obsidianMoveToolName,
                MCPApprovalServer.qualifiedObsidianMoveToolName,
            ], risk: .write)
        let deleteRule: ToolRiskTable.Rule = { input in
            input["permanent"]?.boolValue == true ? .destructive : .write
        }
        let delete = ToolRiskTable([
            MCPApprovalServer.obsidianDeleteToolName: deleteRule,
            MCPApprovalServer.qualifiedObsidianDeleteToolName: deleteRule,
        ])
        let execute = ToolRiskTable(
            [
                MCPApprovalServer.obsidianOpenToolName,
                MCPApprovalServer.qualifiedObsidianOpenToolName,
                MCPApprovalServer.obsidianCommandToolName,
                MCPApprovalServer.qualifiedObsidianCommandToolName,
                MCPApprovalServer.obsidianPluginsToolName,
                MCPApprovalServer.qualifiedObsidianPluginsToolName,
            ], risk: .execute)
        return readOnly.merging(write).merging(delete).merging(execute)
    }()

    public static func classify(toolName: String, input: JSONValue) -> Risk {
        GenericRiskClassifier.classify(toolName: toolName, input: input, table: hostToolRisks)
    }

    /// The file path(s) an edit-class tool call targets, for conflict detection
    /// (``GenericRiskClassifier/editedPaths(toolName:input:)``).
    public static func editedPaths(toolName: String, input: JSONValue) -> [String] {
        GenericRiskClassifier.editedPaths(toolName: toolName, input: input)
    }

    /// Every file path a tool call names, reading *or* writing, for the misrouted-prompt guard
    /// (`ProjectMisrouteScope`) — ``GenericRiskClassifier/referencedPaths(toolName:input:)``.
    /// Bash is absent by design — a command's paths come from `WorktreeMutationGuard`.
    public static func referencedPaths(toolName: String, input: JSONValue) -> [String] {
        GenericRiskClassifier.referencedPaths(toolName: toolName, input: input)
    }

    /// Human summary for the approval UI ("Run: rm -rf build/").
    public static func title(toolName: String, input: JSONValue) -> String {
        GenericRiskClassifier.title(toolName: toolName, input: input)
            ?? hostToolTitle(toolName: toolName, input: input)
            ?? toolName
    }

    private static func hostToolTitle(toolName: String, input: JSONValue) -> String? {
        func truncated(_ s: String, _ max: Int = 80) -> String {
            GenericRiskClassifier.truncated(s, max)
        }
        switch toolName {
        case MCPApprovalServer.obsidianStatusToolName,
             MCPApprovalServer.qualifiedObsidianStatusToolName:
            return "Check Obsidian status"
        case MCPApprovalServer.obsidianListToolName,
             MCPApprovalServer.qualifiedObsidianListToolName:
            return "List Obsidian \(input["kind"]?.stringValue ?? "notes")"
        case MCPApprovalServer.obsidianReadToolName,
             MCPApprovalServer.qualifiedObsidianReadToolName:
            return "Read Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianSearchToolName,
             MCPApprovalServer.qualifiedObsidianSearchToolName:
            return "Search Obsidian: \(truncated(input["query"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianGraphToolName,
             MCPApprovalServer.qualifiedObsidianGraphToolName:
            return "Inspect Obsidian \(input["kind"]?.stringValue ?? "graph")"
        case MCPApprovalServer.obsidianWatchToolName,
             MCPApprovalServer.qualifiedObsidianWatchToolName:
            return "\(input["action"]?.stringValue == "unsubscribe" ? "Stop" : "Start") Obsidian watch"
        case MCPApprovalServer.obsidianWriteToolName,
             MCPApprovalServer.qualifiedObsidianWriteToolName:
            return "Write Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianPatchToolName,
             MCPApprovalServer.qualifiedObsidianPatchToolName:
            return "Patch Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianMoveToolName,
             MCPApprovalServer.qualifiedObsidianMoveToolName:
            // The destination is the half that decides what this grant is worth — a move into
            // another folder is not the same approval as a move out of the vault's notes.
            let source = obsidianMoveSource(input)
            let destination = obsidianMoveDestination(input)
            return destination.isEmpty
                ? "Move Obsidian note \(truncated(source))"
                : "Move Obsidian note \(truncated(source, 34)) → \(truncated(destination, 34))"
        case MCPApprovalServer.obsidianDeleteToolName,
             MCPApprovalServer.qualifiedObsidianDeleteToolName:
            let verb = input["permanent"]?.boolValue == true ? "Permanently delete" : "Trash"
            return "\(verb) Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianOpenToolName,
             MCPApprovalServer.qualifiedObsidianOpenToolName:
            return "Open Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianCommandToolName,
             MCPApprovalServer.qualifiedObsidianCommandToolName:
            return input["action"]?.stringValue == "execute"
                ? "Run Obsidian command \(truncated(input["id"]?.stringValue ?? ""))"
                : "List Obsidian commands"
        case MCPApprovalServer.obsidianPluginsToolName,
             MCPApprovalServer.qualifiedObsidianPluginsToolName:
            // This is the highest-privilege Obsidian grant there is: a plugin Obsidian executes
            // outside the sandbox, or the restricted-mode switch that decides whether it may. The
            // verb alone told the user nothing, so the subject rides in the title too.
            let action = obsidianPluginsAction(input)
            let subject = [obsidianPluginsID(input), obsidianPluginsSetting(input)]
                .compactMap { $0 }.joined(separator: ".")
            return subject.isEmpty
                ? "Obsidian plugins: \(truncated(action))"
                : "Obsidian plugins: \(truncated(action, 24)) \(truncated(subject, 50))"
        default:
            return nil
        }
    }

    /// Obsidian move's source key. Read defensively: the argument has been spelled both `from` and
    /// `path`, and an approval card that silently rendered an empty path would be worse than
    /// useless — it would show the user a move with no visible subject.
    static func obsidianMoveSource(_ input: JSONValue) -> String {
        input["from"]?.stringValue ?? input["path"]?.stringValue ?? ""
    }

    static func obsidianMoveDestination(_ input: JSONValue) -> String {
        input["to"]?.stringValue ?? input["destination"]?.stringValue ?? ""
    }

    static func obsidianPluginsAction(_ input: JSONValue) -> String {
        input["action"]?.stringValue ?? input["op"]?.stringValue ?? "list"
    }

    static func obsidianPluginsID(_ input: JSONValue) -> String? {
        input["id"]?.stringValue ?? input["plugin"]?.stringValue
            ?? input["plugin_id"]?.stringValue
    }

    static func obsidianPluginsSetting(_ input: JSONValue) -> String? {
        input["setting"]?.stringValue ?? input["key"]?.stringValue
    }

    /// The value a `settingsSet` would write. `value` and `data` have both been used for it, and
    /// this is the one field that says what the plugin will actually be configured to do.
    static func obsidianPluginsValue(_ input: JSONValue) -> JSONValue? {
        if let value = input["value"], !value.isNull { return value }
        if let data = input["data"], !data.isNull { return data }
        return nil
    }

    /// The full, **untruncated** content of what an approval grants, for the detail
    /// body of the approval UI. Unlike `title` (a one-line summary capped at 80 chars
    /// for compact contexts), this never truncates — the user must be able to see
    /// exactly what they are allowing before they allow it. Falls back to the
    /// pretty-printed input so nothing about an unrecognized tool is hidden.
    public static func detail(toolName: String, input: JSONValue) -> String {
        GenericRiskClassifier.detail(toolName: toolName, input: input)
            ?? hostToolDetail(toolName: toolName, input: input)
            ?? GenericRiskClassifier.fallbackDetail(input)
    }

    private static func hostToolDetail(toolName: String, input: JSONValue) -> String? {
        func preview(_ text: String, max: Int = 500) -> String {
            text.count <= max ? text : String(text.prefix(max - 1)) + "…"
        }
        func pathAndPreview(pathKey: String = "path", value: String) -> String {
            let path = input[pathKey]?.stringValue ?? ""
            return value.isEmpty ? path : "\(path)\n\n\(preview(value))"
        }
        switch toolName {
        case MCPApprovalServer.obsidianStatusToolName,
             MCPApprovalServer.qualifiedObsidianStatusToolName:
            return input["vault_id"]?.stringValue ?? "All configured vaults"
        case MCPApprovalServer.obsidianListToolName,
             MCPApprovalServer.qualifiedObsidianListToolName:
            let kind = input["kind"]?.stringValue ?? "notes"
            return input["path"]?.stringValue.map { "\(kind) under \($0)" } ?? kind
        case MCPApprovalServer.obsidianReadToolName,
             MCPApprovalServer.qualifiedObsidianReadToolName:
            return input["path"]?.stringValue ?? ""
        case MCPApprovalServer.obsidianSearchToolName,
             MCPApprovalServer.qualifiedObsidianSearchToolName:
            return input["query"]?.stringValue ?? ""
        case MCPApprovalServer.obsidianGraphToolName,
             MCPApprovalServer.qualifiedObsidianGraphToolName:
            return [input["kind"]?.stringValue, input["path"]?.stringValue]
                .compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianWatchToolName,
             MCPApprovalServer.qualifiedObsidianWatchToolName:
            return [
                input["action"]?.stringValue ?? "subscribe",
                input["path_prefix"]?.stringValue,
                input["subscription_id"]?.stringValue,
            ].compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianWriteToolName,
             MCPApprovalServer.qualifiedObsidianWriteToolName:
            return pathAndPreview(value: input["content"]?.stringValue ?? "")
        case MCPApprovalServer.obsidianPatchToolName,
             MCPApprovalServer.qualifiedObsidianPatchToolName:
            return pathAndPreview(value: input["patch"]?.prettyString() ?? "")
        case MCPApprovalServer.obsidianMoveToolName,
             MCPApprovalServer.qualifiedObsidianMoveToolName:
            return "\(obsidianMoveSource(input)) → \(obsidianMoveDestination(input))"
        case MCPApprovalServer.obsidianDeleteToolName,
             MCPApprovalServer.qualifiedObsidianDeleteToolName:
            let path = input["path"]?.stringValue ?? ""
            return input["permanent"]?.boolValue == true ? "\(path) (permanent)" : "\(path) (trash)"
        case MCPApprovalServer.obsidianOpenToolName,
             MCPApprovalServer.qualifiedObsidianOpenToolName:
            return input["path"]?.stringValue ?? "Open vault"
        case MCPApprovalServer.obsidianCommandToolName,
             MCPApprovalServer.qualifiedObsidianCommandToolName:
            return [input["action"]?.stringValue ?? "list", input["id"]?.stringValue]
                .compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianPluginsToolName,
             MCPApprovalServer.qualifiedObsidianPluginsToolName:
            // Enabling a plugin, leaving restricted mode, or writing a plugin setting all hand
            // Obsidian code to run outside the sandbox. The user cannot weigh that against a bare
            // verb, so the card names the plugin, the setting, and the value being written.
            var lines = [obsidianPluginsAction(input)]
            if let id = obsidianPluginsID(input) { lines.append("Plugin: \(id)") }
            if let version = input["version"]?.stringValue { lines.append("Version: \(version)") }
            if let restricted = input["restricted"]?.boolValue {
                lines.append("Restricted mode: \(restricted ? "on" : "off")")
            }
            if let setting = obsidianPluginsSetting(input) { lines.append("Setting: \(setting)") }
            if let value = obsidianPluginsValue(input) {
                lines.append("Value: \(preview(value.stringValue ?? value.prettyString()))")
            }
            return lines.joined(separator: "\n")
        default:
            return nil
        }
    }
}
