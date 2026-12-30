import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The parts of Claude Code's `-p` command line and stdin contract that do not depend on the host
/// (platform plan A2 P9d), cut verbatim from the backend's statics: the stream-json user message, the
/// launch switches that remove native tools, the `--allowedTools` filter over a lease, and the stderr
/// warning the backend surfaces. The host's tool names and server name arrive as data.
public enum ClaudeCommandLine {
    /// NDJSON user-message envelope (ADAPTERS §1.3 — pinned by the M0 live capture).
    public static func userMessageLine(for input: AgentInput) -> Data {
        var blocks: [JSONValue] = []
        for part in input.parts {
            switch part {
            case .text(let text):
                blocks.append(.object(["type": .string("text"), "text": .string(text)]))
            case .context(let label, let body):
                blocks.append(
                    .object(["type": .string("text"), "text": .string("[\(label)]\n\(body)")]))
            case .attachment(let attachment):
                // Attachments are normally materialized to disk and folded into the text by the
                // host before a turn reaches any backend, so this is a defensive fallback:
                // reference the file by name rather than drop it silently.
                blocks.append(.object([
                    "type": .string("text"),
                    "text": .string("[Attached file: \(attachment.filename)]")]))
            }
        }
        let line = JSONValue.object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": .array(blocks)]),
        ])
        return (try? line.encodedData()) ?? Data()
    }

    /// Set beside `fastMode` on a fast run. The CLI asks `api.anthropic.com` directly, with its own
    /// credential, whether the organization allows fast mode, and drops to standard speed when that
    /// check fails. A run behind the host's token proxy holds only a stand-in credential, so the check
    /// can never pass there. Skipping it changes nothing about entitlement: the API still refuses a
    /// fast request the account may not make, and the CLI retries that one at standard speed.
    public static let fastModeEnv: [String: String] = [
        "CLAUDE_CODE_SKIP_FAST_MODE_ORG_CHECK": "1",
    ]

    /// `base` (inline settings JSON, or a path to a settings file) as an object; empty when there is
    /// none or it cannot be read as one.
    static func settingsDocument(_ base: String?) -> [String: JSONValue] {
        guard let base, !base.isEmpty else { return [:] }
        let text: String? =
            base.trimmingCharacters(in: .whitespaces).hasPrefix("{")
            ? base : (try? String(contentsOfFile: base, encoding: .utf8))
        guard let text, case .object(let object)? = try? JSONValue(parsing: text) else { return [:] }
        return object
    }

    /// The `--settings` value for a run: `base` untouched at standard speed, else `base` with
    /// `fastMode` on. In `-p` mode this flag is the only way in, and a `fastMode` in the user's own
    /// settings file is ignored (verified against 2.1.358), so a run without it is never fast.
    public static func settings(base: String?, fastMode: Bool) -> String? {
        guard fastMode else { return base }
        var document = settingsDocument(base)
        document["fastMode"] = .bool(true)
        return JSONValue.object(document).canonicalString()
    }

    /// The launch switches that remove the native tools in `roles` from Claude's built-in set. A
    /// permission-time denial is too late to keep a native Task/Agent lifecycle out of the transcript,
    /// so the sub-agent spawn tools are removed at launch.
    public static func nativeLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        roles.contains(.subagentSpawn) ? ["--disallowedTools", "Task,Agent"] : []
    }

    /// The `--allowedTools` entries for the host's tools that the lease actually advertises. Every
    /// candidate under the lease's server prefix (`mcp__<serverName>__`) must be a tool the lease
    /// serves; a retired spelling in `aliases` (retired qualified name → current qualified name)
    /// rides along while its current spelling is served. Anything outside the prefix passes through.
    public static func leasedAllowedTools(
        _ candidates: [String], advertised: [AdvertisedTool], serverName: String,
        aliases: [String: String] = [:]
    ) -> [String] {
        let prefix = "mcp__\(serverName)__"
        let served = Set(advertised.map(\.qualifiedName))
        return candidates.filter { name in
            guard name.hasPrefix(prefix) else { return true }
            if served.contains(name) { return true }
            guard let current = aliases[name] else { return false }
            return served.contains(current)
        }
    }

    /// Whether a stderr line is the `claude -p` background-wait cutoff warning — the CLI announcing it
    /// gave up waiting on still-running background subagents/tasks and is terminating them (so their
    /// work is lost). Matched on the two stable fragments of the CLI's message ("Background tasks still
    /// running …; terminating.") rather than the whole sentence, so a reword of the surrounding text
    /// (e.g. the env-var hint) doesn't silently disable detection.
    public static func isBackgroundWaitCutoff(_ line: String) -> Bool {
        line.contains("Background tasks still running") && line.contains("terminating")
    }

    /// Whether a call is one of Claude's provider-native background callbacks: background `Bash`, or
    /// a scheduled wake-up (`ScheduleWakeup`, `CronCreate`). Their completion arrives as an unsolicited
    /// message to the model, which keeps `-p` alive after an apparent final answer and then triggers
    /// another inference pass — a session that seems to restart itself.
    public static func isNativeBackgroundCallback(toolName: String, input: JSONValue) -> Bool {
        let isBackgroundBash =
            toolName == "Bash" && input["run_in_background"]?.boolValue == true
        let isScheduledCallback = toolName == "ScheduleWakeup" || toolName == "CronCreate"
        return isBackgroundBash || isScheduledCallback
    }
}
