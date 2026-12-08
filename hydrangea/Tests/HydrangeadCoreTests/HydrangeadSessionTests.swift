import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#endif

/// D1 slice 4b: the daemon's plugin sessions. The backends are the real plugin backends, built by the
/// daemon's registry over its backend host factory; the agent CLIs they spawn are shell and Python
/// stand-ins in a temporary directory (`executables` in the plugin configuration points at them), so
/// every layer between the control socket and the child process is the production one.
enum FakeAgents {
    /// A temporary directory holding fake CLIs and the logs they write.
    final class Directory {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("hyd-agents-\(UUID().uuidString.prefix(8).lowercased())")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }

        func install(_ name: String, script: String) throws -> String {
            let path = url.appendingPathComponent(name)
            try script.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
            return path.path
        }

        func read(_ name: String) -> String {
            (try? String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }

        func write(_ name: String, _ text: String) throws {
            try text.write(to: url.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    /// `codex exec --json`: one process per turn. Logs its argv, one line per run, and answers
    /// `pong N` for the Nth run; sleeps `delay` seconds first when that file exists.
    static let codexExec = """
        #!/bin/sh
        d=$(dirname "$0")
        echo "$*" >> "$d/args.log"
        n=$(wc -l < "$d/args.log" | tr -d ' ')
        if [ -f "$d/delay" ]; then sleep "$(cat "$d/delay")"; fi
        printf '%s\\n' '{"type":"thread.started","thread_id":"thread-fake-1"}' '{"type":"turn.started"}'
        printf '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"pong %s"}}\\n' "$n"
        printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0}}'
        """

    /// An ACP agent over stdio (JSON-RPC lines): logs each message to `rpc.log`, opens `acp-fake-1`
    /// (or loads it, being a fresh process per turn), and answers the Nth prompt with `acp-pong N`.
    static let acpAgent = """
        #!/usr/bin/env python3
        import json, os, sys
        d = os.path.dirname(os.path.abspath(__file__))

        def send(message):
            sys.stdout.write(json.dumps(message) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            if not line.strip():
                continue
            message = json.loads(line)
            method, mid = message.get("method"), message.get("id")
            with open(d + "/rpc.log", "a") as log:
                log.write(method + " " + json.dumps(message.get("params", {})) + "\\n")
            if mid is None:
                continue
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "acp-fake-1"}})
            elif method == "session/load":
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            elif method == "session/prompt":
                turns = sum(1 for entry in open(d + "/rpc.log") if entry.startswith("session/prompt "))
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "acp-fake-1", "update": {"sessionUpdate": "agent_message_chunk", "messageId": "m%d" % turns, "content": {"type": "text", "text": "acp-pong %d" % turns}}}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
        """

    /// `claude`: logs its argv, asks the leased server's `approve` tool whether `make test` may run
    /// (the call blocks until a control client answers), records the answer, then replays a capture.
    static func claude(fixture: String) -> String {
        """
        #!/bin/sh
        d=$(dirname "$0")
        : > "$d/args"
        prev=""
        for a in "$@"; do
          printf '%s\\n' "$a" >> "$d/args"
          if [ "$prev" = "--mcp-config" ]; then cat "$a" > "$d/mcp.json"; fi
          prev="$a"
        done
        cat > "$d/stdin"
        python3 - "$d" <<'PY'
        import json, sys, urllib.request
        d = sys.argv[1]
        server = list(json.load(open(d + "/mcp.json"))["mcpServers"].values())[0]
        body = {"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "approve", "arguments": {"tool_name": "Bash", "input": {"command": "make test"}}}}
        request = urllib.request.Request(server["url"], data=json.dumps(body).encode(), headers=dict(server.get("headers", {}), **{"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}))
        open(d + "/approve.out", "w").write(urllib.request.urlopen(request, timeout=60).read().decode())
        PY
        cat "\(fixture)"
        """
    }

    static var pythonAvailable: Bool {
        ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"].contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    static func claudeFixture() -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeadCoreTests
            .deletingLastPathComponent()  // Tests
            .appendingPathComponent("HydrangeaPluginClaudeTests/Fixtures/claude/01-simple-turn.ndjson")
            .path
    }
}

extension HydrangeadSessionController {
    /// Read `id`'s events from the start until `count` runs have finished (a `runFinished` each),
    /// waiting up to ten seconds in all.
    func readRuns(_ id: SessionID, runs count: Int) async throws -> [ControlSessionEvent] {
        var cursor: UInt64 = 0
        var all: [ControlSessionEvent] = []
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let page = try await events(
                ControlSessionEventsRequest(sessionID: id, after: cursor, waitSeconds: 2))
            all += page.events
            cursor = page.next
            if all.filter({ $0.event.kind.tag == "runFinished" }).count >= count || page.finished {
                return all
            }
        }
        return all
    }
}

@Suite(.serialized) struct HydrangeadSessionTests {
    static func daemon(
        agents: FakeAgents.Directory, executables: [String: String],
        configure: (inout HydrangeadConfiguration) -> Void = { _ in }
    ) -> (HydrangeadDaemon, HydrangeadConfiguration, String) {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configuration.plugins.executables = executables
        configure(&configuration)
        return (HydrangeadDaemon(configuration: configuration), configuration, root)
    }

    @Test("a codex exec session streams its events, resumes the native session for each follow-up, and stops")
    func codexExecLifecycle() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, _, root) = Self.daemon(agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-exec")

        let started = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "first"),
                workdir: agents.url.path, model: "gpt-fake"))
        #expect(started == id)
        #expect(await controller.list().map(\.state) == [.running])

        var events = try await controller.readRuns(id, runs: 1)
        var tags = events.map(\.event.kind.tag)
        for expected in ["sessionStarted", "assistantText", "turnCompleted", "runFinished"] {
            #expect(tags.contains(expected), "missing \(expected) in \(tags)")
        }
        // Cursors are the daemon's: 1, 2, 3 ... in order, whatever the provider stamped.
        #expect(events.map(\.cursor) == Array(1...UInt64(events.count)))
        #expect(events.allSatisfy { $0.event.sessionID == id && $0.event.backend == .codexExec })
        let first = agents.read("args.log")
        #expect(first.contains("exec --json"))
        #expect(first.contains("-m gpt-fake"))
        #expect(first.contains("first"))
        #expect(!first.contains("resume"))

        // The second turn resumes the provider's session.
        try await controller.send(id, AgentInput(text: "second"))
        events = try await controller.readRuns(id, runs: 2)
        #expect(events.filter { $0.event.kind.tag == "runFinished" }.count == 2)
        let lines = agents.read("args.log").split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[1].contains("resume thread-fake-1"))
        #expect(lines[1].contains("second"))
        let texts = events.compactMap { entry -> String? in
            if case .assistantText(let chunk) = entry.event.kind { return chunk.text }
            return nil
        }
        #expect(texts == ["pong 1", "pong 2"])

        // A read past the last cursor with no wait answers at once with nothing.
        let last = try #require(events.last).cursor
        let idle = try await controller.events(ControlSessionEventsRequest(sessionID: id, after: last))
        #expect(idle.events.isEmpty && idle.next == last && !idle.finished && idle.missed == nil)

        // Stop finishes the session and the log; the events stay readable.
        #expect(await controller.stop(id))
        #expect(await controller.stop(id) == false)
        let done = try await controller.events(ControlSessionEventsRequest(sessionID: id, after: last))
        #expect(done.finished && done.events.isEmpty && done.next == last)
        #expect(await controller.list().map(\.state) == [.finished])
        do {
            try await controller.send(id, AgentInput(text: "gone"))
            Issue.record("input to a stopped session succeeded")
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }
        tags = try await controller.readRuns(id, runs: 2).map(\.event.kind.tag)
        #expect(tags.filter { $0 == "runFinished" }.count == 2)
    }

    @Test(
        "an approval a Claude backend raises through the leased server is answered over the control verbs",
        .enabled(if: FakeAgents.pythonAvailable))
    func claudeApprovalRoundTrip() async throws {
        let agents = try FakeAgents.Directory()
        let claude = try agents.install(
            "claude", script: FakeAgents.claude(fixture: FakeAgents.claudeFixture()))
        setenv("CLAUDE_CONFIG_DIR", agents.url.path, 1)
        defer { unsetenv("CLAUDE_CONFIG_DIR") }
        let (daemon, configuration, root) = Self.daemon(
            agents: agents, executables: ["claudeCode": claude])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }

        let id = try await client.startSession(
            ControlSessionStart(
                backend: .claudeCode, input: AgentInput(text: "run the tests"),
                workdir: agents.url.path))
        // The fake blocks in the leased server's `approve` tool: the card is on the control socket.
        #expect(await HydrangeadDaemonTests.eventually { ((try? await client.approvals()) ?? []).count == 1 })
        let card = try #require(try await client.approvals().first)
        #expect(card.sessionID == id)
        #expect(card.toolName == "Bash")
        #expect(try await client.resolveApproval(card.id, .allow()) == .resolved)

        var cursor: UInt64 = 0
        var tags: [String] = []
        for _ in 0..<20 where !tags.contains("runFinished") {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2)
            tags += page.events.map(\.event.kind.tag)
            cursor = page.next
        }
        #expect(tags.contains("runFinished"))
        #expect(agents.read("approve.out").contains("allow"))
        // Claude derives its permission tool from the lease: the daemon's server name, `approve`.
        let args = agents.read("args").split(separator: "\n").map(String.init)
        let flag = try #require(args.firstIndex(of: "--permission-prompt-tool"))
        #expect(args[flag + 1] == "mcp__\(configuration.toolEndpoint.serverName)__approve")
        #expect(try await client.stopSession(id))
    }

    @Test("the credential port reads provider keys from the rooted secrets directory, and nowhere else")
    func credentials() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-secrets-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("sk-test-1\n".utf8).write(
            to: directory.appendingPathComponent("credential.\(CredentialKind.openAIAPIKey.rawValue)"))
        let port = HydrangeadCredentialPort(directory: directory)
        #expect(await port.secret(.openAIAPIKey) == "sk-test-1")
        #expect(await port.secret(.anthropicAPIKey) == nil)
        #expect(try await port.agentEnvironment(for: .codexExec, placement: .host) == ["OPENAI_API_KEY": "sk-test-1"])
        #expect(try await port.agentEnvironment(for: .claudeCode, placement: .host).isEmpty)
        #expect(await port.freshAccessToken(.claudeOAuth) == nil)
        let none = HydrangeadCredentialPort()
        #expect(await none.secret(.openAIAPIKey) == nil)
        // The configuration's directory is the node's rooted persistence layout.
        let configuration = HydrangeadConfiguration(stateDirectory: "/var/lib/x")
        #expect(configuration.secretsDirectory.path == "/var/lib/x/node/hydrangea/secrets")
    }
}
