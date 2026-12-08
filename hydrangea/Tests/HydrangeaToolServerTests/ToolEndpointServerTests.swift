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
