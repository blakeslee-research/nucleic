import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

/// The agent hook passthrough (`AgentHookPassthrough`): a sandboxed agent's hook events reach the
/// host, which runs the user's own `~/.claude` / `~/.codex` command hooks with the same input. The
/// Top Shelf shapes below are what Bartender's installer writes (`<script> <State> # notchbar-…`).
@Suite struct AgentHookPassthroughTests {
    private func temporaryHome() throws -> String {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-hooks-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(
            atPath: home + "/.claude", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: home + "/.codex", withIntermediateDirectories: true)
        return home
    }

    private func write(_ text: String, to path: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    // MARK: - Host configuration

    @Test func readsTopShelfShapedClaudeHooksForTheirEvents() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try write(
            #"""
            {"model":"opus","hooks":{
              "UserPromptSubmit":[{"hooks":[{"type":"command","command":"/x/hook.sh Working # notchbar-agents-claude-hook"}]}],
              "PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"/x/hook.sh Auto # notchbar-agents-claude-hook","timeout":5}]}],
              "Stop":[{"hooks":[{"type":"http","url":"http://127.0.0.1:1/x"},{"type":"command","command":"/x/hook.sh Idle"}]}]
            }}
            """#, to: home + "/.claude/settings.json")
        try write(
            #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"say done","timeout":99999}]}]}}"#,
            to: home + "/.claude/settings.local.json")

        let prompt: JSONValue = ["hook_event_name": "UserPromptSubmit", "prompt": "hi"]
        #expect(
            AgentHookPassthrough.hostHooks(for: .claude, input: prompt, home: home).map(\.command)
                == ["/x/hook.sh Working # notchbar-agents-claude-hook"])
        let tool: JSONValue = ["hook_event_name": "PreToolUse", "tool_name": "Bash"]
        #expect(
            AgentHookPassthrough.hostHooks(for: .claude, input: tool, home: home)
                == [.init(command: "/x/hook.sh Auto # notchbar-agents-claude-hook", timeoutSeconds: 5)])
        // http hooks are skipped; settings.local.json follows settings.json; timeouts are clamped.
        let stop: JSONValue = ["hook_event_name": "Stop"]
        #expect(
            AgentHookPassthrough.hostHooks(for: .claude, input: stop, home: home)
                == [
                    .init(command: "/x/hook.sh Idle", timeoutSeconds: AgentHookPassthrough.defaultTimeoutSeconds),
                    .init(command: "say done", timeoutSeconds: AgentHookPassthrough.maxTimeoutSeconds),
                ])
        // Codex reads its own file, and nothing here configures it.
        #expect(AgentHookPassthrough.hostHooks(for: .codex, input: stop, home: home).isEmpty)
        #expect(AgentHookPassthrough.hostHooks(for: .claude, input: ["x": 1], home: home).isEmpty)
    }

    @Test func readsCodexHooksJSON() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try write(
            #"{"hooks":{"PostToolUse":[{"matcher":"apply_patch|Bash","hooks":[{"type":"command","command":"/x/codex-hook.sh"}]}]}}"#,
            to: home + "/.codex/hooks.json")
        let bash: JSONValue = ["hook_event_name": "PostToolUse", "tool_name": "Bash"]
        let view: JSONValue = ["hook_event_name": "PostToolUse", "tool_name": "view_image"]
        #expect(AgentHookPassthrough.hostHooks(for: .codex, input: bash, home: home).count == 1)
        #expect(AgentHookPassthrough.hostHooks(for: .codex, input: view, home: home).isEmpty)
    }

    @Test func matchersFollowClaudeSemantics() {
        #expect(AgentHookPassthrough.matches(nil, "Bash"))
        #expect(AgentHookPassthrough.matches("", "Bash"))
        #expect(AgentHookPassthrough.matches("*", "Bash"))
        #expect(AgentHookPassthrough.matches("Bash", "Bash"))
        #expect(!AgentHookPassthrough.matches("Bash", "BashOutput"))
        #expect(AgentHookPassthrough.matches("Edit|Write", "Write"))
        #expect(AgentHookPassthrough.matches("mcp__memory__.*", "mcp__memory__read"))
        #expect(!AgentHookPassthrough.matches("Notebook.*", "MyNotebookEdit"))
        // An event without a matcher field runs every group.
        #expect(AgentHookPassthrough.matches("Bash", nil))
        #expect(
            AgentHookPassthrough.matcherSubject(
                event: "SessionStart", input: ["source": "resume"]) == "resume")
        #expect(AgentHookPassthrough.matcherSubject(event: "Stop", input: ["x": "y"]) == nil)
    }

    // MARK: - Session homes

    @Test func strippingRemovesOnlyTheHooksKey() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try write(
            #"{"model":"opus","hooks":{"Stop":[]}}"#, to: home + "/settings.json")
        try write(#"{"env":{"A":"1"}}"#, to: home + "/settings.local.json")
        AgentHookPassthrough.stripUserHooks(fromSessionHome: home, agent: .claude)
        let settings = try JSONValue(
            parsing: String(contentsOfFile: home + "/settings.json", encoding: .utf8))
        #expect(settings == ["model": "opus"])
        // A file with no hooks is left byte-for-byte alone.
        #expect(
            try String(contentsOfFile: home + "/settings.local.json", encoding: .utf8)
                == #"{"env":{"A":"1"}}"#)

        try write(#"{"hooks":{"Stop":[]}}"#, to: home + "/.codex/hooks.json")
        AgentHookPassthrough.stripUserHooks(fromSessionHome: home, agent: .codex)
        #expect(
            try JSONValue(parsing: String(contentsOfFile: home + "/.codex/hooks.json", encoding: .utf8))
                == .object([:]))
    }

    // MARK: - Container install

    @Test func claudeManagedSettingsRelayEveryEventBehindTheEnvGuard() throws {
        let settings = try JSONValue(parsing: AgentHookPassthrough.claudeManagedSettingsSource())
        let hooks = try #require(settings["hooks"]?.objectValue)
        #expect(Set(hooks.keys) == Set(AgentHookPassthrough.Agent.claude.relayedEvents))
        let command = "[ -z \"$NUCLEIC_AGENT_HOOK_URL\" ] || node /usr/local/lib/nucleic/agent-hook-relay.js claude"
        for (event, groups) in hooks {
            let group = try #require(groups.arrayValue?.first)
            #expect(group["hooks"]?.arrayValue?.first?["command"]?.stringValue == command)
            #expect(
                (group["matcher"]?.stringValue == "*")
                    == (AgentHookPassthrough.matcherField(for: event) != nil))
        }
    }

    @Test func codexManagedConfigCarriesTheGateAndTheRelay() {
        let toml = CodexToolGate.managedConfigSource()
        #expect(toml.contains("command = \"node \(CodexToolGate.hookScriptPath)\""))
        for event in AgentHookPassthrough.Agent.codex.relayedEvents {
            #expect(toml.contains("[[hooks.\(event)]]"))
        }
        #expect(toml.contains(
            #"command = "[ -z \"$NUCLEIC_AGENT_HOOK_URL\" ] || node /usr/local/lib/nucleic/agent-hook-relay.js codex""#))
    }

    @Test func installScriptIsRootOwnedAndSeeded() async throws {
        let script = AgentHookPassthrough.installScript()
        #expect(script.contains("chown 0:0 \(AgentHookPassthrough.relayScriptPath)"))
        #expect(script.contains("chmod 0555 \(AgentHookPassthrough.relayScriptPath)"))
        #expect(script.contains("chown 0:0 \(AgentHookPassthrough.claudeManagedSettingsPath)"))
        #expect(!AgentHookPassthrough.relayScriptSource.contains("process.stdout"))

        let suite = "AgentHookPassthroughTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        await ContainerServiceSettings.withDefaults(store) {
            let spec = ContainerSpec(
                name: "nucleic-abcdef12", image: "img", mounts: [], workdir: "/w", env: [:],
                idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h",
                installGitInterceptor: true, runAsUID: 502, runAsGID: 20)
            #expect(NucleicWorkspaceProvisioner().seed(for: spec).script.contains(script))
        }
    }

    @Test func hookEnvNamesTheRouteOnlyWhenEnabled() {
        let off = CommandInterceptor.hookEnv(
            host: "127.0.0.1", port: 9099, token: "t", sessionID: SessionID(rawValue: "s"),
            commandTracing: false)
        #expect(off[AgentHookPassthrough.urlEnvKey] == nil)
        let on = CommandInterceptor.hookEnv(
            host: "127.0.0.1", port: 9099, token: "t", sessionID: SessionID(rawValue: "s"),
            commandTracing: false, agentHookPassthrough: true)
        #expect(on[AgentHookPassthrough.urlEnvKey] == "http://127.0.0.1:9099/agent-hook")
    }

    // MARK: - End to end

    /// The control-server route hands a relayed event to its handler, and the runner runs the
    /// user's hook with the agent's input on stdin, in arrival order.
    @Test func relayedEventsRunHostHooksInOrder() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let log = home + "/events.log"
        try write(
            #"""
            {"hooks":{
              "UserPromptSubmit":[{"hooks":[{"type":"command","command":"cat >> '\#(log)'; echo >> '\#(log)'"}]}],
              "Stop":[{"hooks":[{"type":"command","command":"sleep 0.2; printf 'stop:%s\\n' \"$NUCLEIC_AGENT_HOOK_PASSTHROUGH\" >> '\#(log)'"}]}],
              "SessionEnd":[{"hooks":[{"type":"command","command":"echo end >> '\#(log)'"}]}]
            }}
            """#, to: home + "/.claude/settings.json")

        let runner = AgentHookPassthrough.Runner(home: home)
        let server = MCPApprovalServer()
        let port = try await server.start(host: "127.0.0.1")
        defer { Task { await server.stop() } }
        await server.registerAgentHook(token: "tok") { call in
            runner.dispatch(call, session: SessionID(rawValue: "s1"))
        }
        func post(_ body: String, token: String, agent: String = "claude") async throws -> Int? {
            var request = URLRequest(
                url: URL(string: "http://127.0.0.1:\(port)\(AgentHookPassthrough.eventPath)")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(agent, forHTTPHeaderField: "X-Nucleic-Agent")
            request.httpBody = Data(body.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode
        }
        let prompt = #"{"hook_event_name":"UserPromptSubmit","session_id":"abc","prompt":"hi"}"#
        #expect(try await post(prompt, token: "wrong") == 401)
        #expect(try await post(prompt, token: "tok") == 202)
        #expect(try await post(#"{"hook_event_name":"Stop"}"#, token: "tok") == 202)
        #expect(try await post(#"{"hook_event_name":"SessionEnd"}"#, token: "tok") == 202)
        // Not a hook input, or an unknown agent: accepted and dropped.
        #expect(try await post("not json", token: "tok") == 202)
        #expect(try await post(prompt, token: "tok", agent: "grok") == 202)

        var text = ""
        for _ in 0..<100 {
            text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            if text.contains("end") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(text == prompt + "\nstop:1\nend\n")
    }

    /// A hook finds its agent the way Top Shelf's does: walk up from `$PPID` to the first process
    /// whose `ps -o comm=` matches `*claude*`, and read the terminal from `TERM_PROGRAM`. Under the
    /// passthrough that is the session's live stand-in, a child of this process, and Nucleic; and the
    /// stand-in is gone once the run ends.
    @Test func hooksSeeALiveAgentProcessAndNucleicAsTheTerminal() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let log = home + "/identity.log"
        // Top Shelf's find_agent_pid, verbatim but for the output line.
        let walk = """
            pid=$PPID; found=; max=6
            while [ "$max" -gt 0 ] && [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
              name=$(ps -o comm= -p "$pid" 2>/dev/null)
              case "$name" in *claude*|*Claude*) found=$pid; break ;; esac
              pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
              max=$((max - 1))
            done
            echo "$found|$TERM_PROGRAM|$NUCLEIC_SESSION_ID" >> '\(log)'
            """
        let settings: [String: Any] = [
            "hooks": ["Stop": [["hooks": [["type": "command", "command": walk]]]]]
        ]
        try JSONSerialization.data(withJSONObject: settings)
            .write(to: URL(fileURLWithPath: home + "/.claude/settings.json"))

        let runner = AgentHookPassthrough.Runner(
            home: home, environment: ["PATH": "/usr/bin:/bin", "TERM_PROGRAM": "Nucleic Test"])
        let session = SessionID(rawValue: "s-identity")
        let stop: JSONValue = ["hook_event_name": "Stop", "session_id": "abc"]
        runner.dispatch(
            .init(agent: .claude, input: stop, body: Data(stop.canonicalString().utf8)),
            session: session)

        var line = ""
        for _ in 0..<100 {
            line = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        #expect(fields.count == 3)
        let pid = try #require(Int32(fields.first ?? ""))
        #expect(fields.dropFirst().first == "Nucleic Test")
        #expect(fields.last == "s-identity")
        #expect(kill(pid, 0) == 0)

        runner.endSession(session)
        var alive = true
        for _ in 0..<100 where alive {
            try await Task.sleep(nanoseconds: 50_000_000)
            alive = kill(pid, 0) == 0
        }
        #expect(!alive)
    }

    @Test func standInEnvironmentNamesTheAppAsTheTerminal() {
        let env = AgentHookPassthrough.standInEnvironment(
            base: ["PATH": "/usr/bin:/bin", "TERM_PROGRAM": "iTerm.app", "TERM_PROGRAM_VERSION": "3.5"])
        // Whatever terminal Nucleic itself was launched from, the agent's terminal is Nucleic.
        #expect(env["TERM_PROGRAM"] != "iTerm.app")
        #expect(env["TERM_PROGRAM"]?.isEmpty == false)
        #expect(env["TERM_PROGRAM_VERSION"] != "3.5")
        #expect(env["NUCLEIC_AGENT_HOOK_PASSTHROUGH"] == "1")
    }
}
