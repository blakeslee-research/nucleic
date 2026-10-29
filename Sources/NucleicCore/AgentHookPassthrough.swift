import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif

private let hookPassthroughLog = Logger(subsystem: "com.nucleic", category: "agenthooks")

/// **Agent hook passthrough**: the user's own Claude Code and Codex hooks keep working when Nucleic
/// runs the agent in a sandbox.
///
/// **Why this exists.** Tools that watch agents from the Mac (Bartender's Top Shelf, menu-bar
/// status apps, notifiers) install a `command` hook into `~/.claude/settings.json` or
/// `~/.codex/hooks.json` and expect it to run on the Mac: Top Shelf's hook is a script under the
/// user's home that POSTs each event to `127.0.0.1:7823`. A sandboxed agent gets a *copy* of that
/// config in its per-session home, taken once at the session's first turn, and runs the hook
/// inside the container, where the script path does not exist, `127.0.0.1` is the container's own
/// loopback, and a hook installed after the session started never arrives at all.
///
/// **The seam.** Every Nucleic Control container carries a root-owned hook for each relayed event
/// (``claudeManagedSettingsPath`` for Claude, ``codexManagedHooksSource()`` in Codex's managed
/// config), inert unless the run's environment carries ``urlEnvKey``. When the passthrough is on,
/// the run's hook env names the control server's ``eventPath``, and the relay
/// (``relayScriptSource``) posts each event's hook input there. The host reads the user's *current*
/// hook configuration (``hostHooks(for:event:home:)``) and runs every matching `command` hook on
/// this Mac with that input on stdin, so the hook sees the same JSON it would from a host run.
///
/// The passthrough is observational: the agent never waits on a host hook, and a hook's output or
/// decision (`deny`, extra context) is not carried back. Monitoring and notification hooks are
/// what it is for; a hook that must gate the agent belongs in the project's own settings, which the
/// sandbox runs natively. Opt-in, default off: turning it on lets a sandboxed agent trigger
/// programs on the Mac, even though which programs run is the user's own configuration, not
/// anything the agent can choose.
public enum AgentHookPassthrough {
    /// The Settings switch (Agents → External integrations). Read per run, when the lease builds the
    /// hook env, so a flip takes effect from the next turn without rebuilding a container.
    public static let enabledKey = "nucleic.agents.hookPassthrough"

    public static var isEnabled: Bool {
        ContainerServiceSettings.defaults.bool(forKey: enabledKey)
    }

    /// The POST path the relay reports to on the per-container control server. Bearer-token gated
    /// like `/command-event`, and fire-and-forget like it: the reply never waits on a host hook.
    public static let eventPath = "/agent-hook"
    /// The header the relay names its agent in; the body is the agent's hook input, verbatim.
    public static let agentHeader = "x-nucleic-agent"
    /// Env var carrying ``eventPath``'s URL to the relay (the token rides in `NUCLEIC_HOOK_TOKEN`).
    /// Set by `CommandInterceptor.hookEnv` only while the passthrough is on: without it the managed
    /// hooks exit at once, so a container never pays for a passthrough nobody enabled.
    public static let urlEnvKey = "NUCLEIC_AGENT_HOOK_URL"
    /// The relay program, beside the other interceptor scripts. Node, as `CodexToolGate`'s hook is:
    /// every image that can run the mandatory control bridge has it.
    public static let relayScriptPath = "\(CommandInterceptor.libDir)/agent-hook-relay.js"
    /// Claude Code's managed settings on Linux. Root-owned, so the hooks in it are trusted without a
    /// prompt and reach every `claude` in the box, merged with (not replacing) the user's hooks.
    public static let claudeManagedSettingsPath = "/etc/claude-code/managed-settings.json"
    static let claudeManagedSettingsDir = "/etc/claude-code"
    /// Largest hook input relayed. The control server caps a request at 4 MiB, and a `PostToolUse`
    /// input carries the whole tool result; past this the relay drops the bulky fields first.
    static let maxRelayBytes = 1024 * 1024
    /// Seconds a host hook may run before it is terminated, when its config names no `timeout`.
    static let defaultTimeoutSeconds = 60
    /// Ceiling on a configured `timeout`. A host hook holds its session's queue while it runs, so a
    /// hook that never exits must not stall every later event of that session for good.
    static let maxTimeoutSeconds = 600

    /// An agent whose hooks pass through, with the events relayed for it and where its user-level
    /// hook configuration lives on the host.
    public enum Agent: String, Sendable, CaseIterable {
        case claude
        case codex

        /// Every event a monitoring hook plausibly listens to. Claude Code accepts all of these in
        /// settings (verified against 2.1.312); Codex rejects nothing either, but its relayed set is
        /// the five events its hook engine has carried since hooks shipped, so an older CLI in a
        /// cached image never meets a name it does not know.
        public var relayedEvents: [String] {
            switch self {
            case .claude:
                return [
                    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                    "PostToolUseFailure", "PermissionRequest", "Notification", "Stop",
                    "SubagentStart", "SubagentStop", "PreCompact",
                ]
            case .codex:
                return ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]
            }
        }

        /// The user-level hook files, relative to the home directory, in the order the agent merges
        /// them. Project-level settings are not here: they live in the worktree, which the sandbox
        /// mounts, so the agent already runs those natively.
        var hostConfigFiles: [String] {
            switch self {
            case .claude: return [".claude/settings.json", ".claude/settings.local.json"]
            case .codex: return [".codex/hooks.json"]
            }
        }

        /// The same files as they sit in a sandboxed session's home (`CLAUDE_CONFIG_DIR` is the home
        /// itself for Claude; Codex's lives under `$HOME/.codex`).
        var sessionConfigFiles: [String] {
            switch self {
            case .claude: return ["settings.json", "settings.local.json"]
            case .codex: return [".codex/hooks.json"]
            }
        }
    }

    /// One relayed event: which agent fired it and the hook input it fired with.
    public struct Call: Sendable {
        public let agent: Agent
        public let input: JSONValue
        public let body: Data

        public var event: String? { input["hook_event_name"]?.stringValue }
        public var cwd: String? { input["cwd"]?.stringValue }
    }

    /// A `command` hook from the user's host configuration.
    public struct HostHook: Sendable, Equatable {
        public let command: String
        public let timeoutSeconds: Int
    }

    // MARK: - Host configuration

    /// The `command` hooks the user's host configuration runs for `event` in `input`, in file
    /// order. Read fresh on every event, so a hook installed or removed while a session is running
    /// takes effect on the very next event. A file that is missing or unreadable contributes
    /// nothing; `http`, `prompt` and `agent` hooks are skipped (this relays commands only).
    public static func hostHooks(
        for agent: Agent, input: JSONValue, home: String = NSHomeDirectory()
    ) -> [HostHook] {
        guard let event = input["hook_event_name"]?.stringValue else { return [] }
        var hooks: [HostHook] = []
        for relative in agent.hostConfigFiles {
            let path = (home as NSString).appendingPathComponent(relative)
            guard let data = FileManager.default.contents(atPath: path),
                let root = try? JSONValue(parsing: String(decoding: data, as: UTF8.self))
            else { continue }
            hooks += Self.hooks(in: root, event: event, input: input)
        }
        return hooks
    }

    /// The matching `command` hooks of one parsed settings document. The shape both agents share:
    /// `hooks.<Event>` is a list of `{matcher?, hooks: [{type, command, timeout?}]}` groups.
    static func hooks(in root: JSONValue, event: String, input: JSONValue) -> [HostHook] {
        let subject = matcherSubject(event: event, input: input)
        return (root["hooks"]?[event]?.arrayValue ?? []).flatMap { group -> [HostHook] in
            guard matches(group["matcher"]?.stringValue, subject) else { return [] }
            return (group["hooks"]?.arrayValue ?? []).compactMap { entry in
                guard entry["type"]?.stringValue ?? "command" == "command",
                    let command = entry["command"]?.stringValue,
                    !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return nil }
                let configured = entry["timeout"]?.intValue ?? defaultTimeoutSeconds
                return HostHook(
                    command: command, timeoutSeconds: min(max(configured, 1), maxTimeoutSeconds))
            }
        }
    }

    /// The input field an event's `matcher` is tested against, per Claude Code's hook reference
    /// (Codex follows it for the tool events). Nil for an event with no matcher: every group runs.
    static func matcherField(for event: String) -> String? {
        switch event {
        case "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest":
            return "tool_name"
        case "SessionStart": return "source"
        case "SessionEnd": return "reason"
        case "Notification": return "notification_type"
        case "PreCompact": return "trigger"
        case "SubagentStart", "SubagentStop": return "agent_type"
        default: return nil
        }
    }

    static func matcherSubject(event: String, input: JSONValue) -> String? {
        matcherField(for: event).flatMap { input[$0]?.stringValue }
    }

    /// Whether a group's `matcher` admits `subject`. Empty and `*` admit everything; a plain name
    /// (or `A|B` list of them) matches exactly; anything else is a regex over the whole subject.
    static func matches(_ matcher: String?, _ subject: String?) -> Bool {
        guard let matcher, !matcher.isEmpty, matcher != "*", let subject else { return true }
        let plain = matcher.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "|" }
        if plain {
            return matcher.split(separator: "|").contains { $0 == subject }
        }
        guard let regex = try? NSRegularExpression(pattern: "^(?:\(matcher))$") else { return false }
        return regex.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
    }

    // MARK: - Session homes

    /// Remove the user-level `hooks` from a sandboxed session's copy of the agent config, so a hook
    /// the passthrough runs on the Mac does not also run (and fail, or double-fire) inside the
    /// container. Only the `hooks` key goes; the rest of the copy is left as the session has it.
    /// Called per turn while the passthrough is on, which also clears a copy seeded before it was.
    public static func stripUserHooks(fromSessionHome home: String, agent: Agent) {
        for relative in agent.sessionConfigFiles {
            let path = (home as NSString).appendingPathComponent(relative)
            guard let data = FileManager.default.contents(atPath: path),
                var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                object.removeValue(forKey: "hooks") != nil,
                let rewritten = try? JSONSerialization.data(
                    withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            else { continue }
            try? rewritten.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    // MARK: - Running host hooks

    /// The process-wide runner the control server's route hands events to.
    public static let runner = Runner()

    /// Runs host hooks one event at a time per session, in the order the events arrived, so a
    /// status hook never sees `Stop` overtake the `PreToolUse` before it. Sessions run in parallel.
    public final class Runner: @unchecked Sendable {
        private let lock = NSLock()
        private var queues: [String: DispatchQueue] = [:]
        private let home: String

        public init(home: String = NSHomeDirectory()) {
            self.home = home
        }

        /// Queue `call`'s matching host hooks behind the session's earlier events. Returns at once.
        public func dispatch(_ call: Call, session: SessionID) {
            let home = self.home
            queue(for: session).async {
                let hooks = AgentHookPassthrough.hostHooks(for: call.agent, input: call.input, home: home)
                for hook in hooks {
                    AgentHookPassthrough.run(hook, call: call, session: session, home: home)
                }
            }
        }

        /// The session's serial queue. Kept for the life of the process rather than dropped at the
        /// end of a run: an idle queue costs nothing, and a fresh one could let the next run's first
        /// event overtake the previous run's last.
        private func queue(for session: SessionID) -> DispatchQueue {
            lock.lock()
            defer { lock.unlock() }
            if let queue = queues[session.rawValue] { return queue }
            let queue = DispatchQueue(label: "com.nucleic.agent-hooks.\(session.rawValue)")
            queues[session.rawValue] = queue
            return queue
        }
    }

    /// The environment a host hook runs with: Nucleic's own, with the login-shell PATH a GUI app
    /// lacks, plus what the agent itself would have set for a host run.
    static func hookEnvironment(
        for call: Call, session: SessionID, cwd: String,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = LoginShellPATH.augment(base)
        if call.agent == .claude { env["CLAUDE_PROJECT_DIR"] = cwd }
        env["NUCLEIC_AGENT_HOOK_PASSTHROUGH"] = "1"
        env["NUCLEIC_SESSION_ID"] = session.rawValue
        return env
    }

    /// The directory a host hook starts in: the event's `cwd` (sandboxes mount worktrees at their
    /// host path, so it names the same directory here) when it exists, else the home directory.
    static func workingDirectory(for call: Call, home: String) -> String {
        var isDirectory: ObjCBool = false
        if let cwd = call.cwd, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
            isDirectory.boolValue
        {
            return cwd
        }
        return home
    }

    /// Run one host hook to completion (or its timeout) with the event's input on stdin. Output is
    /// discarded: nothing is carried back to the agent.
    static func run(_ hook: HostHook, call: Call, session: SessionID, home: String) {
        #if os(Windows)
        _ = (hook, call, session, home)
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", hook.command]
        let cwd = workingDirectory(for: call, home: home)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = hookEnvironment(for: call, session: session, cwd: cwd)
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            hookPassthroughLog.error(
                "agent hook could not start for \(call.event ?? "?", privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }
        // A hook that exits without reading stdin closes the pipe; the write then fails with EPIPE,
        // which is the hook's choice, not an error.
        try? stdin.fileHandleForWriting.write(contentsOf: call.body)
        try? stdin.fileHandleForWriting.close()
        if exited.wait(timeout: .now() + .seconds(hook.timeoutSeconds)) == .timedOut {
            process.terminate()
            hookPassthroughLog.error(
                "agent hook timed out after \(hook.timeoutSeconds)s for \(call.event ?? "?", privacy: .public)"
            )
            return
        }
        if process.terminationStatus != 0 {
            hookPassthroughLog.info(
                "agent hook exited \(process.terminationStatus) for \(call.event ?? "?", privacy: .public)"
            )
        }
        #endif
    }

    // MARK: - Container install (root-owned, seeded once per container)

    /// The guarded command each managed hook runs: nothing unless the run's env enables the relay.
    static func relayCommand(for agent: Agent) -> String {
        "[ -z \"$\(urlEnvKey)\" ] || node \(relayScriptPath) \(agent.rawValue)"
    }

    /// Claude Code's managed settings: one relay hook per event. Tool events match every tool.
    static func claudeManagedSettingsSource() -> String {
        var hooks: [String: JSONValue] = [:]
        for event in Agent.claude.relayedEvents {
            var group: [String: JSONValue] = [
                "hooks": .array([
                    .object([
                        "type": .string("command"),
                        "command": .string(relayCommand(for: .claude)),
                    ])
                ])
            ]
            if matcherField(for: event) != nil { group["matcher"] = .string("*") }
            hooks[event] = .array([.object(group)])
        }
        return JSONValue.object(["hooks": .object(hooks)]).canonicalString()
    }

    /// The relay's hook declarations in Codex's managed-config TOML, appended to the edit gate's
    /// own (`CodexToolGate.managedConfigSource()`), which owns that file.
    static func codexManagedHooksSource() -> String {
        Agent.codex.relayedEvents.map { event in
            let matcher = matcherField(for: event) != nil ? "\nmatcher = \"*\"" : ""
            return """
                [[hooks.\(event)]]\(matcher)
                [[hooks.\(event).hooks]]
                type = "command"
                command = \(tomlString(relayCommand(for: .codex)))
                """
        }.joined(separator: "\n")
    }

    /// The relay. Reads the agent's hook input on stdin and posts it, unchanged, to the host. Never
    /// prints (a `SessionStart`/`UserPromptSubmit` hook's stdout becomes model context) and always
    /// exits 0, so a relay that cannot reach the host never surfaces as a hook error.
    static let relayScriptSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic agent hook relay. See AgentHookPassthrough.relayScriptSource.
        const http = require('http');
        const url = process.env.NUCLEIC_AGENT_HOOK_URL;
        const token = process.env.NUCLEIC_HOOK_TOKEN;
        const agent = process.argv[2] || 'claude';
        const MAX_BYTES = __MAX_BYTES__;

        let raw = '';
        process.stdin.setEncoding('utf8');
        process.stdin.on('data', (chunk) => { raw += chunk; });
        process.stdin.on('error', () => process.exit(0));
        process.stdin.on('end', () => relay(raw));

        // A tool result can be megabytes; the host caps a request. Drop the bulkiest fields, one at
        // a time, until the input fits; an input that still does not fit is not relayed.
        function bounded(text) {
          if (Buffer.byteLength(text) <= MAX_BYTES) return text;
          let input;
          try { input = JSON.parse(text); } catch (e) { return null; }
          for (const key of ['tool_response', 'tool_input', 'last_assistant_message', 'prompt']) {
            if (input && typeof input === 'object' && key in input) {
              input[key] = '[omitted by Nucleic: hook input too large to relay]';
              const smaller = JSON.stringify(input);
              if (Buffer.byteLength(smaller) <= MAX_BYTES) return smaller;
            }
          }
          return null;
        }

        function relay(text) {
          if (!url || !token) return process.exit(0);
          const body = bounded(text || '{}');
          if (body === null) return process.exit(0);
          let target;
          try { target = new URL(url); } catch (e) { return process.exit(0); }
          const payload = Buffer.from(body, 'utf8');
          const req = http.request({
            hostname: target.hostname, port: target.port,
            path: target.pathname || '/agent-hook', method: 'POST',
            headers: {
              'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token,
              'X-Nucleic-Agent': agent, 'Content-Length': payload.length,
            },
            timeout: 3000,
          }, (res) => { res.resume(); res.on('end', () => process.exit(0)); });
          req.on('error', () => process.exit(0));
          req.on('timeout', () => { req.destroy(); process.exit(0); });
          req.end(payload);
        }
        """#

    /// `sh` snippet installing the relay and Claude's managed settings, run as root from the
    /// container seed. Root-owned and read-only to the agent, like the Codex gate: the agent cannot
    /// point the relay elsewhere or rewrite which events reach the host.
    public static func installScript() -> String {
        let relayB64 = base64(relayScriptSource.replacingOccurrences(
            of: "__MAX_BYTES__", with: String(maxRelayBytes)))
        let settingsB64 = base64(claudeManagedSettingsSource())
        return """
            mkdir -p \(CommandInterceptor.libDir) \(claudeManagedSettingsDir) \
            && printf %s \(shellQuote(relayB64)) | base64 -d > \(relayScriptPath) \
            && chown 0:0 \(relayScriptPath) && chmod 0555 \(relayScriptPath) \
            && printf %s \(shellQuote(settingsB64)) | base64 -d > \(claudeManagedSettingsPath) \
            && chown 0:0 \(claudeManagedSettingsPath) && chmod 0644 \(claudeManagedSettingsPath)
            """
    }

    private static func base64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func tomlString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
