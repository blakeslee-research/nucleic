import Foundation
import Testing

@testable import NucleicCore

private struct MCPBridgeTestError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private actor RecordingMCPBridge: MCPBridgeProviding {
    enum CallBehavior: Sendable {
        case result(JSONValue)
        case failure(String)
        case suspend
        /// The bridge released the scope while the call was in flight — what
        /// `MCPHostBridge.attach` raises for a session it has already retired.
        case detachedScope
    }

    struct Forwarded: Sendable, Equatable {
        let method: String
        let params: JSONValue?
    }

    private let info: MCPServerInfo
    private let tools: [MCPToolDefinition]
    private var behavior: CallBehavior
    private(set) var callCount = 0
    private(set) var lastCallName: String?
    private(set) var lastCallArguments: JSONValue?
    private(set) var forwarded: [Forwarded] = []
    private(set) var detachedScopes: [MCPBridgeScope] = []
    private(set) var reactivatedScopes: [MCPBridgeScope] = []
    private(set) var suspendedCallStarted = false
    private(set) var suspendedCallCancelled = false
    private(set) var restartedServerIDs: [String] = []
    private(set) var shutdownCount = 0
    /// Runs just before `forward` hands its result back, so a test can retire the registration
    /// exactly while the bridge is suspended in an upstream call.
    private var beforeForwardReturns: (@Sendable () async -> Void)?

    init(
        info: MCPServerInfo = MCPServerInfo(
            name: "Linear MCP", version: "2.4.0", protocolVersion: "2025-06-18",
            capabilities: .object([:])),
        tools: [MCPToolDefinition] = [],
        behavior: CallBehavior = .result(.object([:]))
    ) {
        self.info = info
        self.tools = tools
        self.behavior = behavior
    }

    func onForwardReturn(_ hook: @escaping @Sendable () async -> Void) {
        beforeForwardReturns = hook
    }

    func initialize(server: MCPServerConfig, scope: MCPBridgeScope) async throws -> MCPServerInfo {
        info
    }

    func listTools(server: MCPServerConfig, scope: MCPBridgeScope) async throws
        -> [MCPToolDefinition]
    {
        tools
    }

    func callTool(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        name: String,
        arguments: JSONValue?
    ) async throws -> JSONValue {
        callCount += 1
        lastCallName = name
        lastCallArguments = arguments
        switch behavior {
        case .result(let value):
            return value
        case .failure(let message):
            throw MCPBridgeTestError(message: message)
        case .detachedScope:
            throw MCPBridgeError.detached(scope.sessionID)
        case .suspend:
            suspendedCallStarted = true
            do {
                try await Task.sleep(for: .seconds(60))
                throw MCPBridgeTestError(message: "suspended call was not cancelled")
            } catch is CancellationError {
                suspendedCallCancelled = true
                throw MCPBridgeTestError(message: "upstream call cancelled")
            }
        }
    }

    func forward(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        method: String,
        params: JSONValue?
    ) async throws -> JSONValue {
        forwarded.append(Forwarded(method: method, params: params))
        if let beforeForwardReturns { await beforeForwardReturns() }
        return .object(["forwarded": .string(method), "params": params ?? .null])
    }

    func detach(scope: MCPBridgeScope) async { detachedScopes.append(scope) }
    func reactivate(scope: MCPBridgeScope) async { reactivatedScopes.append(scope) }
    func stop(serverID: String) async {}
    func statuses() async -> [MCPServerStatus] { [] }
    func probe(config: MCPServerConfig) async throws -> (MCPServerInfo, [MCPToolDefinition]) {
        (info, tools)
    }
    func restart(serverID: String) async { restartedServerIDs.append(serverID) }
    func shutdownAll() async { shutdownCount += 1 }
}

private actor RecordingMCPApproval {
    let decision: MCPBridgedToolDecision
    private(set) var calls: [MCPBridgedToolCall] = []

    init(_ decision: MCPBridgedToolDecision) { self.decision = decision }

    func handle(_ call: MCPBridgedToolCall) -> MCPBridgedToolDecision {
        calls.append(call)
        return decision
    }
}

@Suite("MCP bridge proxy")
struct MCPBridgeProxyTests {
    private let token = "bridge-token"
    private let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    private func config(name: String = "linear") -> MCPBridgedServer {
        MCPBridgedServer(
            config: MCPServerConfig(
                id: "host-linear", name: name, source: .nucleic,
                transport: .http(url: URL(string: "https://mcp.example.test")!, headers: [:]),
                placement: .host, approvalMode: .gated))
    }

    private func scope() -> MCPBridgeScope {
        MCPBridgeScope(
            projectID: UUID(uuidString: "11111111-2222-3333-4444-555555555555"),
            sessionID: sessionID, worktree: "/tmp/worktree")
    }

    private func post(
        _ body: JSONValue,
        path: String = MCPLaunchSpec.bridgedPath(for: "linear"),
        port: UInt16,
        token: String?
    ) async throws -> (status: Int, body: JSONValue?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        return (
            (response as? HTTPURLResponse)?.statusCode ?? -1,
            data.isEmpty ? nil : try? JSONValue(parsing: data))
    }

    private func register(
        _ bridge: RecordingMCPBridge,
        approval: RecordingMCPApproval,
        on server: MCPApprovalServer
    ) async {
        await server.registerBridgedServers(
            token: token, servers: [config()], scope: scope(), bridge: bridge,
            approval: { call in await approval.handle(call) })
    }

    private func waitUntil(
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<200 {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func authenticatesBeforeResolvingVirtualServer() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        let bridge = RecordingMCPBridge()
        let approval = RecordingMCPApproval(.allow)
        await register(bridge, approval: approval, on: server)

        let ping: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "ping"]
        let unauthorized = try await post(ping, port: port, token: nil)
        #expect(unauthorized.status == 401)

        let unknown = try await post(
            ping, path: MCPLaunchSpec.bridgedPath(for: "missing"), port: port, token: token)
        #expect(unknown.status == 404)
        #expect(unknown.body?["jsonrpc"]?.stringValue == "2.0")
        #expect(unknown.body?["error"]?["code"]?.intValue == -32601)
    }

    @Test func initializesWithNegotiatedVersionAndUpstreamIdentity() async throws {
        let info = MCPServerInfo(
            name: "Upstream Linear", version: "9.1",
            protocolVersion: "2024-11-05",
            capabilities: .object([
                "resources": .object(["subscribe": .bool(true)]),
                "prompts": .object(["listChanged": .bool(true)]),
                "logging": .object([:]),
            ]))
        let bridge = RecordingMCPBridge(info: info)
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let supported = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2024-11-05"],
            ], port: port, token: token)
        #expect(supported.status == 200)
        let result = supported.body?["result"]
        #expect(result?["protocolVersion"]?.stringValue == "2024-11-05")
        #expect(result?["serverInfo"]?["name"]?.stringValue == "Upstream Linear")
        #expect(result?["serverInfo"]?["version"]?.stringValue == "9.1")
        #expect(result?["capabilities"]?["tools"]?["listChanged"] == .bool(false))
        #expect(result?["capabilities"]?["resources"]?["subscribe"] == .bool(true))
        #expect(result?["capabilities"]?["prompts"]?["listChanged"] == .bool(true))
        #expect(result?["capabilities"]?["logging"] == nil)

        let fallback = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "initialize",
                "params": ["protocolVersion": "2099-01-01"],
            ], port: port, token: token)
        #expect(fallback.body?["result"]?["protocolVersion"]?.stringValue == "2025-03-26")

        let initialized = try await post(
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            port: port, token: token)
        #expect(initialized.status == 202)
        #expect(initialized.body == nil)

        let ping = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "ping"], port: port, token: token)
        #expect(ping.body?["result"] == .object([:]))
    }

    @Test func mapsToolsIncludingAnnotations() async throws {
        let annotations = MCPToolAnnotations(
            title: "Create issue", readOnlyHint: false, destructiveHint: false,
            idempotentHint: false, openWorldHint: true)
        let bridge = RecordingMCPBridge(tools: [
            MCPToolDefinition(
                name: "create_issue", description: "Create a Linear issue.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("title")]),
                ]),
                annotations: annotations)
        ])
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let response = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: token)
        let tool = response.body?["result"]?["tools"]?[0]
        #expect(tool?["name"]?.stringValue == "create_issue")
        #expect(tool?["description"]?.stringValue == "Create a Linear issue.")
        #expect(tool?["inputSchema"]?["required"]?[0]?.stringValue == "title")
        #expect(tool?["annotations"]?["title"]?.stringValue == "Create issue")
        #expect(tool?["annotations"]?["readOnlyHint"] == .bool(false))
        #expect(tool?["annotations"]?["destructiveHint"] == .bool(false))
        #expect(tool?["annotations"]?["idempotentHint"] == .bool(false))
        #expect(tool?["annotations"]?["openWorldHint"] == .bool(true))
    }

    @Test func allowedToolCallReturnsUpstreamResultVerbatim() async throws {
        let annotations = MCPToolAnnotations(readOnlyHint: true)
        let upstream: JSONValue = [
            "content": [["type": "text", "text": "issue LIN-42"]],
            "structuredContent": ["id": "LIN-42"],
            "isError": false,
        ]
        let bridge = RecordingMCPBridge(
            tools: [
                MCPToolDefinition(
                    name: "lookup", description: "Look up one issue.",
                    inputSchema: .object(["type": .string("object")]),
                    annotations: annotations)
            ],
            behavior: .result(upstream))
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let arguments: JSONValue = ["id": "LIN-42"]
        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": ["name": "lookup", "arguments": arguments],
            ], port: port, token: token)

        #expect(response.body?["result"] == upstream)
        #expect(await bridge.callCount == 1)
        #expect(await bridge.lastCallName == "lookup")
        #expect(await bridge.lastCallArguments == arguments)
        let calls = await approval.calls
        #expect(calls.count == 1)
        #expect(calls[0].qualifiedName == "mcp__linear__lookup")
        #expect(calls[0].serverID == "host-linear")
        #expect(calls[0].annotations == annotations)
        #expect(calls[0].toolDescription == "Look up one issue.")
    }

    @Test func deniedToolCallReturnsMCPErrorResultWithoutCallingUpstream() async throws {
        let bridge = RecordingMCPBridge(tools: [
            MCPToolDefinition(
                name: "delete_issue", inputSchema: .object(["type": .string("object")]),
                annotations: MCPToolAnnotations(destructiveHint: true))
        ])
        let approval = RecordingMCPApproval(.deny(reason: "not today"))
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "delete_issue", "arguments": ["id": "LIN-42"]],
            ], port: port, token: token)

        #expect(response.status == 200)
        #expect(response.body?["error"] == nil)
        #expect(response.body?["result"]?["isError"] == .bool(true))
        #expect(response.body?["result"]?["content"]?[0]?["type"]?.stringValue == "text")
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == "Denied by user: not today")
        #expect(await bridge.callCount == 0)
    }

    @Test func upstreamToolFailureReturnsMCPErrorResult() async throws {
        let bridge = RecordingMCPBridge(
            tools: [MCPToolDefinition(name: "lookup", inputSchema: .object([:]))],
            behavior: .failure("upstream exploded"))
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "lookup", "arguments": [:]],
            ], port: port, token: token)

        #expect(response.body?["result"]?["isError"] == .bool(true))
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == "upstream exploded")
    }

    @Test func forwardsResourceAndPromptMethods() async throws {
        let bridge = RecordingMCPBridge()
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let params: JSONValue = ["cursor": "next"]
        let resources = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "resources/list",
                "params": params,
            ], port: port, token: token)
        #expect(resources.body?["result"]?["forwarded"]?.stringValue == "resources/list")
        #expect(resources.body?["result"]?["params"] == params)

        let prompts = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "prompts/list"],
            port: port, token: token)
        #expect(prompts.body?["result"]?["forwarded"]?.stringValue == "prompts/list")
        #expect(await bridge.forwarded == [
            RecordingMCPBridge.Forwarded(method: "resources/list", params: params),
            RecordingMCPBridge.Forwarded(method: "prompts/list", params: nil),
        ])

        let unknown = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "logging/setLevel"],
            port: port, token: token)
        #expect(unknown.body?["error"]?["code"]?.intValue == -32601)
    }

    @Test func unregisterCancelsSuspendedCallAndDetachesScope() async throws {
        let bridge = RecordingMCPBridge(
            tools: [MCPToolDefinition(name: "wait", inputSchema: .object([:]))],
            behavior: .suspend)
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let request = Task {
            try await post(
                [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": ["name": "wait", "arguments": [:]],
                ], port: port, token: token)
        }
        #expect(await waitUntil { await bridge.suspendedCallStarted })

        await server.unregister(token: token)
        #expect(await waitUntil { await bridge.suspendedCallCancelled })
        #expect(await bridge.detachedScopes == [scope()])

        let response = try await request.value
        #expect(response.body?["result"]?["isError"] == .bool(true))
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == "upstream call cancelled")
    }

    /// H3: `resources/read`, `resources/subscribe` and `prompts/get` move server-chosen payload
    /// into the session, so they take the same human gate a tool call does — and a denial has to
    /// stop before the upstream hop, not merely discard the answer.
    @Test func gatedResourceAndPromptMethodsAskBeforeReachingUpstream() async throws {
        let bridge = RecordingMCPBridge()
        let approval = RecordingMCPApproval(.deny(reason: "nope"))
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let read = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "resources/read",
                "params": ["uri": "file:///etc/passwd"],
            ], port: port, token: token)
        #expect(read.body?["error"]?["code"]?.intValue == -32001)
        #expect(read.body?["error"]?["message"]?.stringValue == "Denied by user: nope")
        #expect(read.body?["result"] == nil)

        let subscribe = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "resources/subscribe",
                "params": ["uri": "file:///etc/passwd"],
            ], port: port, token: token)
        #expect(subscribe.body?["error"]?["code"]?.intValue == -32001)

        let prompt = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "prompts/get",
                "params": ["name": "greet"],
            ], port: port, token: token)
        #expect(prompt.body?["error"]?["code"]?.intValue == -32001)

        // Nothing crossed the bridge: the denial happened before the upstream call.
        #expect(await bridge.forwarded.isEmpty)

        let calls = await approval.calls
        #expect(calls.map(\.toolName)
            == ["resources/read", "resources/subscribe", "prompts/get"])
        #expect(calls.allSatisfy { $0.serverID == "host-linear" })
        // A read is a read, so Auto mode may take it — but an absent decision still means ask.
        #expect(calls.allSatisfy { $0.annotations?.readOnlyHint == true })
        #expect(calls[0].toolDescription == "Read the resource file:///etc/passwd")
        #expect(calls[1].toolDescription == "Subscribe to updates for file:///etc/passwd")
        #expect(calls[2].toolDescription == "Fetch the prompt 'greet'")
    }

    /// The catalogue methods carry no server-chosen payload and are fetched on connect. Prompting
    /// for them would train the user to click through the prompts that matter.
    @Test func listMethodsStayUngated() async throws {
        let bridge = RecordingMCPBridge()
        let approval = RecordingMCPApproval(.deny(reason: "nope"))
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        for method in ["resources/list", "resources/templates/list", "prompts/list"] {
            let response = try await post(
                ["jsonrpc": "2.0", "id": 1, "method": .string(method)],
                port: port, token: token)
            #expect(response.body?["result"]?["forwarded"]?.stringValue == method)
        }
        #expect(await approval.calls.isEmpty)
        #expect(await bridge.forwarded.count == 3)
    }

    /// M2: a bridged request can suspend for minutes on a human. If the run's registration is
    /// retired while it waits, the reply belongs to a scope that has already been detached — so it
    /// fails with a JSON-RPC error rather than answering into a dead session.
    @Test func replyIntoARetiredRegistrationFailsInsteadOfLanding() async throws {
        let bridge = RecordingMCPBridge()
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let capturedToken = token
        await bridge.onForwardReturn {
            await server.unregisterBridgedServers(token: capturedToken)
        }

        let response = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "resources/list"],
            port: port, token: token)
        #expect(response.body?["result"] == nil)
        #expect(response.body?["error"]?["code"]?.intValue == -32601)
        #expect(response.body?["error"]?["message"]?.stringValue
            == "MCP server is no longer registered for this session")
        #expect(await bridge.detachedScopes == [scope()])

        // And the namespace really is gone for anything that arrives afterwards. The bridged group
        // was this token's only registration, so the token stops authenticating with it — the
        // refusal lands at the bearer check, ahead of the virtual-path lookup, and either way
        // nothing reaches the bridge.
        let after = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: token)
        #expect(after.status == 401)
        #expect(after.body?["result"] == nil)
        #expect(await bridge.forwarded.count == 1)
    }

    /// The other half of the same race: the registration is still current, but the *bridge* has
    /// already retired the scope, so the call comes back as `MCPBridgeError.detached`. That is not
    /// an upstream tool failure — reporting it as `isError` content would tell the model the tool
    /// misbehaved — so it surfaces as the same retired-registration JSON-RPC error the proxy uses
    /// when it notices the retirement itself.
    @Test func aCallAgainstARetiredScopeReportsTheRetiredRegistration() async throws {
        let bridge = RecordingMCPBridge(
            tools: [MCPToolDefinition(name: "lookup", inputSchema: .object([:]))],
            behavior: .detachedScope)
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await register(bridge, approval: approval, on: server)

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                "params": ["name": "lookup", "arguments": ["id": "LIN-42"]],
            ], port: port, token: token)

        #expect(response.status == 200)
        #expect(response.body?["result"] == nil)
        #expect(response.body?["error"]?["code"]?.intValue == -32601)
        #expect(response.body?["error"]?["message"]?.stringValue
            == "MCP server is no longer registered for this session")
        #expect(await bridge.callCount == 1)
        // Registering is what un-retires a scope, so a run that starts after a previous one was
        // torn down gets a working bridge rather than a permanently poisoned session ID.
        #expect(await bridge.reactivatedScopes == [scope()])
    }

    /// Two servers in one run can expose the same tool name. Each gets its own virtual path and its
    /// own `mcp__<server>__<tool>` identity, and what goes upstream is the bare tool name.
    @Test func toolIdentityIsPerServerAndUpstreamSeesTheBareName() async throws {
        let tools = [MCPToolDefinition(name: "search", inputSchema: .object([:]))]
        let linear = RecordingMCPBridge(tools: tools, behavior: .result(.object(["ok": .bool(true)])))
        let approval = RecordingMCPApproval(.allow)
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let notion = MCPBridgedServer(
            config: MCPServerConfig(
                id: "host-notion", name: "notion", source: .nucleic,
                transport: .http(url: URL(string: "https://notion.example.test")!, headers: [:]),
                placement: .host, approvalMode: .gated))
        await server.registerBridgedServers(
            token: token, servers: [config(), notion], scope: scope(), bridge: linear,
            approval: { call in await approval.handle(call) })

        for name in ["linear", "notion"] {
            let response = try await post(
                [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": ["name": "search", "arguments": ["q": "x"]],
                ],
                path: MCPLaunchSpec.bridgedPath(for: name), port: port, token: token)
            #expect(response.body?["result"] == .object(["ok": .bool(true)]))
        }

        let calls = await approval.calls
        #expect(calls.map(\.qualifiedName) == ["mcp__linear__search", "mcp__notion__search"])
        #expect(calls.map(\.serverID) == ["host-linear", "host-notion"])
        // The prefix is Nucleic's naming for the approval card; upstream still sees `search`.
        #expect(await linear.lastCallName == "search")
        #expect(await linear.callCount == 2)
    }
}
