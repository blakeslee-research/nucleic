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

    @Test(.timeLimit(.minutes(1))) func rejectsUnknownProtocolVersion() async {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            guard message["method"]?.stringValue == "initialize" else { return }
            transport.respond(to: message, result: Self.initializeResult(version: "2099-01-01"))
        }
        let session = MCPClientSession(transport: transport, scope: .init(sessionID: UUID()))
        do {
            _ = try await session.initialize()
            Issue.record("expected version negotiation to fail")
        } catch let error as MCPClientError {
            #expect(error == .unsupportedProtocolVersion("2099-01-01"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func toolsPaginationCacheAndInvalidation() async throws {
        let transport = FakeMCPClientTransport()
        let counter = LockedCounter()
        transport.onSend = { message in
            switch message["method"]?.stringValue {
            case "initialize":
                transport.respond(to: message, result: Self.initializeResult())
            case "tools/list":
                let call = counter.increment()
                if call == 1 {
                    transport.respond(to: message, result: [
                        "tools": [Self.tool("one")], "nextCursor": "page-2",
                    ])
                } else if call == 2 {
                    #expect(message["params"]?["cursor"]?.stringValue == "page-2")
                    transport.respond(to: message, result: ["tools": [Self.tool("two")]])
                } else {
                    transport.respond(to: message, result: ["tools": [Self.tool("fresh")]])
                }
            default: break
            }
        }
        let session = MCPClientSession(transport: transport, scope: .init(sessionID: UUID()))
        #expect(try await session.listTools().map(\.name) == ["one", "two"])
        #expect(try await session.listTools().map(\.name) == ["one", "two"])
        #expect(counter.value == 2)
        transport.feed(MCPJSONRPCNotification(method: "notifications/tools/list_changed").jsonValue)
        #expect(await waitUntilMCP { await session.cachedToolCount == nil })
        #expect(try await session.listTools().map(\.name) == ["fresh"])
        #expect(counter.value == 3)
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func toolCallReturnsRawResultAndCorrelates() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            } else if message["method"]?.stringValue == "tools/call" {
                #expect(message["params"]?["name"]?.stringValue == "echo")
                transport.respond(to: message, result: [
                    "content": [["type": "text", "text": "hello"]], "isError": false,
                ])
            }
        }
        let session = MCPClientSession(transport: transport, scope: .init(sessionID: UUID()))
        let result = try await session.callTool(name: "echo", arguments: ["text": "hello"])
        #expect(result["content"]?[0]?["text"]?.stringValue == "hello")
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func rootsListGetsWorktreeFileURL() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            }
        }
        let session = MCPClientSession(
            transport: transport,
            scope: .init(sessionID: UUID(), worktree: "/tmp/a folder"))
        _ = try await session.initialize()
        transport.feed(MCPJSONRPCRequest(id: .string("root-1"), method: "roots/list").jsonValue)
        #expect(await waitUntilMCP {
            transport.sentMessages.contains { $0["id"]?.stringValue == "root-1" && $0["result"] != nil }
        })
        let reply = try #require(transport.sentMessages.first { $0["id"]?.stringValue == "root-1" })
        #expect(reply["result"]?["roots"]?[0]?["uri"]?.stringValue == "file:///tmp/a%20folder")
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func unsupportedServerRequestsGetMethodNotFound() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            }
        }
        let session = MCPClientSession(transport: transport, scope: .init(sessionID: UUID()))
        _ = try await session.initialize()
        transport.feed(MCPJSONRPCRequest(
            id: .integer(71), method: "sampling/createMessage", params: [:]).jsonValue)
        transport.feed(MCPJSONRPCRequest(
            id: .integer(72), method: "elicitation/create", params: [:]).jsonValue)
        #expect(await waitUntilMCP {
            [71, 72].allSatisfy { id in
                transport.sentMessages.contains {
                    $0["id"]?.intValue == id && $0["error"]?["code"]?.intValue == -32601
                }
            }
        })
        await session.close()
    }

    @Test(.timeLimit(.minutes(1))) func requestTimeout() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            }
        }
        let session = MCPClientSession(
            transport: transport,
            scope: .init(sessionID: UUID()),
            timeouts: .init(otherNanoseconds: 20_000_000))
        do {
            _ = try await session.forward(method: "resources/read", params: [:])
            Issue.record("expected timeout")
        } catch let error as MCPClientError {
            #expect(error == .timeout(method: "resources/read"))
        }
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

    /// M3: a server that accepts `tools/call` and then never answers used to park the caller's
    /// continuation until the whole transport died. `tools/call` gets a budget of its own —
    /// generous, because a tool may legitimately run for minutes, but finite.
    @Test(.timeLimit(.minutes(1))) func toolCallHasItsOwnTimeoutBudget() async throws {
        let transport = FakeMCPClientTransport()
        transport.onSend = { message in
            // `initialize` is answered; `tools/call` is swallowed, like a wedged server.
            if message["method"]?.stringValue == "initialize" {
                transport.respond(to: message, result: Self.initializeResult())
            }
        }
        let session = MCPClientSession(
            transport: transport,
            scope: .init(sessionID: UUID()),
            // A long `other` budget so only the `tools/call` one can be what releases this.
            timeouts: .init(callToolNanoseconds: 30_000_000, otherNanoseconds: 60_000_000_000))
        let started = DispatchTime.now().uptimeNanoseconds
        await #expect(throws: MCPClientError.timeout(method: "tools/call")) {
            _ = try await session.callTool(name: "slow", arguments: [:])
        }
        #expect(DispatchTime.now().uptimeNanoseconds - started < 5_000_000_000)
        await session.close()
    }

    @Test func toolCallBudgetIsLongerThanAnOrdinaryRequestButStillFinite() {
        let timeouts = MCPClientRequestTimeouts.default
        #expect(timeouts.callToolNanoseconds == 900_000_000_000)
        #expect(timeouts.callToolNanoseconds > timeouts.otherNanoseconds)
    }

    private static func initializeResult(version: String = "2025-06-18") -> JSONValue {
        [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": true]],
            "serverInfo": ["name": "fixture", "version": "1.0"],
        ]
    }

    private static func tool(_ name: String) -> JSONValue {
        ["name": .string(name), "description": "fixture", "inputSchema": ["type": "object"]]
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

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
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
