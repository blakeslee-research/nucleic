import Foundation
import HydrangeaCore
#if os(Linux)
@_spi(HostSafety) import HydrangeaHostSafety
#endif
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
/// The hook also sees the same *surroundings*. Monitors identify the agent from them: its process
/// (the nearest ancestor named like the CLI) and its terminal (`TERM_PROGRAM`). Each run's hooks
/// therefore run under a ``StandIn``, a live host process named for the agent that lasts as long as
/// the run, with Nucleic as the terminal, so a sandboxed session shows up as an agent running in
/// Nucleic rather than as an orphaned event.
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

        /// What the host stand-in for this agent shows as in `ps`. Contains the CLI's own name, which
        /// is what a hook looking for its agent's process matches on.
        public var standInProcessName: String { "nucleic-\(rawValue)-agent" }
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
    ///
    /// The session home is a directory the container can write, so a settings name in it may be a
    /// link or a special file the container planted. Each file is looked at with `lstat` before it
    /// is read: only a regular file (under real directories) is read, with a no-follow, bounded
    /// read; a link or special file is skipped untouched (the scrub that runs afterwards removes
    /// it) and is never opened.
    ///
    /// `confirm` is called directly before each file's read and directly before each write; when it
    /// answers false the function stops with no further effect and returns false (the caller
    /// refuses the turn). Returns true when every file was handled. The default (nil) never stops.
    @discardableResult
    public static func stripUserHooks(
        fromSessionHome home: String, agent: Agent, confirm: (() -> Bool)? = nil
    ) -> Bool {
        for relative in agent.sessionConfigFiles {
            let path = (home as NSString).appendingPathComponent(relative)
            guard confirm?() ?? true else { return false }
            guard isPlainFile(relative, in: home),
                let data = ClaudeSessionHomeScrub.readRegularFile(atPath: path),
                var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                object.removeValue(forKey: "hooks") != nil,
                let rewritten = try? JSONSerialization.data(
                    withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            else { continue }
            guard confirm?() ?? true else { return false }
            try? rewritten.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return true
    }

    /// Whether `relative` under `home` is a regular file reached through real directories only
    /// (each directory component of `relative` is a directory, not a link), by `lstat`; nothing
    /// is opened.
    private static func isPlainFile(_ relative: String, in home: String) -> Bool {
        var directory = home
        let components = relative.split(separator: "/").map(String.init)
        for component in components.dropLast() {
            directory = (directory as NSString).appendingPathComponent(component)
            var isDirectory: ObjCBool = false
            guard ClaudeSessionHomeScrub.entryKind(atPath: directory) == .other,
                FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { return false }
        }
        return ClaudeSessionHomeScrub.entryKind(
            atPath: (home as NSString).appendingPathComponent(relative)) == .regularFile
    }

    // MARK: - Running host hooks

    /// The process-wide runner the control server's route hands events to.
    public static let runner = Runner()

    /// Runs host hooks one event at a time per session, in the order the events arrived, so a
    /// status hook never sees `Stop` overtake the `PreToolUse` before it. Sessions run in parallel.
    ///
    /// Each session's hooks run under that session's ``StandIn``, a host process that stands for the
    /// sandboxed agent for as long as its run lasts.
    public final class Runner: @unchecked Sendable {
        private let lock = NSLock()
        private var queues: [String: DispatchQueue] = [:]
        private var standIns: [String: StandIn] = [:]
        private let home: String
        private let environment: [String: String]

        public init(
            home: String = NSHomeDirectory(),
            environment: [String: String] = AgentHookPassthrough.standInEnvironment()
        ) {
            self.home = home
            self.environment = environment
        }

        /// Queue `call`'s matching host hooks behind the session's earlier events. Returns at once.
        public func dispatch(_ call: Call, session: SessionID) {
            queue(for: session).async { [self] in
                let hooks = AgentHookPassthrough.hostHooks(for: call.agent, input: call.input, home: home)
                for hook in hooks { run(hook, call: call, session: session) }
            }
        }

        /// The session's run is over: once its queued hooks have run, end its stand-in, so a hook
        /// that looks for the agent's process finds it gone, as it would for a CLI that exited.
        public func endSession(_ session: SessionID) {
            queue(for: session).async { [self] in takeStandIn(session)?.close() }
        }

        /// Run one hook under the session's stand-in, starting it on first use. A stand-in that has
        /// died is replaced once; a hook that still cannot run is dropped.
        private func run(_ hook: HostHook, call: Call, session: SessionID) {
            let request = StandIn.Request(
                command: hook.command, input: call.body,
                cwd: AgentHookPassthrough.workingDirectory(for: call, home: home),
                exports: AgentHookPassthrough.hookExports(for: call, session: session, home: home),
                timeoutSeconds: hook.timeoutSeconds, event: call.event ?? "?")
            for _ in 0..<2 {
                guard let standIn = standIn(for: session, agent: call.agent) else { return }
                if standIn.run(request) { return }
                takeStandIn(session)?.close()
            }
        }

        private func standIn(for session: SessionID, agent: Agent) -> StandIn? {
            lock.lock()
            let existing = standIns[session.rawValue]
            lock.unlock()
            if let existing, existing.agent == agent { return existing }
            existing?.close()
            guard let started = StandIn(agent: agent, home: home, environment: environment)
            else { return nil }
            lock.lock()
            standIns[session.rawValue] = started
            lock.unlock()
            return started
        }

        private func takeStandIn(_ session: SessionID) -> StandIn? {
            lock.lock()
            defer { lock.unlock() }
            return standIns.removeValue(forKey: session.rawValue)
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

    /// The host process that stands for a sandboxed agent while its hooks run.
    ///
    /// A hook run from a terminal learns two things about the agent from its surroundings, and
    /// monitoring tools depend on both: the agent's **process**, found by walking up from the
    /// hook's parent to the first process named like the agent (Top Shelf's hook matches `*claude*` /
    /// `*codex*` in `ps -o comm=`), and its **terminal**, from `TERM_PROGRAM`. A sandboxed agent's
    /// real process lives in the container, where a host pid would mean nothing, so the stand-in
    /// supplies both truthfully for the host:
    ///
    /// - It is a `bash` loop renamed with `exec -a` to ``Agent/standInProcessName`` (`ps` shows that
    ///   name on macOS and Linux), a child of Nucleic, alive from the run's first hook event until
    ///   the run ends (``Runner/endSession(_:)``) or Nucleic exits (its stdin closes). Every hook is
    ///   its descendant, so the ancestor walk lands on it: a live pid whose owning app is Nucleic.
    /// - Its environment names Nucleic as the terminal (``standInEnvironment(base:bundle:)``), so a
    ///   tool that labels or focuses the agent's terminal points at Nucleic.
    ///
    /// Protocol on its pipes, one request at a time: Nucleic writes a request directory's path; the
    /// loop starts `/bin/sh <dir>/hook.sh < <dir>/input.json` in the background, prints
    /// `started <pid>`, waits for it, and prints `done`. Timeouts are Nucleic's: it signals the pid.
    final class StandIn: @unchecked Sendable {
        struct Request {
            let command: String
            let input: Data
            let cwd: String
            let exports: [String: String]
            let timeoutSeconds: Int
            let event: String
        }

        /// The loop the renamed bash runs. Kept to builtins so nothing else shows up as the agent.
        static let loopSource = """
            while IFS= read -r dir; do
              /bin/sh "$dir/hook.sh" < "$dir/input.json" > /dev/null 2>&1 &
              echo "started $!"
              wait "$!" 2>/dev/null
              echo done
            done
            """

        let agent: Agent
        private let process = Process()
        private let requests = Pipe()
        private let replies = Pipe()
        private let lines = LineReader()

        init?(agent: Agent, home: String, environment: [String: String]) {
            #if os(Windows)
            return nil
            #else
            self.agent = agent
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [
                "-c",
                "exec -a \(agent.standInProcessName) /bin/bash -c \(AgentHookPassthrough.shellQuote(Self.loopSource))",
            ]
            process.environment = environment
            process.currentDirectoryURL = URL(fileURLWithPath: home)
            process.standardInput = requests
            process.standardOutput = replies
            process.standardError = FileHandle.nullDevice
            let lines = self.lines
            replies.fileHandleForReading.readabilityHandler = { handle in
                lines.append(handle.availableData)
            }
            do {
                #if os(Linux)
                // The stand-in (and the hooks it starts) would inherit this queue thread's mask with
                // SIGTERM blocked, so the timeout's `kill(child, SIGTERM)` would do nothing.
                try SpawnSignalMask.withEmptyMaskForSpawn { try process.run() }
                #else
                try process.run()
                #endif
            } catch {
                hookPassthroughLog.error(
                    "agent hook stand-in could not start: \(error.localizedDescription, privacy: .public)")
                replies.fileHandleForReading.readabilityHandler = nil
                return nil
            }
            #endif
        }

        var pid: Int32 { process.processIdentifier }

        /// Run one hook to completion (or its timeout). False when the stand-in itself is gone or
        /// wedged, so the caller can replace it; a hook that fails or times out is still `true`.
        func run(_ request: Request) -> Bool {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("nucleic-agent-hooks", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? fm.removeItem(at: dir) }
            do {
                try fm.createDirectory(
                    at: dir, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                // The input can carry the user's prompt, so the directory is the user's alone (0700).
                try request.input.write(to: dir.appendingPathComponent("input.json"))
                try Self.script(for: request).write(
                    to: dir.appendingPathComponent("hook.sh"), atomically: true, encoding: .utf8)
                try requests.fileHandleForWriting.write(contentsOf: Data((dir.path + "\n").utf8))
            } catch {
                // A stand-in that is still running failed on our side (the hook is dropped); one that
                // is not is gone and gets replaced.
                return process.isRunning
            }
            guard let started = lines.next(timeoutSeconds: 5), started.hasPrefix("started "),
                let child = Int32(started.dropFirst("started ".count))
            else { return false }
            if lines.next(timeoutSeconds: request.timeoutSeconds) == nil {
                kill(child, SIGTERM)
                hookPassthroughLog.error(
                    "agent hook timed out after \(request.timeoutSeconds)s for \(request.event, privacy: .public)")
                return lines.next(timeoutSeconds: 5) != nil
            }
            return true
        }

        /// End the stand-in: closing its stdin ends the loop after the hook in flight.
        func close() {
            try? requests.fileHandleForWriting.close()
        }

        /// `hook.sh`: start in the event's directory with the per-event variables, then run the
        /// user's command exactly as written in their settings.
        static func script(for request: Request) -> String {
            let q = AgentHookPassthrough.shellQuote
            var lines = ["cd \(q(request.cwd)) 2>/dev/null || cd \"$HOME\""]
            for (key, value) in request.exports.sorted(by: { $0.key < $1.key }) {
                lines.append("export \(key)=\(q(value))")
            }
            lines.append(request.command)
            return lines.joined(separator: "\n") + "\n"
        }
    }

    /// Lines from a stand-in's stdout, waited for with a deadline.
    final class LineReader: @unchecked Sendable {
        private let lock = NSLock()
        private let available = DispatchSemaphore(value: 0)
        private var buffer = Data()
        private var lines: [String] = []
        private var closed = false

        func append(_ data: Data) {
            lock.lock()
            if data.isEmpty {
                closed = true
            } else {
                buffer.append(data)
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
            }
            lock.unlock()
            available.signal()
        }

        /// The next line, or nil once the stream has closed or `timeoutSeconds` pass without one.
        func next(timeoutSeconds: Int) -> String? {
            let deadline = DispatchTime.now() + .seconds(timeoutSeconds)
            while true {
                lock.lock()
                if !lines.isEmpty {
                    let line = lines.removeFirst()
                    lock.unlock()
                    return line
                }
                let isClosed = closed
                lock.unlock()
                if isClosed || available.wait(timeout: deadline) == .timedOut { return nil }
            }
        }
    }

    /// The stand-in's environment, which every hook inherits: Nucleic's own, with the login-shell
    /// PATH a GUI app lacks, and Nucleic named as the agent's terminal, the way Terminal, iTerm or
    /// VS Code name themselves to a CLI they host (`TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, and the
    /// launching app's `__CFBundleIdentifier`).
    public static func standInEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment, bundle: Bundle = .main
    ) -> [String: String] {
        var env = LoginShellPATH.augment(base)
        let info = bundle.infoDictionary ?? [:]
        env["TERM_PROGRAM"] =
            (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? "Nucleic"
        if let version = info["CFBundleShortVersionString"] as? String {
            env["TERM_PROGRAM_VERSION"] = version
        } else {
            env.removeValue(forKey: "TERM_PROGRAM_VERSION")
        }
        if let identifier = bundle.bundleIdentifier { env["__CFBundleIdentifier"] = identifier }
        env["NUCLEIC_AGENT_HOOK_PASSTHROUGH"] = "1"
        return env
    }

    /// The per-event variables a hook gets on top of the stand-in's environment: what the agent
    /// itself sets for a hook, plus the Nucleic session it belongs to.
    static func hookExports(for call: Call, session: SessionID, home: String) -> [String: String] {
        var exports = ["NUCLEIC_SESSION_ID": session.rawValue]
        if call.agent == .claude {
            exports["CLAUDE_PROJECT_DIR"] = workingDirectory(for: call, home: home)
        }
        return exports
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

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func tomlString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
