import Foundation
import Testing

@testable import NucleicCore

@Suite struct MCPClientSessionTests {
    @Test(.timeLimit(.minutes(1))) func handshakeAndAcceptedVersion() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult(version: "2025-03-26"))
            }
        }
        let session = MCPClientSession(
            transport: transport,
            scope: MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/project"),
            clientVersion: "1.2.3")
        let info = try await session.initialize()
        #expect(info.protocolVersion == "2025-03-26")
        #expect(info.name == "fixture")
        let sent = transport.sentMessages
        #expect(sent.first?["params"]?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(sent.first?["params"]?["capabilities"]?["roots"]?["listChanged"]?.boolValue == false)
        #expect(sent.contains { $0["method"]?.stringValue == "notifications/initialized" })
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func transportDeathFailsSessionAndPendingRequest() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            }
        }
        let session = MCPClientSession(transport: transport, scope: .init(sessionID: UUID()))
        _ = try await session.initialize()
        async let request = session.forward(method: "resources/read", params: [:])
        #expect(await waitUntilMCP {
            transport.sentMessages.contains { $0["method"]?.stringValue == "resources/read" }
        })
        transport.finish()
        do {
            _ = try await request
            Issue.record("expected transport close")
        } catch let error as MCPClientError {
            if case .transportClosed = error {} else { Issue.record("unexpected error: \(error)") }
        }
        if case .failed = await session.state {} else { Issue.record("session was not failed") }
    }

    private static func initializeResult(version: String = "2025-06-18") -> JSONValue {
        [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": true]],
            "serverInfo": ["name": "fixture", "version": "1.0"],
        ]
    }

}

private final class FakeMCPClientTransport: MCPClientTransport, @unchecked Sendable {
    let messages: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let lock = NSLock()
    private var sent: [JSONValue] = []
    var onSend: (@Sendable (JSONValue) -> Void)?

    init() {
        var captured: AsyncStream<JSONValue>.Continuation!
        messages = AsyncStream { captured = $0 }
        continuation = captured
    }

    var sentMessages: [JSONValue] {
        lock.withLock { sent }
    }

    func start() async throws {}
    func close() async { continuation.finish() }

    func send(_ message: JSONValue) async throws {
        let handler = lock.withLock {
            sent.append(message)
            return onSend
        }
        handler?(message)
    }

    func feed(_ message: JSONValue) { continuation.yield(message) }
    func finish() { continuation.finish() }

    func respond(to request: JSONValue, result: JSONValue) {
        guard let id = request["id"], let rpcID = try? MCPJSONRPCID(jsonValue: id) else { return }
        feed(MCPJSONRPCResponse(id: rpcID, result: result).jsonValue)
    }
}

private func waitUntilMCP(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}
