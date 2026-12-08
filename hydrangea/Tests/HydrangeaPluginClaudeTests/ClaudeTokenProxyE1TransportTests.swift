import Foundation
import HydrangeaPluginKit
import HydrangeaRuntime
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

@testable import HydrangeaPluginClaude

// Tables ER and EP at the proxy's two transports: the in-memory `serve(reader:writer:)` and the live
// transport on a temporary Unix socket, both over a recording fake upstream. Every credential is a
// sentinel built at run time; an assertion that involves one is a plain Boolean (`e1Check`), so a
// failure never echoes a sentinel, and every log line comes through an injected sink.

// MARK: - Shared support for the E1 suites

struct E1TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A fresh run-time sentinel: never a real credential, never printed.
func e1Sentinel() -> String { "SENT-" + UUID().uuidString }

/// `#expect` on a precomputed Boolean, so a failure shows the Boolean and `what`, never an operand
/// that holds a sentinel.
func e1Check(
    _ condition: Bool, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(condition, Comment(rawValue: what), sourceLocation: sourceLocation)
}

/// How many of `texts` contain any of `needles`.
func e1LeakCount(in texts: [String], of needles: [String]) -> Int {
    texts.filter { text in needles.contains { text.contains($0) } }.count
}

/// Polls `condition` every 10 ms until it holds; throws when `timeout` passes first. A condition
/// with a deadline, never a sleep as the assertion.
func e1WaitUntil(
    _ what: String, timeout: Duration = .seconds(10), _ condition: @Sendable () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        guard clock.now < deadline else { throw E1TestFailure("timed out waiting for: \(what)") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// The log sink every E1 test injects. Lines are read back by the test; nothing goes to standard
/// error.
final class E1LogCapture: HydrangeaLogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func log(_ level: HydrangeaLogLevel, _ message: String) {
        lock.withLock { recorded.append(message) }
    }

    var lines: [String] { lock.withLock { recorded } }

    func lines(containing marker: String) -> [String] {
        lines.filter { $0.contains(marker) }
    }
}

final class E1CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func bump() { lock.withLock { calls += 1 } }
    var count: Int { lock.withLock { calls } }
}

/// A token provider that suspends forever on a continuation nobody resumes until the test says so,
/// and ignores cancellation (it only records it): the broker's FIFO gate behaves the same way.
final class E1StuckProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var parkedContinuations: [CheckedContinuation<String?, Never>] = []
    private var cancelled = false
    private var released: String??

    var provider: ClaudeTokenProxy.TokenProvider {
        { await self.suspendUntilReleased() }
    }

    /// Whether a provider task was cancelled.
    var wasCancelled: Bool { lock.withLock { cancelled } }
    /// Whether a provider task is suspended on its continuation.
    var isWaiting: Bool { lock.withLock { !parkedContinuations.isEmpty } }

    /// Resumes every parked continuation (and any that parks later), so the abandoned tasks end.
    func release(with token: String?) {
        let parked = lock.withLock { () -> [CheckedContinuation<String?, Never>] in
            released = .some(token)
            let all = parkedContinuations
            parkedContinuations.removeAll()
            return all
        }
        for continuation in parked { continuation.resume(returning: token) }
    }

    private func suspendUntilReleased() async -> String? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (parked: CheckedContinuation<String?, Never>) in
                park(parked)
            }
        } onCancel: {
            markCancelled()
        }
    }

    private func park(_ parked: CheckedContinuation<String?, Never>) {
        let early = lock.withLock { () -> String?? in
            if let released { return released }
            parkedContinuations.append(parked)
            return nil
        }
        if let early { parked.resume(returning: early) }
    }

    private func markCancelled() { lock.withLock { cancelled = true } }
}

/// What a fake upstream saw of one request.
struct E1SeenRequest: Sendable {
    let method: String
    let path: String
    let headers: [(name: String, value: String)]

    func values(of name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    /// Every header value and name, for a leak scan.
    var allText: [String] { headers.flatMap { [$0.name, $0.value] } + [method, path] }
}

/// A fake upstream that records the requests it is given and answers a fixed response.
final class E1UpstreamRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [E1SeenRequest] = []
    private let status: Int
    private let body: Data

    init(status: Int = 200, body: String = "forwarded") {
        self.status = status
        self.body = Data(body.utf8)
    }

    var requests: [E1SeenRequest] { lock.withLock { seen } }
    var count: Int { lock.withLock { seen.count } }

    func upstream() -> ClaudeTokenProxy.Upstream {
        { [self] request in
            lock.withLock {
                seen.append(
                    E1SeenRequest(
                        method: request.method, path: request.path, headers: request.headers))
            }
            let reply = body
            return ClaudeTokenProxy.UpstreamResponse(
                status: status, headers: [],
                body: AsyncThrowingStream<Data, Error> { continuation in
                    if !reply.isEmpty { continuation.yield(reply) }
                    continuation.finish()
                })
        }
    }
}

final class E1ScriptedReader: ByteReader, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    init(_ chunks: [Data]) { self.chunks = chunks }
    func read() async -> Data? { next() }
    private func next() -> Data? {
        lock.withLock { chunks.isEmpty ? nil : chunks.removeFirst() }
    }
}

final class E1CollectingWriter: ByteWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func write(_ data: Data) async { append(data) }
    func close() async {}
    private func append(_ data: Data) { lock.withLock { buffer.append(data) } }
    var text: String { lock.withLock { String(decoding: buffer, as: UTF8.self) } }
}

/// One request as bytes: the request line, the headers, the body.
func e1RawRequest(
    _ requestLine: String, headers: [(String, String)] = [], body: String = ""
) -> Data {
    var text = "\(requestLine)\r\n"
    for (name, value) in headers { text += "\(name): \(value)\r\n" }
    text += "\r\n\(body)"
    return Data(text.utf8)
}

/// The proxy over `upstream`, a unique listener label, a shortenable token deadline.
func e1MakeProxy(
    label: String, provider: @escaping ClaudeTokenProxy.TokenProvider,
    upstream: @escaping ClaudeTokenProxy.Upstream, log: E1LogCapture,
    deadline: Duration = ClaudeProxiedLogin.tokenProviderDeadline
) -> ClaudeTokenProxy {
    var limits = ClaudeTokenProxy.LimitPolicy.phase1
    limits.listenerLabel = label
    return ClaudeTokenProxy(
        tokenProvider: provider, upstream: upstream, limitPolicy: limits, log: log,
        tokenProviderDeadline: deadline)
}

func e1Label() -> String { "e1-test-\(UUID().uuidString.prefix(8))" }

func e1Collect(_ response: ClaudeTokenProxy.UpstreamResponse) async throws -> Data {
    var collected = Data()
    for try await chunk in response.body { collected.append(chunk) }
    return collected
}

// MARK: - The in-memory transport

private let e1NonOriginRequestLines = [
    "CONNECT evil.example:443 HTTP/1.1",
    "GET http://evil.example/v1/messages HTTP/1.1",
    "GET @evil.example/v1/messages HTTP/1.1",
    "GET //evil.example/x HTTP/1.1",
    "POST * HTTP/1.1",
    "GET /v1\\messages HTTP/1.1",
    "POST /v1/messages#x HTTP/1.1",
]

struct ClaudeTokenProxyE1TransportTests {
    // MARK: ER2

    @Test(
        "ER2, LE1-1: a non-origin-form target or a CONNECT gets 400, nothing upstream, no token read",
        arguments: e1NonOriginRequestLines)
    func refusesNonOriginTargets(requestLine: String) async throws {
        let log = E1LogCapture()
        let upstream = E1UpstreamRecorder()
        let calls = E1CallCounter()
        let label = e1Label()
        let sentinel = e1Sentinel()
        let proxy = e1MakeProxy(
            label: label, provider: { calls.bump(); return sentinel },
            upstream: upstream.upstream(), log: log)
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    requestLine,
                    headers: [
                        ("Host", "evil.example"), ("Authorization", "Bearer \(sentinel)"),
                        ("Content-Length", "0"),
                    ])
            ]),
            writer: writer)

        #expect(writer.text.hasPrefix("HTTP/1.1 400 "))
        #expect(upstream.count == 0)
        #expect(calls.count == 0)
        let method = String(requestLine.split(separator: " ").first ?? "")
        #expect(
            log.lines
                == ["[target-refused] \(label) \(method) request target is not origin-form (+0 more)"])
        e1Check(
            e1LeakCount(in: log.lines + [writer.text], of: [sentinel, "evil.example"]) == 0,
            "no sentinel and no target text in a line or the answer")
    }

    // MARK: ER3 to ER6, ER8

    @Test("ER3, ER4, ER5: the upstream never sees a lease key or the stand-in, and gets the provider's bearer")
    func headersAreRewritten() async throws {
        let token = e1Sentinel()
        let leaseKey = ClaudeProxyLeaseKeys.keyPrefix + e1Sentinel()
        let apiKey = e1Sentinel()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { token }, upstream: upstream.upstream(),
            log: E1LogCapture())
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages?beta=true HTTP/1.1",
                    headers: [
                        ("Host", "127.0.0.1"),
                        ("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)"),
                        (ClaudeTokenProxy.leaseKeyHeader, leaseKey),
                        ("x-api-key", apiKey),
                        ("anthropic-beta", "oauth-2025-04-20"),
                        ("Content-Length", "2"),
                    ], body: "{}")
            ]),
            writer: E1CollectingWriter())

        let seen = try #require(upstream.requests.first)
        #expect(seen.path == "/v1/messages?beta=true")
        e1Check(seen.values(of: "authorization") == ["Bearer \(token)"], "exactly the provider's bearer")
        e1Check(
            seen.values(of: ClaudeTokenProxy.leaseKeyHeader).isEmpty, "the lease header is stripped")
        e1Check(
            e1LeakCount(
                in: seen.allText,
                of: [ClaudeProxiedLogin.standIn, leaseKey, ClaudeProxyLeaseKeys.keyPrefix]) == 0,
            "neither the stand-in nor a lease key goes upstream")
        // ER8: x-api-key is left as the client set it.
        e1Check(seen.values(of: "x-api-key") == [apiKey], "x-api-key is untouched")
        #expect(seen.values(of: "anthropic-beta") == ["oauth-2025-04-20"])
    }

    // MARK: ER7

    /// One bodyless `POST /v1/messages` through `proxy`'s in-memory transport; the answer's text.
    private static func serveMessages(_ proxy: ClaudeTokenProxy) async -> String {
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
            ]),
            writer: writer)
        return writer.text
    }

    // MARK: Forwarded headers

    // MARK: The upstream-failure line

    // MARK: Table EP: guardedUpstream

    private static func request(
        _ method: String, _ path: String, headers: [(name: String, value: String)] = []
    ) -> ClaudeTokenProxy.UpstreamRequest {
        ClaudeTokenProxy.UpstreamRequest(
            method: method, path: path, headers: headers, body: Data("{}".utf8))
    }

    @Test("LE1-2: a sentinel in a query or a header, or a forged line in a path, reaches no log line")
    func guardLinesCarryNoSecretAndCannotBeForged() async throws {
        let sentinel = e1Sentinel()
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let label = e1Label()
        let guarded = ClaudeTokenProxy.guardedUpstream(
            recorder.upstream(), policy: .enforce, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter(interval: .zero))
        _ = try await guarded(
            Self.request(
                "GET", "/v1/models?key=\(sentinel)",
                headers: [
                    (name: "Authorization", value: "Bearer \(sentinel)"),
                    (name: "anthropic-beta", value: sentinel),
                    (name: ClaudeTokenProxy.leaseKeyHeader, value: sentinel),
                ]))
        _ = try await guarded(
            Self.request("BREW", "/v1/x\n[path-refused] model-proxy POST /v1/messages enforced (+0 more)"))
        _ = try await guarded(Self.request("GET", "/caf\u{E9}/" + String(repeating: "a", count: 200)))

        #expect(log.lines.count == 3)
        e1Check(e1LeakCount(in: log.lines, of: [sentinel, "key="]) == 0, "no secret in any line")
        #expect(log.lines.allSatisfy { !$0.contains("\n") && !$0.contains("\r") })
        #expect(log.lines[1].hasPrefix("[path-refused] \(label) OTHER /v1/x?[path-refused]?model-proxy"))
        #expect(log.lines[2].contains("/caf?/"))
        #expect(log.lines[2].contains("…"))
    }
}

// MARK: - The live transport on a temporary Unix socket

#if !os(Windows)

/// A raw response: the status, the headers as sent, the body (chunked framing decoded).
struct E1RawResponse: Sendable {
    let status: Int
    let headers: [(name: String, value: String)]
    let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var text: String { String(decoding: body, as: UTF8.self) }
}

/// A minimal blocking HTTP/1.1 client over a Unix socket: it writes `raw` as it is (a test may send
/// a request line no HTTP client would), then reads until the peer closes or 15 s pass. On a
/// detached thread, so a blocked read never parks the cooperative pool.
struct E1UnixClient: Sendable {
    let socketPath: String

    /// The parsed response, or nil when the peer closed without a parseable one.
    func send(_ raw: Data) async throws -> E1RawResponse? {
        let path = socketPath
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try Self.blockingSend(raw, to: path) })
            }
        }
    }

    func send(_ requestLine: String, headers: [(String, String)] = [], body: String = "")
        async throws -> E1RawResponse?
    {
        var all = headers
        if !all.contains(where: { $0.0.caseInsensitiveCompare("host") == .orderedSame }) {
            all.append(("Host", "localhost"))
        }
        all.append(("Connection", "close"))
        if !body.isEmpty { all.append(("Content-Length", String(body.utf8.count))) }
        return try await send(e1RawRequest(requestLine, headers: all, body: body))
    }

    private static func blockingSend(_ raw: Data, to path: String) throws -> E1RawResponse? {
        #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw E1TestFailure("no socket") }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() where index < buffer.count - 1 {
                buffer[index] = byte
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw E1TestFailure("connect failed") }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        try raw.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let sent = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                guard sent > 0 else { throw E1TestFailure("write failed") }
                offset += sent
            }
        }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            received.append(contentsOf: chunk[0..<count])
        }
        return parse(received)
    }

    private static func parse(_ data: Data) -> E1RawResponse? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<split.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, let status = Int(statusLine[1]) else { return nil }
        var headers: [(name: String, value: String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append(
                (
                    name: String(line[..<colon]),
                    value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                ))
        }
        var body = Data(data[split.upperBound...])
        if headers.contains(where: {
            $0.name.lowercased() == "transfer-encoding" && $0.value.lowercased() == "chunked"
        }) {
            body = dechunk(body)
        }
        return E1RawResponse(status: status, headers: headers, body: body)
    }

    private static func dechunk(_ data: Data) -> Data {
        var output = Data()
        var rest = data[...]
        while let lineEnd = rest.range(of: Data("\r\n".utf8)) {
            let sizeText = String(decoding: rest[rest.startIndex..<lineEnd.lowerBound], as: UTF8.self)
            guard let size = Int(sizeText, radix: 16), size > 0 else { break }
            let start = lineEnd.upperBound
            guard rest.distance(from: start, to: rest.endIndex) >= size + 2 else { break }
            let end = rest.index(start, offsetBy: size)
            output.append(rest[start..<end])
            rest = rest[rest.index(end, offsetBy: 2)...]
        }
        return output
    }
}

/// Runs `body` with `proxy` listening on a fresh temporary Unix socket, stopping it and removing the
/// socket afterwards.
func e1WithUnixProxy<T>(
    _ proxy: ClaudeTokenProxy, _ body: (E1UnixClient) async throws -> T
) async throws -> T {
    let path = "/tmp/nuc-e1-\(UUID().uuidString.prefix(8)).sock"
    _ = try await proxy.start(unixSocketPath: path)
    do {
        let result = try await body(E1UnixClient(socketPath: path))
        await proxy.stopAndWait()
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
        return result
    } catch {
        await proxy.stopAndWait()
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
        throw error
    }
}

extension ClaudeTokenProxyE1TransportTests {
    // MARK: ER2 by raw request lines on the live transport

    // MARK: ER3 to ER6 on the live transport

    // MARK: ER7 on the live transport

}

#endif
