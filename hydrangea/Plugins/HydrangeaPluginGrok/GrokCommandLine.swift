import Foundation
import HydrangeaPluginACP
import HydrangeaProtocol
import HydrangeaRuntime

/// The `grok -p` invocation as plain values: its arguments, the prompt text, how a hook event's
/// native tool name is normalized, and which hook events concern a server the host already gates.
/// Host-specific choices arrive as data: the reasoning effort is already mapped, the system prompt's
/// label and the gated server names are the host's.
public enum GrokCommandLine {
    /// Arguments for one headless turn. `reasoningEffort` is passed through as given (the host maps
    /// its own effort vocabulary first). `nativeSubagentsDisabled` appends `--no-subagents` last, so a
    /// caller-supplied argument cannot restore Grok's provider-native workers in a session whose
    /// delegation must flow through the host.
    public static func arguments(
        prompt: String, model: String?, reasoningEffort: String?, permissionMode: String,
        resumeSessionID: String?, fork: Bool, extraArgs: [String],
        nativeSubagentsDisabled: Bool = false
    ) -> [String] {
        var args = [
            "-p", prompt,
            "--output-format", "streaming-json",
            "--permission-mode", permissionMode,
        ]
        if let model, !model.isEmpty { args += ["--model", model] }
        if let reasoningEffort {
            args += ["--reasoning-effort", reasoningEffort]
        }
        if let resumeSessionID, !resumeSessionID.isEmpty {
            args += ["--resume", resumeSessionID]
            if fork { args.append("--fork-session") }
        }
        args += extraArgs
        if nativeSubagentsDisabled { args.append("--no-subagents") }
        return args
    }

    /// The `-p` text for a turn: the host's system prompt under `[<instructionsLabel>]`, then the
    /// input's parts, blank-line separated.
    public static func promptText(
        _ input: AgentInput, systemPrompt: String?, instructionsLabel: String
    ) -> String {
        var pieces: [String] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            pieces.append("[\(instructionsLabel)]\n" + systemPrompt)
        }
        for part in input.parts {
            switch part {
            case .text(let text): pieces.append(text)
            case .context(let label, let body): pieces.append("[\(label)]\n\(body)")
            case .attachment(let attachment):
                pieces.append("[Attached file: \(attachment.filename)]")
            }
        }
        return pieces.joined(separator: "\n\n")
    }

    /// A hook event's tool in the shared vocabulary (``GrokToolNames``), with `path` mirrored to
    /// `file_path` for the file tools.
    public static func normalizedTool(
        _ rawName: String, input: JSONValue
    ) -> (name: String, input: JSONValue) {
        // An unrecognized tool keeps its raw name — it then classifies as `.unknown` and surfaces
        // for approval, which is the safe default for a tool we can't reason about.
        let name = GrokToolNames.canonical(rawName) ?? rawName
        var fields = input.objectValue ?? [:]
        if ["Edit", "Write", "Read"].contains(name), fields["file_path"] == nil,
            let path = fields["path"]?.stringValue
        {
            fields["file_path"] = .string(path)
        }
        return (name, .object(fields))
    }

    /// Whether a hook event names a tool on one of `serverNames`, servers the host already gates.
    ///
    /// `rawName` is a machine tool-identity field, so both the qualified `mcp__<server>__<tool>` and
    /// Grok's bare `<server>__<tool>` spelling count. Separator-shaped variants (`<server>.` and
    /// `<server>:`) are deliberately *not* matched anywhere: they are prose shapes, and a server
    /// named `git` would otherwise silence the gate for every `git: push` and `git.push` in a
    /// free-form field.
    public static func concernsGatedServer(_ rawName: String, serverNames: Set<String>) -> Bool {
        serverNames.contains { name in
            rawName.hasPrefix("\(name)__") || rawName.hasPrefix("mcp__\(name)__")
        }
    }
}
