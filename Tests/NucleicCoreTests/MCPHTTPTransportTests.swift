import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

@testable import NucleicCore

@Suite struct MCPHTTPTransportTests {
    @Test func parsesSSEFrames() throws {
        let values = try MCPHTTPTransport.parseSSE(
            "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"one\"}\n\n"
                + "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ok\":true}}\n\n")
        #expect(values.count == 2)
        #expect(values[0]["method"]?.stringValue == "one")
        #expect(values[1]["result"]?["ok"]?.boolValue == true)
    }

    @Test(.timeLimit(.minutes(1))) func echoesSessionAndProtocolHeadersAfterInitialize() async throws {
        let executor = StubMCPHTTPRequestExecutor(responses: [
            .response(
                status: 200,
                headers: ["Content-Type": "application/json", "Mcp-Session-Id": "session-123"],
                body: #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26"}}"#),
            .response(status: 202),
        ])
        let transport = MCPHTTPTransport(
            url: URL(string: "https://example.invalid/mcp")!, executor: executor)
        try await transport.start()
        try await transport.send(MCPJSONRPCRequest(
            id: .integer(1), method: "initialize", params: [:]).jsonValue)
        try await transport.send(MCPJSONRPCNotification(
            method: "notifications/initialized").jsonValue)

        let requests = await executor.requests
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "MCP-Protocol-Version") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Mcp-Session-Id") == "session-123")
        #expect(requests[1].value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-03-26")
        #expect(requests[1].value(forHTTPHeaderField: "Accept") == "application/json, text/event-stream")
        await transport.close()
    }

    @Test func legacyFallbackClassification() {
        #expect(MCPHTTPTransport.shouldUseLegacy(statusCode: 404, contentType: nil))
        #expect(MCPHTTPTransport.shouldUseLegacy(statusCode: 405, contentType: "text/plain"))
        #expect(MCPHTTPTransport.shouldUseLegacy(statusCode: 200, contentType: "text/html"))
        #expect(!MCPHTTPTransport.shouldUseLegacy(
            statusCode: 200, contentType: "application/json; charset=utf-8"))
        #expect(!MCPHTTPTransport.shouldUseLegacy(
            statusCode: 200, contentType: "text/event-stream"))
    }

    @Test(.timeLimit(.minutes(1))) func legacyFallbackLearnsPostEndpoint() async throws {
        let executor = StubMCPHTTPRequestExecutor(responses: [
            .response(status: 405),
            .response(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                body: "event: endpoint\ndata: /legacy/messages\n\n"),
            .response(status: 202),
        ])
        let transport = MCPHTTPTransport(
            url: URL(string: "https://example.invalid/mcp")!, executor: executor)
        try await transport.start()
        try await transport.send(MCPJSONRPCRequest(
            id: .integer(1), method: "initialize", params: [:]).jsonValue)

        let requests = await executor.requests
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "POST"])
        #expect(requests.last?.url?.absoluteString == "https://example.invalid/legacy/messages")
        await transport.close()
    }

    @Test(.timeLimit(.minutes(1))) func redactsAuthorizationFromDiagnostics() async throws {
        let secret = "Bearer never-log-this"
        let transport = MCPHTTPTransport(
            url: URL(string: "https://example.invalid/mcp")!,
            headers: ["Authorization": secret],
            executor: FailingMCPHTTPRequestExecutor(secret: secret))
        try await transport.start()
        do {
            try await transport.send(MCPJSONRPCRequest(
                id: .integer(1), method: "initialize", params: [:]).jsonValue)
            Issue.record("expected HTTP request to fail")
        } catch {}
        let diagnostics = transport.diagnosticLines.joined(separator: "\n")
        #expect(!diagnostics.contains(secret))
        #expect(diagnostics.contains("<redacted>"))
        await transport.close()
    }

    /// M7: a remote server can stream for as long as it likes and everything it sends is held in
    /// memory until the response completes. Past the cap that is a protocol violation, not a reason
    /// for the app to keep growing.
    @Test(.timeLimit(.minutes(1))) func oversizedJSONBodyFailsInsteadOfBuffering() async throws {
        let executor = StubMCPHTTPRequestExecutor(responses: [
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: String(repeating: "a", count: MCPHTTPTransport.maximumResponseBytes + 1))
        ])
        let transport = MCPHTTPTransport(
            url: URL(string: "https://example.invalid/mcp")!, executor: executor)
        try await transport.start()
        let expected = MCPClientError.protocolViolation(
            "MCP HTTP response exceeded the 8 MiB limit")
        await #expect(throws: expected) {
            try await transport.send(MCPJSONRPCRequest(
                id: .integer(1), method: "initialize", params: [:]).jsonValue)
        }
        await transport.close()
    }

    @Test(.timeLimit(.minutes(1))) func oversizedSSEEventFailsInsteadOfBuffering() async throws {
        // Well under the whole-response cap, so it is the per-event cap that has to catch this.
        let payload = String(repeating: "b", count: MCPHTTPTransport.maximumEventBytes + 1)
        let executor = StubMCPHTTPRequestExecutor(responses: [
            .response(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                body: "event: message\ndata: \(payload)\n\n")
        ])
        let transport = MCPHTTPTransport(
            url: URL(string: "https://example.invalid/mcp")!, executor: executor)
        try await transport.start()
        let expected = MCPClientError.protocolViolation(
            "MCP SSE event exceeded the 1024 KiB limit")
        await #expect(throws: expected) {
            try await transport.send(MCPJSONRPCRequest(
                id: .integer(1), method: "initialize", params: [:]).jsonValue)
        }
        await transport.close()
    }

    @Test func sseEventCapAppliesPerEventNotPerStream() throws {
        // Three events, each comfortably inside the cap, must not add up to a violation: the
        // accounting resets when an event is dispatched.
        let chunk = String(repeating: "c", count: 64)
        let text = (0..<3)
            .map { #"data: {"jsonrpc":"2.0","id":\#($0),"result":{"pad":"\#(chunk)"}}"# + "\n\n" }
            .joined()
        #expect(try MCPHTTPTransport.parseSSE(text).count == 3)
    }
}

private struct FailingMCPHTTPRequestExecutor: MCPHTTPRequestExecuting {
    var secret: String

    func stream(for request: URLRequest) async throws -> MCPHTTPResponseStream {
        throw Failure(detail: "request failed with \(secret)")
    }

    private struct Failure: LocalizedError, Sendable {
        var detail: String
        var errorDescription: String? { detail }
    }
}

private actor StubMCPHTTPRequestExecutor: MCPHTTPRequestExecuting {
    struct Stub: @unchecked Sendable {
        var status: Int
        var headers: [String: String]
        var body: String

        static func response(
            status: Int,
            headers: [String: String] = [:],
            body: String = ""
        ) -> Self {
            Self(status: status, headers: headers, body: body)
        }
    }

    private var stubs: [Stub]
    private(set) var requests: [URLRequest] = []

    init(responses: [Stub]) { stubs = responses }

    func stream(for request: URLRequest) async throws -> MCPHTTPResponseStream {
        requests.append(request)
        guard !stubs.isEmpty else {
            throw MCPClientError.protocolViolation("unexpected HTTP request")
        }
        let stub = stubs.removeFirst()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: stub.status,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers)!
        let lines = AsyncThrowingStream<String, Error> { continuation in
            for line in stub.body.components(separatedBy: "\n") { continuation.yield(line) }
            continuation.finish()
        }
        return MCPHTTPResponseStream(response: response, lines: lines)
    }
}
