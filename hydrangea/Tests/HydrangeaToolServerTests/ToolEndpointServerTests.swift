import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaces
import Testing

private typealias F = ToolServerFixtures

@Suite struct ToolEndpointServerTests {
    @Test("a host lease binds loopback and serves MCP initialize, tools/list and ping")
    func hostLeaseServesMCP() async throws {
        let server = try F.server()
        let lease = try await server.lease(
            F.request(), callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "no") }))
        let port = try #require(await server.boundLoopbackPort)
        #expect(lease.url == "http://127.0.0.1:\(port)/mcp")
        #expect(lease.serverName == "acme")
        #expect(lease.tokenEnvVar == "ACME_MCP_TOKEN")
        #expect(lease.tools.map(\.qualifiedName) == ["mcp__acme__approve"])
        let client = TestHTTPClient(target: .tcp(port))

        let initialize = try await client.post(
            "/mcp", json: F.rpc("initialize", params: #"{"protocolVersion":"2025-03-26"}"#),
            bearer: lease.token)
        #expect(initialize.status == 200)
        let result = try #require(initialize.json?["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-03-26")
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "acme-approval")

        let list = try await client.post("/mcp", json: F.rpc("tools/list", id: 2), bearer: lease.token)
        let tools = try #require((list.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.map { $0["name"] as? String } == ["approve"])

        let ping = try await client.post("/mcp", json: F.rpc("ping", id: 3), bearer: lease.token)
        #expect(ping.json?["result"] is [String: Any])

        let note = try await client.post(
            "/mcp", json: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            bearer: lease.token)
        #expect(note.status == 202)
        await server.stop()
    }

    @Test("an unknown or released token is refused with a 401")
    func unknownTokenRefused() async throws {
        let server = try F.server()
        let lease = try await server.lease(
            F.request(), callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "no") }))
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: "nope").status == 401)
        #expect(try await client.post("/mcp", json: F.rpc("ping")).status == 401)
        await server.release(lease)
        #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 401)
        #expect(await server.activeLeaseCount == 0)
        await server.stop()
    }

    @Test("a token with only hook routes has no MCP surface")
    func hookOnlyTokenHasNoMCP() async throws {
        let server = try F.server()
        let lease = try await server.lease(
            F.request(backend: .codex), callbacks: ToolEndpointCallbacks(preToolUse: { _ in .allow }))
        #expect(lease.tools.isEmpty)
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 401)
        await server.stop()
    }

    @Test("the permission prompt round-trips through a broker over a Unix socket")
    func approvalRoundTripOverUnixSocket() async throws {
        let broker = InMemoryApprovalBroker()
        let events = EventLog()
        let server = try F.server()
        let path = F.socketPath()
        try await server.listen(unixSocketPath: path)
        let prompt = ToolServerApprovals.permissionPrompt(
            session: F.session, broker: broker, policy: TestPolicy(),
            emit: { kind, _ in events.append(kind) })
        let lease = try await server.lease(
            F.request(), callbacks: ToolEndpointCallbacks(permissionPrompt: prompt))
        let client = TestHTTPClient(target: .unix(path))
        let call = Task {
            try await client.post(
                "/mcp",
                json: F.rpc(
                    "tools/call", id: 7,
                    params: #"{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"make"},"tool_use_id":"toolu_1"}}"#),
                bearer: lease.token)
        }
        #expect(await F.eventually { await broker.outstandingRequests().count == 1 })
        let request = try #require(await broker.outstandingRequests().first)
        #expect(request.toolName == "Bash")
        #expect(request.toolCallID == "toolu_1")
        #expect(request.sessionID == F.session)
        #expect(request.risk == .execute)
        #expect(
            await broker.resolve(request.id, .allow(updatedInput: ["command": "make -j2"]), by: "tester")
                == .resolved)
        let response = try await call.value
        #expect(response.status == 200)
        let reply = try #require(F.toolText(response))
        #expect(reply["behavior"] as? String == "allow")
        #expect((reply["updatedInput"] as? [String: Any])?["command"] as? String == "make -j2")
        let kinds = events.all.map(\.tag)
        #expect(kinds == ["approvalRequested", "approvalResolved"])
        await server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("a denied prompt answers behavior deny with the reason")
    func deniedPrompt() async throws {
        let broker = InMemoryApprovalBroker()
        let server = try F.server()
        let lease = try await server.lease(
            F.request(),
            callbacks: ToolEndpointCallbacks(
                permissionPrompt: ToolServerApprovals.permissionPrompt(
                    session: F.session, broker: broker, policy: TestPolicy())))
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let call = Task {
            try await client.post(
                "/mcp",
                json: F.rpc(
                    "tools/call",
                    params: #"{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"rm -rf /"}}}"#),
                bearer: lease.token)
        }
        #expect(await F.eventually { await broker.outstandingRequests().count == 1 })
        let request = try #require(await broker.outstandingRequests().first)
        _ = await broker.resolve(request.id, .deny(reason: "not that"), by: "tester")
        let reply = try #require(F.toolText(try await call.value))
        #expect(reply["behavior"] as? String == "deny")
        #expect(reply["message"] as? String == "not that")
        await server.stop()
    }

    @Test("an SSE client gets the head and keepalives at once, then the result as one data event")
    func streamedToolCall() async throws {
        let server = try F.server()
        let gate = AsyncGate()
        let lease = try await server.lease(
            F.request(),
            callbacks: ToolEndpointCallbacks(permissionPrompt: { call in
                await gate.wait()
                return .allow(updatedInput: call.input)
            }))
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let call = Task {
            try await client.post(
                "/mcp",
                json: F.rpc(
                    "tools/call", params: #"{"name":"approve","arguments":{"tool_name":"Read","input":{}}}"#),
                bearer: lease.token, accept: "application/json, text/event-stream")
        }
        try await Task.sleep(for: .milliseconds(120))
        await gate.open()
        let response = try await call.value
        #expect(response.status == 200)
        #expect(response.headers["content-type"] == "text/event-stream")
        let text = response.text
        #expect(text.hasPrefix(": keepalive\n\n"))
        #expect(text.components(separatedBy: ": keepalive").count > 2)
        let data = try #require(text.components(separatedBy: "data: ").last)
        let event = try #require(
            (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any])
        #expect(event["id"] as? Int == 1)
        await server.stop()
    }

    @Test("the pre-tool-use route answers the plugin's gate, allows an unreadable body, 401s strangers")
    func preToolUseRoute() async throws {
        let server = try F.server()
        let calls = Recorder<String>()
        let lease = try await server.lease(
            F.request(backend: .codex),
            callbacks: ToolEndpointCallbacks(preToolUse: { call in
                calls.append(call.toolName)
                return call.cwd == "/wt" ? .deny(reason: "locked by another session") : .allow
            }))
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let denied = try await client.post(
            "/pre-tool-use",
            json: #"{"tool_name":"Edit","tool_input":{"file_path":"a"},"tool_use_id":"c1","cwd":"/wt"}"#,
            bearer: lease.token)
        #expect(denied.text == #"{"decision":"deny","reason":"locked by another session"}"#)
        let unreadable = try await client.post("/pre-tool-use", json: "not json", bearer: lease.token)
        #expect(unreadable.text == #"{"decision":"allow"}"#)
        #expect(try await client.post("/pre-tool-use", json: "{}", bearer: "nope").status == 401)
        #expect(calls.all.count == 1)
        await server.stop()
    }

    @Test("shell reports reach the plugin's observer, fire-and-forget")
    func shellEventRoute() async throws {
        let server = try F.server()
        let seen = Recorder<String>()
        let lease = try await server.lease(
            F.request(),
            callbacks: ToolEndpointCallbacks(shellObserved: { observations in
                for observation in observations {
                    seen.append(observation.event["cmd"]?.stringValue ?? "?")
                }
            }))
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let reply = try await client.post(
            "/shell-event", json: #"{"events":[{"cmd":"ls"},{"cmd":"pwd"}]}"#, bearer: lease.token)
        #expect(reply.status == 202)
        #expect(await F.eventually { seen.all.count == 2 })
        await server.stop()
    }

    @Test("host tools are listed in order, called with their context, and unknown tools error")
    func hostTools() async throws {
        let echo = HostTool(
            name: "echo", description: "Echo the input.",
            handler: { call in
                .text(
                    JSONValue.object([
                        "session": .string(call.context.sessionID.rawValue),
                        "said": call.arguments["text"] ?? .null,
                    ]).canonicalString())
            })
        let hidden = HostTool(
            name: "codex_only", description: "Only for Codex.", offered: { $0.backend == .codex },
            handler: { _ in .text("{}") })
        let server = try F.server(tools: [echo, hidden])
        let lease = try await server.lease(F.request(), callbacks: ToolEndpointCallbacks())
        #expect(lease.tools.map(\.name) == ["echo"])
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let list = try await client.post("/mcp", json: F.rpc("tools/list"), bearer: lease.token)
        let tools = try #require((list.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.map { $0["name"] as? String } == ["echo"])
        let call = try await client.post(
            "/mcp", json: F.rpc("tools/call", params: #"{"name":"echo","arguments":{"text":"hi"}}"#),
            bearer: lease.token)
        let text = try #require(F.toolText(call))
        #expect(text["said"] as? String == "hi")
        #expect(text["session"] as? String == F.session.rawValue)
        let unknown = try await client.post(
            "/mcp", json: F.rpc("tools/call", params: #"{"name":"codex_only"}"#), bearer: lease.token)
        #expect((unknown.json?["error"] as? [String: Any])?["code"] as? Int == -32602)
        await server.stop()
    }

    @Test("an approval-gated host tool runs only after its card is allowed, and fails closed without a broker")
    func gatedHostTool() async throws {
        let ran = Recorder<String>()
        let tool = HostTool(
            name: "deploy", description: "Deploy.", approvalGated: true, risk: .network,
            handler: { call in
                ran.append(call.arguments["env"]?.stringValue ?? "")
                return .text(#"{"ok":true}"#)
            })
        let broker = InMemoryApprovalBroker()
        let events = EventLog()
        let server = try F.server(tools: [tool], broker: broker, policy: TestPolicy())
        let lease = try await server.lease(
            F.request(), callbacks: ToolEndpointCallbacks(emit: { kind, _ in events.append(kind) }))
        #expect(lease.tools.first?.approvalGated == true)
        #expect(lease.tools.first?.risk == .network)
        let client = TestHTTPClient(target: .tcp(try #require(await server.boundLoopbackPort)))
        let first = Task {
            try await client.post(
                "/mcp", json: F.rpc("tools/call", params: #"{"name":"deploy","arguments":{"env":"prod"}}"#),
                bearer: lease.token)
        }
        #expect(await F.eventually { await broker.outstandingRequests().count == 1 })
        let card = try #require(await broker.outstandingRequests().first)
        #expect(card.toolName == "mcp__acme__deploy")
        #expect(card.risk == .network)
        #expect(ran.all.isEmpty)
        _ = await broker.resolve(card.id, .allow(updatedInput: ["env": "staging"]), by: "tester")
        #expect(F.toolText(try await first.value)?["ok"] as? Bool == true)
        #expect(ran.all.count == 1)
        #expect(ran.all.first == "staging")

        let second = Task {
            try await client.post(
                "/mcp", json: F.rpc("tools/call", params: #"{"name":"deploy","arguments":{}}"#),
                bearer: lease.token)
        }
        #expect(await F.eventually { await broker.outstandingRequests().count == 1 })
        _ = await broker.resolve(
            try #require(await broker.outstandingRequests().first).id, .deny(reason: "later"),
            by: "tester")
        let denied = try #require(F.toolText(try await second.value))
        #expect(denied["denied"] as? Bool == true)
        #expect(denied["message"] as? String == "later")
        #expect(ran.all.count == 1)
        #expect(events.all.map(\.tag) == [
            "approvalRequested", "approvalResolved", "approvalRequested", "approvalResolved",
        ])
        await server.stop()

        let brokerless = try F.server(tools: [tool])
        let other = try await brokerless.lease(F.request(), callbacks: ToolEndpointCallbacks())
        let otherClient = TestHTTPClient(target: .tcp(try #require(await brokerless.boundLoopbackPort)))
        let refused = try #require(
            F.toolText(
                try await otherClient.post(
                    "/mcp", json: F.rpc("tools/call", params: #"{"name":"deploy"}"#),
                    bearer: other.token)))
        #expect(refused["denied"] as? Bool == true)
        #expect(ran.all.count == 1)
        await brokerless.stop()
    }

    @Test("the registry reserves the permission prompt's name and refuses duplicates")
    func registryNames() throws {
        let noop: @Sendable (HostToolCall) async -> HostToolResult = { _ in .text("{}") }
        #expect(throws: ToolServerError.duplicateTool("approve")) {
            _ = try HostToolRegistry([HostTool(name: "approve", description: "", handler: noop)])
        }
        #expect(throws: ToolServerError.duplicateTool("a")) {
            _ = try HostToolRegistry([
                HostTool(name: "a", description: "", handler: noop),
                HostTool(name: "a", description: "", handler: noop),
            ])
        }
    }

    @Test("placements: a container lease names the guest bridge, a VM has no endpoint")
    func placements() async throws {
        let bridgeless = try F.server()
        await #expect(throws: ToolServerError.noGuestBridge) {
            _ = try await bridgeless.lease(F.request(F.container()), callbacks: ToolEndpointCallbacks())
        }
        let vm = WorkspacePlacement.vm(
            VMSpec(name: "g", guestOS: .linux, cpus: 1, memoryGiB: 1, idleTimeout: 60, guestUser: "a"))
        await #expect(throws: ToolServerError.vmPlacementHasNoEndpoint) {
            _ = try await bridgeless.lease(F.request(vm), callbacks: ToolEndpointCallbacks())
        }
        let bridged = try F.server(guestBridgePort: 5880)
        let lease = try await bridged.lease(
            F.request(F.container()), callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") }))
        #expect(lease.url == "http://127.0.0.1:5880/mcp")
        #expect(await bridged.boundLoopbackPort == nil)
        await bridgeless.stop()
        await bridged.stop()
    }

    @Test("endSession releases every lease the session holds and leaves others")
    func endSession() async throws {
        let server = try F.server()
        let other = SessionID(rawValue: "other")
        let callbacks = ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") })
        _ = try await server.lease(F.request(), callbacks: callbacks)
        _ = try await server.lease(F.request(), callbacks: callbacks)
        let kept = try await server.lease(F.request(session: other), callbacks: callbacks)
        await server.endSession(F.session)
        #expect(await server.activeLeaseCount == 1)
        #expect(await server.session(forToken: kept.token) == other)
        #expect(await server.leasedServer(kept) != nil)
        await server.stop()
        #expect(await server.activeLeaseCount == 0)
    }
}

@Suite struct ToolServerEndpointBinderTests {
    @Test("a bound relay socket serves the lease, closes when the lease releases, and TCP is refused")
    func bindLifecycle() async throws {
        let server = try F.server(guestBridgePort: 5880)
        let binder = ToolServerEndpointBinder(server: server)
        let lease = try await server.lease(
            F.request(F.container()),
            callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") }))
        let endpoint = WorkspaceEndpointRef(token: lease.token)
        #expect(await binder.serves(endpoint))
        #expect(!(await binder.serves(WorkspaceEndpointRef(token: "stranger"))))
        let path = F.socketPath()
        let bound = try await binder.bind(endpoint, to: .unixSocket(hostPath: path))
        #expect(bound == .unixSocket(hostPath: path))
        #expect(await binder.isListening(endpoint, on: bound))
        let client = TestHTTPClient(target: .unix(path))
        #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 200)
        await binder.noteHostShellSocket(endpoint, path: path)
        #expect(await server.hostShellSocketPath(forToken: lease.token) == path)
        await #expect(throws: ToolServerEndpointBinderError.tcpChannelsUnsupported) {
            _ = try await binder.bind(endpoint, to: .tcp(host: "0.0.0.0", port: 0))
        }
        await server.release(lease)
        #expect(!(await binder.isListening(endpoint, on: bound)))
        #expect(!(await server.isListening(unixSocketPath: path)))
        #expect(!FileManager.default.fileExists(atPath: path))
        await #expect(throws: ToolServerError.unknownEndpoint) {
            _ = try await binder.bind(endpoint, to: .unixSocket(hostPath: path))
        }
        await server.stop()
    }

    @Test("two leases on one relay socket keep it up until the last releases")
    func sharedSocket() async throws {
        let server = try F.server(guestBridgePort: 5880)
        let binder = ToolServerEndpointBinder(server: server)
        let callbacks = ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") })
        let first = try await server.lease(F.request(F.container()), callbacks: callbacks)
        let second = try await server.lease(F.request(F.container()), callbacks: callbacks)
        let path = F.socketPath()
        _ = try await binder.bind(WorkspaceEndpointRef(token: first.token), to: .unixSocket(hostPath: path))
        _ = try await binder.bind(WorkspaceEndpointRef(token: second.token), to: .unixSocket(hostPath: path))
        await server.release(first)
        #expect(await server.isListening(unixSocketPath: path))
        let client = TestHTTPClient(target: .unix(path))
        #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: second.token).status == 200)
        await server.release(second)
        #expect(!(await server.isListening(unixSocketPath: path)))
        await server.stop()
    }
}

/// A one-shot gate a test opens.
actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

extension AgentEvent.Kind {
    /// The kind's wire tag, for order assertions.
    var tag: String {
        switch self {
        case .approvalRequested: return "approvalRequested"
        case .approvalResolved: return "approvalResolved"
        default: return "other"
        }
    }
}
