import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

@Suite struct MCPHostBridgeTests {
    @Test(.timeLimit(.minutes(1))) func stdioLifecycleSharingRestartAndProbe() async throws {
        guard let python3 = Self.python3Executable else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-mcp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try Self.pythonServer.write(to: script, atomically: true, encoding: .utf8)

        let config = MCPServerConfig(
            id: "python-echo",
            name: "python-echo",
            source: .nucleic,
            transport: .stdio(command: python3, args: [script.path], env: [:]),
            placement: .host)
        let bridge = MCPHostBridge(idleTimeout: 0.05)
        let scope1 = MCPBridgeScope(sessionID: UUID(), worktree: directory.path)
        let scope2 = MCPBridgeScope(sessionID: UUID(), worktree: directory.path)

        #expect(await bridge.statuses().isEmpty)
        _ = try await bridge.initialize(server: config, scope: scope1)
        let tools = try await bridge.listTools(server: config, scope: scope2)
        #expect(tools.count == 1)
        #expect(tools[0].name == "echo")
        #expect(tools[0].annotations?.readOnlyHint == true)
        var statuses = await bridge.statuses()
        #expect(statuses.count == 1)
        #expect(statuses[0].state == .running)
        #expect(Set(statuses[0].attachedSessionIDs) == [scope1.sessionID, scope2.sessionID])

        let call = try await bridge.callTool(
            server: config, scope: scope1, name: "echo", arguments: ["text": "hello"])
        #expect(call["content"]?[0]?["text"]?.stringValue == "hello")

        let oldPID = try #require(statuses[0].pid)
        _ = kill(oldPID, SIGKILL)
        #expect(await waitUntilBridge {
            await bridge.statuses().first?.state == .failed
        })
        let restartedTools = try await bridge.listTools(server: config, scope: scope1)
        #expect(restartedTools.map(\.name) == ["echo"])
        statuses = await bridge.statuses()
        #expect(statuses[0].state == .running)
        #expect(statuses[0].pid != oldPID)

        await bridge.restart(serverID: config.id)
        #expect(await bridge.statuses().first?.state == .running)

        let probed = try await bridge.probe(config: config)
        #expect(probed.0.name == "python-fixture")
        #expect(probed.1.map(\.name) == ["echo"])

        await bridge.detach(scope: scope1)
        await bridge.detach(scope: scope2)
        #expect(await waitUntilBridge(timeoutNanoseconds: 2_000_000_000) {
            await bridge.statuses().first?.state == .stopped
        })
        await bridge.shutdownAll()
    }

    /// The bridge is the *host* bridge: a container-placed definition reaching it is a routing bug,
    /// and it says so instead of quietly launching the command on the user's Mac.
    @Test(.timeLimit(.minutes(1))) func containerPlacedServersAreRefused() async throws {
        let recorder = BridgeTransportRecorder()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(), transportFactory: recorder.factory)
        let config = MCPServerConfig(
            id: "boxed",
            name: "boxed",
            source: .mcpJSON,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .container)

        await #expect(throws: MCPClientError.protocolViolation(
            "MCPHostBridge only accepts host-placed servers"))
        {
            _ = try await bridge.initialize(
                server: config, scope: MCPBridgeScope(sessionID: UUID()))
        }
        #expect(recorder.count == 0)
        await bridge.shutdownAll()
    }

    private static var python3Executable: String? {
        let environment = LoginShellPATH.augment(ProcessInfo.processInfo.environment)
        for directory in (environment["PATH"] ?? "").split(separator: LoginShellPATH.separator) {
            let candidate = (String(directory) as NSString).appendingPathComponent("python3")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static let pythonServer = #"""
import json
import sys

for line in sys.stdin:
    try:
        message = json.loads(line)
    except Exception as error:
        print("bad json: " + str(error), file=sys.stderr, flush=True)
        continue
    method = message.get("method")
    if "id" not in message:
        continue
    request_id = message["id"]
    if method == "initialize":
        result = {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {"listChanged": True}},
            "serverInfo": {"name": "python-fixture", "version": "1.0"}
        }
    elif method == "tools/list":
        result = {"tools": [{
            "name": "echo",
            "description": "echo input",
            "inputSchema": {"type": "object"},
            "annotations": {"readOnlyHint": True}
        }]}
    elif method == "tools/call":
        text = message.get("params", {}).get("arguments", {}).get("text", "")
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    elif method == "ping":
        result = {}
    else:
        print(json.dumps({
            "jsonrpc": "2.0", "id": request_id,
            "error": {"code": -32601, "message": "unknown method"}
        }), flush=True)
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}), flush=True)
"""#
}

/// A server that speaks just enough MCP to be initialized and listed, and that can be killed on
/// demand by finishing its message stream — the in-process stand-in for a child that died.
private final class BridgeFakeTransport: MCPClientTransport, @unchecked Sendable {
    let messages: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation

    init() {
        var captured: AsyncStream<JSONValue>.Continuation!
        messages = AsyncStream { captured = $0 }
        continuation = captured
    }

    func start() async throws {}
    func close() async { continuation.finish() }
    func die() { continuation.finish() }

    func send(_ message: JSONValue) async throws {
        guard let method = message["method"]?.stringValue, let rawID = message["id"],
            let id = try? MCPJSONRPCID(jsonValue: rawID)
        else { return }
        switch method {
        case "initialize":
            continuation.yield(MCPJSONRPCResponse(id: id, result: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": "fake", "version": "1.0"],
            ]).jsonValue)
        case "tools/list":
            continuation.yield(MCPJSONRPCResponse(id: id, result: [
                "tools": [["name": "echo", "inputSchema": ["type": "object"]]],
            ]).jsonValue)
        default:
            continuation.yield(MCPJSONRPCResponse(
                id: id,
                error: MCPJSONRPCErrorObject(code: -32601, message: "unknown method"))
                .jsonValue)
        }
    }
}

private final class BridgeTransportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [BridgeFakeTransport] = []
    private var worktrees: [String?] = []
    private var environments: [[String: String]] = []

    var factory: MCPClientTransportFactory {
        { [self] _, scope, resolved in
            let transport = BridgeFakeTransport()
            lock.withLock {
                transports.append(transport)
                worktrees.append(scope.worktree)
                environments.append(resolved)
            }
            return transport
        }
    }

    var count: Int { lock.withLock { transports.count } }
    var last: BridgeFakeTransport? { lock.withLock { transports.last } }
    var launchedWorktrees: [String?] { lock.withLock { worktrees } }
    var resolvedEnvironments: [[String: String]] { lock.withLock { environments } }
}

private struct StubMCPSecrets: MCPSecretResolving {
    var values: [String: String] = ["token": "s3cr3t"]

    func get(_ ref: MCPSecretRef) throws -> String? { values[ref.id] }

    func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String] {
        try env.reduce(into: [:]) { result, pair in
            switch pair.value {
            case .literal(let value):
                result[pair.key] = value
            case .secret(let ref):
                guard let value = try get(ref) else {
                    throw MCPSecretStoreError.missingSecret(ref.id)
                }
                result[pair.key] = value
            }
        }
    }
}

private func waitUntilBridge(
    timeoutNanoseconds: UInt64 = 4_000_000_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}
