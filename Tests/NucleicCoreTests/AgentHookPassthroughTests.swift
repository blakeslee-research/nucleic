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

    // MARK: - Stripping under a home the container can write (E1, round 3)

    /// A confirm closure that answers true except at its `failing`-th call (1-based; nil: never
    /// fails), counting its calls.
    private final class ConfirmCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let failing: Int?
        init(failing: Int?) { self.failing = failing }
        func confirm() -> Bool {
            lock.withLock {
                calls += 1
                return calls != failing
            }
        }
        var count: Int { lock.withLock { calls } }
    }

    private static let withHooks = #"{"model":"opus","hooks":{"Stop":[]}}"#

    private func hasHooks(_ path: String) throws -> Bool {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        return (object as? [String: Any])?["hooks"] != nil
    }

    #if !os(Windows)
    @Test func aLinkIsSkippedUntouchedAndTheOtherFileIsStillStripped() throws {
        let home = try temporaryHome()
        let elsewhere = try temporaryHome()
        defer {
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: elsewhere)
        }
        let sentinel = "SENT-host-settings-\(UUID().uuidString)"
        let target = elsewhere + "/host-settings.json"
        try write(#"{"env":{"K":"\#(sentinel)"},"hooks":{"Stop":[]}}"#, to: target)
        let before = try Data(contentsOf: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(
            atPath: home + "/settings.json", withDestinationPath: target)
        try write(Self.withHooks, to: home + "/settings.local.json")

        #expect(AgentHookPassthrough.stripUserHooks(fromSessionHome: home, agent: .claude))

        // The target is byte-identical and the link is left for the scrub that runs afterwards.
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == before)
        #expect(ClaudeSessionHomeScrub.entryKind(atPath: home + "/settings.json") == .symlink)
        #expect(try !hasHooks(home + "/settings.local.json"))
    }

    @Test func aLinkedCodexDirectoryIsNeverReadThrough() throws {
        let home = try temporaryHome()
        let elsewhere = try temporaryHome()
        defer {
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: elsewhere)
        }
        // `.codex` itself is a link to a directory of the host's, holding a hooks file.
        try FileManager.default.removeItem(atPath: home + "/.codex")
        let target = elsewhere + "/hooks.json"
        try write(Self.withHooks, to: target)
        let before = try Data(contentsOf: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(
            atPath: home + "/.codex", withDestinationPath: elsewhere)

        #expect(AgentHookPassthrough.stripUserHooks(fromSessionHome: home, agent: .codex))

        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == before)
        #expect(ClaudeSessionHomeScrub.entryKind(atPath: home + "/.codex") == .symlink)
    }

    #endif

    @Test("A confirm that answers false stops the strip with no further effect: before the first read, before the first write, before the second file's read; the call reports it did not complete")
    func aFailedConfirmStopsTheStrip() throws {
        // The calls of a run that is never refused: read and write of each of the two files.
        let counted = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: counted) }
        try write(Self.withHooks, to: counted + "/settings.json")
        try write(Self.withHooks, to: counted + "/settings.local.json")
        let all = ConfirmCounter(failing: nil)
        #expect(AgentHookPassthrough.stripUserHooks(
            fromSessionHome: counted, agent: .claude, confirm: all.confirm))
        #expect(all.count == 4)

        for failing in 1...4 {
            let home = try temporaryHome()
            defer { try? FileManager.default.removeItem(atPath: home) }
            try write(Self.withHooks, to: home + "/settings.json")
            try write(Self.withHooks, to: home + "/settings.local.json")
            let stopper = ConfirmCounter(failing: failing)

            let completed = AgentHookPassthrough.stripUserHooks(
                fromSessionHome: home, agent: .claude, confirm: stopper.confirm)

            #expect(!completed, "failing at \(failing)")
            #expect(stopper.count == failing, "failing at \(failing)")
            // The first file is rewritten only once its write was confirmed (the second check); the
            // second file is never touched, because its own checks come after.
            #expect(try hasHooks(home + "/settings.json") == (failing <= 2), "failing at \(failing)")
            #expect(try hasHooks(home + "/settings.local.json"), "failing at \(failing)")
        }
    }
}
