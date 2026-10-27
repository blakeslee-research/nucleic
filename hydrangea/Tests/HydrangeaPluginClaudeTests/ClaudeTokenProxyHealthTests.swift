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

/// One request over a Unix socket, read until the peer closes.
private func unixExchange(path: String, request: String) -> String {
    #if canImport(Glibc)
    let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamType = SOCK_STREAM
    #endif
    let fd = socket(AF_UNIX, streamType, 0)
    guard fd >= 0 else { return "" }
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    withUnsafeMutablePointer(to: &address.sun_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
            for (index, byte) in path.utf8CString.enumerated() { dest[index] = byte }
        }
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return "" }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let bytes = Array(request.utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        received.append(buffer, count: count)
    }
    return String(decoding: received, as: UTF8.self)
}

struct ClaudeTokenProxyHealthTests {
    // MARK: Routing

    @Test func healthRouteMatchesOnlyItsOwnPath() {
        #expect(ClaudeTokenProxy.isHealthRoute(path: "/__proxy/health"))
        #expect(ClaudeTokenProxy.isHealthRoute(path: "/__proxy/health?probe=1"))
        #expect(ClaudeTokenProxy.isHealthRoute(path: "/__proxy/health#x"))
        #expect(!ClaudeTokenProxy.isHealthRoute(path: "/__proxy/healthz"))
        #expect(!ClaudeTokenProxy.isHealthRoute(path: "/__proxy/health/"))
        #expect(!ClaudeTokenProxy.isHealthRoute(path: "/v1/__proxy/health"))
        #expect(!ClaudeTokenProxy.isHealthRoute(path: "/v1/messages?next=/__proxy/health"))
        #expect(!ClaudeTokenProxy.isHealthRoute(path: "/"))
    }

    @Test func theAnswerCarriesExactlyServiceVersionAndGeneration() throws {
        let framed = ClaudeTokenProxy.healthResponse(method: "GET", generation: 12)
        #expect(framed.status == 200)
        #expect(framed.contentType == "application/json")
        let object = try #require(jsonObject(String(decoding: framed.body, as: UTF8.self)))
        #expect(Set(object.keys) == ["service", "version", "generation"])
        #expect(object["service"] as? String == ClaudeTokenProxy.healthServiceName)
        #expect(object["version"] as? Int == ClaudeTokenProxy.healthSchemaVersion)
        #expect(object["generation"] as? Int == 12)
        #expect(ClaudeTokenProxy.healthServiceName == "claude-token-proxy")
        #expect(ClaudeTokenProxy.healthResponse(method: "HEAD", generation: 1).status == 200)
        #expect(ClaudeTokenProxy.healthResponse(method: "POST", generation: 1).status == 405)
        #expect(ClaudeTokenProxy.healthResponse(method: "DELETE", generation: 1).status == 405)
    }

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

    @Test func nonGetMethodsAreRefusedWithoutTouchingAnything() async {
        let probe = Probe()
        let proxy = probe.proxy()
        let writer = RecordingWriter()
        await proxy.serve(
            reader: OneShotReader(healthRequest(method: "POST", body: #"{"x":1}"#)), writer: writer)
        #expect(splitResponse(writer.text).head.hasPrefix("HTTP/1.1 405"))
        #expect(probe.tokens.count == 0)
        #expect(probe.upstream.count == 0)
    }

    @Test func otherPathsStillReachTheTokenProviderAndTheUpstream() async {
        let probe = Probe()
        let proxy = probe.proxy()
        await proxy.serve(
            reader: OneShotReader(healthRequest(method: "POST", path: "/v1/messages", body: "{}")),
            writer: RecordingWriter())
        #expect(probe.tokens.count == 1)
        #expect(probe.upstream.count == 1)
    }

    @Test func tcpHealthRequestAnswersWithoutCredentialOrUpstream() async throws {
        let probe = Probe()
        let proxy = probe.proxy()
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__proxy/health?probe=1")!)
        request.setValue("Bearer stale-token", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let object = try #require(jsonObject(String(decoding: data, as: UTF8.self)))
        #expect(Set(object.keys) == ["service", "version", "generation"])
        #expect(object["generation"] as? Int == 0, "a TCP-only listener has no unix generation")

        var head = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__proxy/health")!)
        head.httpMethod = "HEAD"
        let (headData, headResponse) = try await URLSession.shared.data(for: head)
        #expect((headResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(headData.isEmpty)

        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__proxy/health")!)
        post.httpMethod = "POST"
        post.httpBody = Data("{}".utf8)
        let (_, postResponse) = try await URLSession.shared.data(for: post)
        #expect((postResponse as? HTTPURLResponse)?.statusCode == 405)

        #expect(probe.tokens.count == 0)
        #expect(probe.upstream.count == 0)
    }

    #if !os(Windows)
    @Test func unixHealthRequestReportsTheListenerGenerationAndNeverTouchesTheUpstream() async throws {
        let probe = Probe()
        let proxy = probe.proxy()
        let path = "/tmp/pth-\(UUID().uuidString.prefix(8)).sock"
        let state = try await proxy.start(unixSocketPath: path)
        defer { Task { await proxy.stopAndWait() } }

        let answer = unixExchange(path: path, request: healthRequest())
        let (head, body) = splitResponse(answer)
        #expect(head.hasPrefix("HTTP/1.1 200 OK"), "\(answer)")
        let object = try #require(jsonObject(body))
        #expect(Set(object.keys) == ["service", "version", "generation"])
        #expect(object["generation"] as? Int == Int(state.generation))
        #expect(probe.tokens.count == 0)
        #expect(probe.upstream.count == 0)
    }

    @Test func healthAnswersEvenWhenTheInputBudgetIsExhausted() async throws {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.maximumBufferedInputBytes = 1024
        let probe = Probe()
        let proxy = probe.proxy(limits: limits)
        let path = "/tmp/pth-\(UUID().uuidString.prefix(8)).sock"
        _ = try await proxy.start(unixSocketPath: path)
        defer { Task { await proxy.stopAndWait() } }

        // A normal request declaring a body bigger than the budget is shed with a 503 ...
        let shed = unixExchange(
            path: path,
            request: "POST /v1/messages HTTP/1.1\r\nHost: x\r\nContent-Length: 4096\r\n\r\n")
        #expect(splitResponse(shed).head.hasPrefix("HTTP/1.1 503"), "\(shed)")
        // ... while the health route, which reserves nothing, still answers.
        let answer = unixExchange(
            path: path,
            request: "GET /__proxy/health HTTP/1.1\r\nHost: x\r\nContent-Length: 4096\r\n\r\n")
        #expect(splitResponse(answer).head.hasPrefix("HTTP/1.1 200 OK"), "\(answer)")
        #expect(probe.tokens.count == 0)
        #expect(probe.upstream.count == 0)
    }

    @Test func healthStopsAnsweringWhenTheListenerStops() async throws {
        let probe = Probe()
        let proxy = probe.proxy()
        let path = "/tmp/pth-\(UUID().uuidString.prefix(8)).sock"
        _ = try await proxy.start(unixSocketPath: path)
        #expect(unixExchange(path: path, request: healthRequest()).hasPrefix("HTTP/1.1 200"))
        await proxy.stopAndWait()
        #expect(unixExchange(path: path, request: healthRequest()).isEmpty, "a stopped listener cannot answer")
    }
    #endif
}
