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

}
