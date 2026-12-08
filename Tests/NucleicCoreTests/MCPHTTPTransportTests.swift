import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

@testable import NucleicCore

@Suite struct MCPHTTPTransportTests {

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
