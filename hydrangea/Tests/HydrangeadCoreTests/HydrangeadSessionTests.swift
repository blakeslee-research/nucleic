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

    @Test("the registry's real factories build all ten ids, each for its own id")
    func realFactories() throws {
        let (daemon, _, root) = Self.daemon(agents: try FakeAgents.Directory(), executables: [:])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let registry = daemon.plugins
        #expect(registry.plugins.map(\.name) == ["claude", "codex", "grok", "acp"])
        #expect(registry.plugins.allSatisfy { $0.runnable })
        #expect(registry.installed.count == 10)
        #expect(registry.pending.isEmpty)
        let session = SessionID(rawValue: "S-factories")
        for id in HydrangeadPluginRegistry.allBackends {
            #expect(registry.availability(id) == .installed(plugin: registry.claims[id]!.manifest.name))
            // The ACP profiles share one backend type; the other three plugins are checked below.
            _ = try registry.bound(to: session).makeBackend(id)
        }
        // Codex serves two backends, picked by id.
        #expect(type(of: try registry.makeBackend(.codexExec)).id == .codexExec)
        #expect(type(of: try registry.makeBackend(.codex)).id == .codex)
        #expect(type(of: try registry.makeBackend(.claudeCode)).id == .claudeCode)
        #expect(type(of: try registry.makeBackend(.grok)).id == .grok)
        #expect(registry.report.allSatisfy { if case .installed = $0.1 { return true } else { return false } })
    }

    @Test("an unlinked id still answers notInstalled, and the check report shows the plugins installed")
    func notInstalledAndCheck() async throws {
        let (daemon, _, root) = Self.daemon(agents: try FakeAgents.Directory(), executables: [:])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let text = await daemon.check().rendered()
        #expect(text.contains("linked claude: serves [claudeCode], installed"))
        #expect(text.contains("linked codex: serves [codex, codexExec], installed"))
        #expect(text.contains("linked grok: serves [grok], installed"))
        #expect(text.contains("linked acp: serves [opencode, openclaw, hermes, cursorAgent, antigravity, acp], installed"))
        #expect(text.contains("claudeCode: installed (claude)"))
        #expect(text.contains("acp: installed (acp)"))
        #expect(!text.contains("is not installed on this host"))

        let unlinked = HydrangeadDaemon(
            configuration: HydrangeadDaemonTests.temporaryConfiguration().0,
            plugins: .unlinked())
        await #expect(throws: ControlError.notInstalled(.grok, session: SessionID(rawValue: "S-1"))) {
            _ = try await unlinked.sessionController.start(
                ControlSessionStart(sessionID: SessionID(rawValue: "S-1"), backend: .grok))
        }
        #expect(await unlinked.check().rendered().contains("grok: grok is not installed on this host"))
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

    @Test("input sent while a turn runs is queued and runs after it, in order")
    func queuedInputs() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        try agents.write("delay", "0.4")
        let (daemon, _, root) = Self.daemon(agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-queue")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "one"),
                workdir: agents.url.path))
        try await controller.send(id, AgentInput(text: "two"))
        try await controller.send(id, AgentInput(text: "three"))
        let events = try await controller.readRuns(id, runs: 3)
        #expect(events.filter { $0.event.kind.tag == "runFinished" }.count == 3)
        let lines = agents.read("args.log").split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].contains("one") && !lines[0].contains("resume"))
        #expect(lines[1].contains("resume thread-fake-1") && lines[1].contains("two"))
        #expect(lines[2].contains("resume thread-fake-1") && lines[2].contains("three"))
        _ = await controller.stop(id)
    }

    @Test("an idle start waits for its first input; bad requests are refused with invalidRequest")
    func idleStartAndRefusals() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, _, root) = Self.daemon(agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-idle")
        _ = try await controller.start(
            ControlSessionStart(sessionID: id, backend: .codexExec, workdir: agents.url.path))
        #expect(agents.read("args.log").isEmpty)
        #expect(try await controller.events(ControlSessionEventsRequest(sessionID: id)).events.isEmpty)
        try await controller.send(id, AgentInput(text: "now"))
        let events = try await controller.readRuns(id, runs: 1)
        #expect(events.contains { $0.event.kind.tag == "runFinished" })
        #expect(!agents.read("args.log").contains("resume"))

        func refused(_ body: () async throws -> Void, _ message: String) async {
            do {
                try await body()
                Issue.record("not refused: \(message)")
            } catch let error as ControlError {
                #expect(error.code == .invalidRequest, "\(message): \(error)")
            } catch {
                Issue.record("\(message): \(error)")
            }
        }
        await refused(
            { _ = try await controller.start(ControlSessionStart(sessionID: id, backend: .codexExec)) },
            "a duplicate id")
        await refused(
            {
                _ = try await controller.start(
                    ControlSessionStart(
                        sessionID: SessionID(rawValue: "S-nodir"), backend: .codexExec,
                        workdir: agents.url.path + "/missing"))
            }, "a missing working directory")
        await refused(
            {
                try await controller.send(
                    id,
                    AgentInput(parts: [
                        .attachment(WireAttachment(filename: "a.txt", data: Data([1])))
                    ]))
            }, "an attachment")
        _ = await controller.stop(id)
        await #expect(throws: ControlError.self) {
            _ = try await controller.events(
                ControlSessionEventsRequest(sessionID: SessionID(rawValue: "S-unknown")))
        }
    }

    @Test("a read waits for the next event and a stop releases it; a backlog smaller than the log reads on from disk")
    func waitingAndBacklog() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        try agents.write("delay", "0.5")
        let (daemon, _, root) = Self.daemon(
            agents: agents, executables: ["codexExec": codex],
            configure: { $0.sessions.eventBacklog = 2 })
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-wait")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "slow"),
                workdir: agents.url.path))
        // Nothing has been filed yet (the fake sleeps first): the read parks, then returns the
        // events that arrived, well before its 30 s limit.
        let began = Date()
        let page = try await controller.events(
            ControlSessionEventsRequest(sessionID: id, after: 0, waitSeconds: 30))
        #expect(!page.events.isEmpty)
        #expect(Date().timeIntervalSince(began) < 10)

        _ = try await controller.readRuns(id, runs: 1)
        let all = try await controller.events(ControlSessionEventsRequest(sessionID: id, after: 0))
        // The in-memory ring holds two, but the stored transcript serves the rest: nothing missed.
        #expect(all.events.count > 2, "the transcript on disk reaches past the ring")
        #expect(all.missed == nil)
        #expect(all.events.map(\.cursor) == Array(1...UInt64(all.events.count)))
        #expect(all.events.last?.event.kind.tag == "runFinished")

        // A reader parked on a quiet session is released by the stop with finished set.
        let parked = Task {
            try await controller.events(
                ControlSessionEventsRequest(
                    sessionID: id, after: all.next, waitSeconds: 30))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await controller.stop(id))
        let released = try await parked.value
        #expect(released.finished && released.events.isEmpty)
    }

    @Test("over the control socket: welcome lists sessionEvents, a client starts, reads, feeds and stops a session")
    func controlSocketEndToEnd() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, configuration, root) = Self.daemon(
            agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        #expect(client.welcome.verbs.contains("sessionEvents"))
        let status = try await client.status()
        #expect(status.plugins.count == 10)  // one per BackendID, Antigravity included
        #expect(status.plugins.allSatisfy { $0.availability == .installed })

        let id = try await client.startSession(
            ControlSessionStart(
                backend: .codexExec, input: AgentInput(text: "ping"), workdir: agents.url.path))
        var cursor: UInt64 = 0
        var tags: [String] = []
        for _ in 0..<20 where !tags.contains("runFinished") {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2)
            tags += page.events.map(\.event.kind.tag)
            cursor = page.next
        }
        #expect(tags.contains("assistantText") && tags.contains("runFinished"))
        try await client.sendInput(id, AgentInput(text: "again"))
        var finishedTurns = 1
        for _ in 0..<20 where finishedTurns < 2 {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2)
            finishedTurns += page.events.filter { $0.event.kind.tag == "runFinished" }.count
            cursor = page.next
        }
        #expect(finishedTurns == 2)
        #expect(try await client.sessions().map(\.state) == [.running])
        #expect(try await client.stopSession(id))
        let last = try await client.sessionEvents(id, after: cursor)
        #expect(last.finished)
        #expect(try await client.sessions().map(\.state) == [.finished])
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

    @Test(
        "an ACP session leases the daemon's tool server for its host run, resumes by session/load, and stops",
        .enabled(if: FakeAgents.pythonAvailable))
    func acpLifecycle() async throws {
        let agents = try FakeAgents.Directory()
        let opencode = try agents.install("opencode", script: FakeAgents.acpAgent)
        let (daemon, configuration, root) = Self.daemon(
            agents: agents, executables: ["opencode": opencode])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-acp")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .opencode, input: AgentInput(text: "hello acp"),
                workdir: agents.url.path))
        var events = try await controller.readRuns(id, runs: 1)
        func texts(_ events: [ControlSessionEvent]) -> [String] {
            events.compactMap { entry in
                if case .assistantText(let chunk) = entry.event.kind { return chunk.text }
                return nil
            }
        }
        #expect(texts(events) == ["acp-pong 1"])
        #expect(
            events.contains {
                if case .sessionStarted(let started) = $0.event.kind {
                    return started.backendSessionID == "acp-fake-1"
                }
                return false
            })
        // The host run leased the daemon's tool server: the agent was told the server by name.
        let log = agents.read("rpc.log")
        #expect(log.contains("session/new"))
        #expect(log.contains("\"\(configuration.toolEndpoint.serverName)\""))

        try await controller.send(id, AgentInput(text: "again"))
        events = try await controller.readRuns(id, runs: 2)
        #expect(texts(events) == ["acp-pong 1", "acp-pong 2"])
        #expect(agents.read("rpc.log").contains("session/load"))
        #expect(await controller.stop(id))
        #expect(await daemon.toolServer.activeLeaseCount == 0)
    }

    @Test("a stopped daemon ends the agents it runs and leaves the sessions resumable, not finished")
    func daemonStopEndsSessions() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, _, root) = Self.daemon(agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        let id = SessionID(rawValue: "S-down")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(sessionID: id, backend: .codexExec, workdir: agents.url.path))
        await daemon.stop()
        #expect(await daemon.sessionController.list().map(\.state) == [.resumable])
        #expect(await daemon.toolServer.activeLeaseCount == 0)
        // Input to a daemon that is down is refused plainly; stopping the session finishes it.
        do {
            try await daemon.sessionController.send(id, AgentInput(text: "late"))
            Issue.record("input to a stopped daemon succeeded")
        } catch let error as ControlError {
            #expect(error.code == .failed && error.message.contains("resumable"))
        }
        #expect(await daemon.sessionController.stop(id))
        #expect(await daemon.sessionController.list().map(\.state) == [.finished])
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

@Suite struct HydrangeadPluginConfigurationTests {
    @Test("the plugin host data reads from the configuration file, and bad entries are refused")
    func fromFile() throws {
        let configuration = try HydrangeadConfigurationTests.decode(
            #"{"version":1,"sessions":{"eventBacklog":10},"plugins":{"executables":{"codexExec":"/opt/codex"},"acp":{"executable":"my-agent","arguments":"--stdio"}}}"#)
        #expect(configuration.sessions.eventBacklog == 10)
        #expect(configuration.plugins.executables == ["codexExec": "/opt/codex"])
        #expect(configuration.plugins.acp == .init(executable: "my-agent", arguments: "--stdio"))
        let defaults = try HydrangeadConfigurationTests.decode(#"{"version":1}"#)
        #expect(defaults.plugins == HydrangeadConfiguration.Plugins())
        #expect(defaults.sessions.eventBacklog == 2048)
        #expect(throws: HydrangeadConfigurationError.self) {
            _ = try HydrangeadConfigurationTests.decode(
                #"{"version":1,"plugins":{"executables":{"nonsense":"/x"}}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.self) {
            _ = try HydrangeadConfigurationTests.decode(#"{"version":1,"sessions":{"eventBacklog":0}}"#)
        }
    }
}

/// The daemon's core carries no product vocabulary: the stems the purity gate looks for
/// (`tools/hydrangea-purity`), and the brand word the plugins are held to, appear in no identifier
/// or string literal under `Sources/HydrangeadCore` or `Sources/hydrangead`. Comments are skipped,
/// as the gate skips them. The one allowance is the pair of delegate requirements the SDK itself
/// spells (`setSessionAutoShip`, `setSessionShipBranch`), which the gate baselines as MIGRATE.
@Suite struct HydrangeadPurityTests {
    static let stems = [
        "nucleic", "nvrsion", "autoship", "shipbranch", "orchestra", "routedlevel",
        "routedpurpose", "knowledgegraph", "obsidian", "misroute", "buildrun",
        "pullrequestsuggestion", "contextswitch",
    ]
    static let allowedIdentifiers = ["setSessionAutoShip", "setSessionShipBranch"]

    static let sources: [URL] = {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // package root
        var files: [URL] = []
        for directory in ["Sources/HydrangeadCore", "Sources/hydrangead"] {
            let root = package.appendingPathComponent(directory)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" { files.append(url) }
        }
        return files
    }()

    /// `line` without a trailing `//` comment (outside a string literal) and with block-comment
    /// lines dropped.
    static func code(of line: String, inBlock: inout Bool) -> String {
        var result = ""
        var index = line.startIndex
        var inString = false
        while index < line.endIndex {
            let rest = line[index...]
            if inBlock {
                if rest.hasPrefix("*/") {
                    inBlock = false
                    index = line.index(index, offsetBy: 2)
                } else {
                    index = line.index(after: index)
                }
                continue
            }
            if !inString, rest.hasPrefix("//") { break }
            if !inString, rest.hasPrefix("/*") {
                inBlock = true
                index = line.index(index, offsetBy: 2)
                continue
            }
            let character = line[index]
            if character == "\\", inString, line.index(after: index) < line.endIndex {
                result.append(character)
                index = line.index(after: index)
                result.append(line[index])
                index = line.index(after: index)
                continue
            }
            if character == "\"" { inString.toggle() }
            result.append(character)
            index = line.index(after: index)
        }
        return result
    }

    @Test("no brand or product stem appears in HydrangeadCore or hydrangead outside comments")
    func zeroBrandHits() throws {
        #expect(Self.sources.count >= 20, "the scan found its sources")
        var hits: [String] = []
        for file in Self.sources {
            var inBlock = false
            for (number, line) in try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            {
                var text = Self.code(of: String(line), inBlock: &inBlock)
                for allowed in Self.allowedIdentifiers { text = text.replacingOccurrences(of: allowed, with: "") }
                let folded = text.lowercased()
                for stem in Self.stems where folded.contains(stem) {
                    hits.append("\(file.lastPathComponent):\(number + 1): \(stem)")
                }
            }
        }
        #expect(hits.isEmpty, "brand or product vocabulary in the daemon: \(hits)")
    }

    @Test("the scan sees a hit in code and ignores one in a comment")
    func scanWorks() {
        var inBlock = false
        #expect(Self.code(of: "let x = 1 // nucleic here", inBlock: &inBlock) == "let x = 1 ")
        #expect(Self.code(of: #"let s = "nucleic // not a comment""#, inBlock: &inBlock).contains("nucleic"))
        #expect(Self.code(of: "/* nucleic", inBlock: &inBlock).isEmpty && inBlock)
        #expect(Self.code(of: "still nucleic */ let y = 2", inBlock: &inBlock).contains("let y = 2") && !inBlock)
    }
}
