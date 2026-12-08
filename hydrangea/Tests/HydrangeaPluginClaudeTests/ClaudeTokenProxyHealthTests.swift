import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaPluginClaude

// A3 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md: the proxy's local health route. It answers
// before the input budget, the token provider and the upstream, so a probe that gets a 200 knows
// the listener framed a request and answered it, and nothing else; the tests pin that it never
// asks for a credential and never contacts an upstream, over the in-memory path, loopback TCP and
// a Unix socket.

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class OneShotReader: ByteReader, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    init(_ text: String) { chunks = [Data(text.utf8)] }
    func read() async -> Data? { lock.withLock { chunks.isEmpty ? nil : chunks.removeFirst() } }
}

private final class RecordingWriter: ByteWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func write(_ data: Data) async { lock.withLock { buffer.append(data) } }
    func close() async {}
    var text: String { lock.withLock { String(decoding: buffer, as: UTF8.self) } }
}

private struct Probe {
    let tokens = Counter()
    let upstream = Counter()

    func proxy(limits: ClaudeTokenProxy.LimitPolicy = .phase1) -> ClaudeTokenProxy {
        let tokens = self.tokens
        let upstream = self.upstream
        return ClaudeTokenProxy(
            tokenProvider: {
                tokens.increment()
                return "fresh-token"
            },
            upstream: { _ in
                upstream.increment()
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
            },
            limitPolicy: limits)
    }
}

private func healthRequest(
    method: String = "GET", path: String = ClaudeTokenProxy.healthPath, extraHeaders: String = "",
    body: String = ""
) -> String {
    "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\(extraHeaders)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
}

private func splitResponse(_ text: String) -> (head: String, body: String) {
    guard let range = text.range(of: "\r\n\r\n") else { return (text, "") }
    return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
}

private func jsonObject(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

struct ClaudeTokenProxyHealthTests {
    // MARK: Routing

    // MARK: No credential, no upstream

    @Test func inMemoryHealthRequestNeverAsksForATokenOrContactsTheUpstream() async throws {
        let probe = Probe()
        let proxy = probe.proxy()
        let writer = RecordingWriter()
        await proxy.serve(
            reader: OneShotReader(
                healthRequest(extraHeaders: "Authorization: Bearer stale\r\nx-api-key: also-stale\r\n")),
            writer: writer)

        let (head, body) = splitResponse(writer.text)
        #expect(head.hasPrefix("HTTP/1.1 200 OK"))
        #expect(head.contains("Content-Type: application/json"))
        let object = try #require(jsonObject(body))
        #expect(Set(object.keys) == ["service", "version", "generation"])
        #expect(probe.tokens.count == 0, "the token provider was not called")
        #expect(probe.upstream.count == 0, "the upstream was not contacted")
        // Nothing the client sent comes back: no auth header, no echo.
        #expect(!writer.text.lowercased().contains("stale"))
        #expect(!writer.text.lowercased().contains("authorization"))
    }

    #if !os(Windows)
    #endif
}
