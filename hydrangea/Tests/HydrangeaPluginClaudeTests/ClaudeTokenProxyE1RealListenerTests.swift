import Foundation
import HydrangeaPluginKit
import Testing

@testable import HydrangeaPluginClaude

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

#if !os(Windows)

/// A loopback HTTP server that answers every request with a 307 to a fixed `Location`, and counts
/// the requests it served. Raw sockets on a detached thread (no NIO), so it is independent of the
/// code under test. It reads each request's head and `Content-Length` body before it answers.
final class E1RedirectingFake: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let location: String
    private let lock = NSLock()
    private var heads: [String] = []
    private var stopped = false

    init(location: String) throws {
        self.location = location
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw E1TestFailure("no socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw E1TestFailure("bind or listen failed")
        }
        var named = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &named) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard got == 0 else {
            close(fd)
            throw E1TestFailure("getsockname failed")
        }
        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: named.sin_port))
        Thread.detachNewThread { [self] in serveLoop() }
    }

    /// How many requests it served.
    var requestCount: Int { lock.withLock { heads.count } }
    /// Each request head it read.
    var requestHeads: [String] { lock.withLock { heads } }

    /// Stops accepting; the loop closes the listening socket within about 100 ms.
    func stop() { lock.withLock { stopped = true } }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func serveLoop() {
        defer { close(listenFD) }
        while !isStopped {
            var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 100) > 0 else { continue }
            let client = accept(listenFD, nil, nil)
            if client >= 0 { handle(client) }
        }
    }

    private func handle(_ client: Int32) {
        defer { close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let terminator = Data("\r\n\r\n".utf8)
        while true {
            let count = read(client, &chunk, chunk.count)
            if count <= 0 { return }
            received.append(contentsOf: chunk[0..<count])
            guard let end = received.range(of: terminator) else { continue }
            let head = String(decoding: received[received.startIndex..<end.lowerBound], as: UTF8.self)
            let declared =
                head.components(separatedBy: "\r\n")
                .compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else {
                        return nil
                    }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
            guard received.count - end.upperBound >= declared else { continue }
            lock.withLock { heads.append(head) }
            break
        }
        let reply =
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(location)\r\nContent-Length: 0\r\n"
            + "Connection: close\r\n\r\n"
        let bytes = Array(reply.utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { buffer in
                write(client, buffer.baseAddress! + offset, bytes.count - offset)
            }
            if sent <= 0 { return }
            offset += sent
        }
        shutdown(client, Int32(SHUT_WR))
        // Let the peer close first, so unread bytes never turn the close into a reset.
        while read(client, &chunk, chunk.count) > 0 {}
    }
}

// The real proxy code, end to end, on macOS and Linux: a real `ClaudeTokenProxy` on a temporary Unix
// socket over `makeLiveUpstream` (the URLSession bridge) wrapped in `guardedUpstream(.enforce)`, a
// loopback fake upstream, and raw requests through `E1UnixClient`. The Linux leg is the one that
// drives this code on corelibs. Every bearer is a sentinel built at run time and no assertion echoes
// one; every log line comes through an injected sink.

struct ClaudeTokenProxyE1RealListenerTests {
    /// Runs `body` with the proxy on a temporary socket, the fake upstream behind it and the log.
    private func withRealProxy(
        token: String?, policy: ClaudeTokenProxy.UpstreamPathPolicy = .enforce,
        label: String = e1Label(),
        _ body: (E1UnixClient, LoopbackHTTPFake, E1LogCapture) async throws -> Void
    ) async throws {
        let fake = try await LoopbackHTTPFake(.respondOnHead)
        defer { fake.shutdown() }
        let log = E1LogCapture()
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        // A label of this test's own, so its refusals never mark the process-wide proxy label.
        limits.listenerLabel = label
        let upstream = ClaudeTokenProxy.guardedUpstream(
            ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(fake.port)"),
            policy: policy, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
        let proxy = ClaudeTokenProxy(
            tokenProvider: { token }, upstream: upstream, limitPolicy: limits, log: log)
        try await e1WithUnixProxy(proxy) { client in
            try await body(client, fake, log)
        }
    }

    // MARK: EP1, ER4, ER5, ER9

    @Test("EP1, ER4, ER5: POST /v1/messages?beta=true with the stand-in arrives with the provider's bearer and the original query")
    func messagesArriveReBearered() async throws {
        let token = e1Sentinel()
        let leaseKey = ClaudeProxyLeaseKeys.keyPrefix + e1Sentinel()
        try await withRealProxy(token: token) { client, fake, log in
            let response = try await client.send(
                "POST /v1/messages?beta=true HTTP/1.1",
                headers: [
                    ("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)"),
                    (ClaudeTokenProxy.leaseKeyHeader, leaseKey),
                    ("Content-Type", "application/json"),
                    ("anthropic-version", "2023-06-01"),
                ], body: "{}")
            #expect(response?.status == 200)
            try await fake.observation.wait { !$0.requestHeads.isEmpty }
            let head = try #require(fake.observation.requestHeads.first).lowercased()
            #expect(head.hasPrefix("post /v1/messages?beta=true http/1.1\r\n"))
            e1Check(
                head.contains("authorization: bearer \(token.lowercased())\r\n"),
                "the sentinel bearer arrived")
            e1Check(
                !head.contains(ClaudeProxiedLogin.standIn),
                "the stand-in did not go upstream")
            e1Check(
                !head.contains(leaseKey.lowercased())
                    && !head.contains(ClaudeTokenProxy.leaseKeyHeader.lowercased()),
                "no lease key and no lease header went upstream")
            #expect(head.contains("anthropic-version: 2023-06-01\r\n"))
            // The head is on a loopback socket only: it names the fake's own host, never another.
            #expect(head.contains("host: 127.0.0.1:\(fake.port)\r\n"))
            e1Check(
                e1LeakCount(in: log.lines, of: [token, leaseKey, ClaudeProxiedLogin.standIn]) == 0,
                "no credential in any line")
        }
    }

    @Test("ER6: with no token the stand-in is still dropped and Anthropic would answer 401")
    func noTokenLeavesNoAuthorizationUpstream() async throws {
        try await withRealProxy(token: nil) { client, fake, _ in
            let response = try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")], body: "{}")
            #expect(response?.status == 200)
            try await fake.observation.wait { !$0.requestHeads.isEmpty }
            let head = try #require(fake.observation.requestHeads.first).lowercased()
            #expect(!head.contains("authorization:"))
            #expect(!head.contains(ClaudeProxiedLogin.standIn))
        }
    }

    // MARK: EP2, EP3

    @Test("EP2: HEAD /api/hello is answered locally and nothing reaches the fake")
    func helloIsAnsweredLocally() async throws {
        try await withRealProxy(token: e1Sentinel()) { client, fake, log in
            let response = try await client.send("HEAD /api/hello HTTP/1.1")
            let answer = try #require(response)
            #expect(answer.status == 200)
            #expect(answer.body.isEmpty)
            #expect(fake.observation.requestHeads.isEmpty)
            #expect(log.lines.isEmpty)
        }
    }

    @Test("EP3, LE1-2: GET /v1/models gets 403 and nothing reaches the fake")
    func modelsIsRefusedLocally() async throws {
        let token = e1Sentinel()
        let label = e1Label()
        try await withRealProxy(token: token, label: label) { client, fake, log in
            let response = try await client.send(
                "GET /v1/models?key=\(token) HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")])
            let answer = try #require(response)
            #expect(answer.status == 403)
            #expect(answer.text.contains("permission_error"))
            #expect(answer.text.contains("path not allowed by the local credential proxy"))
            #expect(fake.observation.requestHeads.isEmpty)
            #expect(log.lines == ["[path-refused] \(label) GET /v1/models enforced (+0 more)"])
            // The CLI does not retry a 403, so the refusal leaves no local-rejection mark.
            #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
            e1Check(
                e1LeakCount(in: log.lines + [answer.text], of: [token, "key="]) == 0,
                "the query reaches no line and no answer")
        }
    }

    @Test("EP3: other paths and methods are refused locally", arguments: [
        ("POST", "/v1/messages/count_tokens"), ("POST", "/v1/messages/"),
        ("POST", "/v1//messages"), ("GET", "/api/claude_cli/bootstrap"),
        ("POST", "/api/event_logging/v2/batch"), ("GET", "/v1/messages"),
    ])
    func otherPathsAreRefusedLocally(method: String, target: String) async throws {
        try await withRealProxy(token: e1Sentinel()) { client, fake, _ in
            let response = try await client.send(
                "\(method) \(target) HTTP/1.1", body: method == "POST" ? "{}" : "")
            #expect(response?.status == 403)
            #expect(fake.observation.requestHeads.isEmpty)
        }
    }

    @Test("EP3: under observe the same request is forwarded, with the bearer, and logged as observed")
    func observeForwardsAndLogs() async throws {
        let token = e1Sentinel()
        let label = e1Label()
        try await withRealProxy(token: token, policy: .observe, label: label) { client, fake, log in
            let response = try await client.send(
                "GET /v1/models HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")])
            #expect(response?.status == 200)
            try await fake.observation.wait { !$0.requestHeads.isEmpty }
            let head = try #require(fake.observation.requestHeads.first).lowercased()
            #expect(head.hasPrefix("get /v1/models http/1.1\r\n"))
            e1Check(
                head.contains("authorization: bearer \(token.lowercased())\r\n"),
                "the sentinel bearer arrived")
            #expect(log.lines == ["[path-refused] \(label) GET /v1/models observed (+0 more)"])
        }
    }

    // MARK: ER2 on the real listener

    @Test("ER2: CONNECT, absolute-form, authority-form and // targets are refused and nothing reaches the fake", arguments: [
        "CONNECT 127.0.0.1:{port} HTTP/1.1",
        "GET http://127.0.0.1:{port}/v1/messages HTTP/1.1",
        "GET @127.0.0.1:{port}/v1/messages HTTP/1.1",
        "GET //127.0.0.1:{port}/v1/messages HTTP/1.1",
        "CONNECT api.anthropic.com:443 HTTP/1.1",
    ])
    func hostileTargetsAreRefused(template: String) async throws {
        let token = e1Sentinel()
        try await withRealProxy(token: token) { client, fake, log in
            let line = template.replacingOccurrences(of: "{port}", with: String(fake.port))
            let response = try await client.send(
                line, headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")])
            if let response { #expect((400...499).contains(response.status)) }
            #expect(fake.observation.requestHeads.isEmpty)
            e1Check(
                e1LeakCount(in: log.lines, of: [token, "127.0.0.1:\(fake.port)"]) == 0,
                "no credential and no target text in a line")
        }
    }

    // MARK: ER9 at the URLSession bridge

    @Test("ER9: the live upstream refuses a target that could name another host, with a fixed error text", arguments: [
        "//127.0.0.1:1/x", "@127.0.0.1:1/x", "http://127.0.0.1:1/x", "127.0.0.1:1", "", "*",
        "/x#frag", "/a b", "/a\\b",
    ])
    func liveUpstreamRefusesForeignTargets(target: String) async throws {
        let fake = try await LoopbackHTTPFake(.respondOnHead)
        defer { fake.shutdown() }
        let upstream = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(fake.port)")
        let request = ClaudeTokenProxy.UpstreamRequest(
            method: "GET", path: target, headers: [], body: Data())
        do {
            _ = try await upstream(request)
            Issue.record("a foreign target must not be forwarded")
        } catch let error as ClaudeTokenProxy.ProxyError {
            #expect(error == .badUpstreamURL(ClaudeProxiedLogin.refusedTargetText))
            // The error's description carries the fixed text, never the target.
            let described = String(describing: error)
            #expect(described.contains(ClaudeProxiedLogin.refusedTargetText))
            #expect(target.isEmpty || !described.contains(target))
        }
        #expect(fake.observation.requestHeads.isEmpty)
    }

    @Test("ER9: percent-encoding and dot segments stay in the path and the host stays the base's")
    func liveUpstreamKeepsTheBaseHost() async throws {
        let fake = try await LoopbackHTTPFake(.respondOnHead)
        defer { fake.shutdown() }
        let upstream = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(fake.port)")
        let request = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/%2F%2Fevil.example/x?next=//evil.example",
            headers: [], body: Data("{}".utf8))
        let response = try await upstream(request)
        defer { response.cancelBody() }
        #expect(response.status == 200)
        try await fake.observation.wait { !$0.requestHeads.isEmpty }
        let head = try #require(fake.observation.requestHeads.first).lowercased()
        #expect(head.hasPrefix("post /v1/%2f%2fevil.example/x?next=//evil.example http/1.1\r\n"))
        #expect(head.contains("host: 127.0.0.1:\(fake.port)\r\n"))
    }

    // MARK: No redirects

    @Test(
        "ER9: a 307 from the upstream goes back to the client as it is and is never followed",
        .timeLimit(.minutes(1)))
    func upstreamRedirectIsNotFollowed() async throws {
        // The second listener is where the 307 points: it must record no request at all.
        let elsewhere = try await LoopbackHTTPFake(.respondOnHead)
        defer { elsewhere.shutdown() }
        let location = "http://127.0.0.1:\(elsewhere.port)/leak"
        let redirector = try E1RedirectingFake(location: location)
        defer { redirector.stop() }
        let token = e1Sentinel()
        let log = E1LogCapture()
        let label = e1Label()
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.listenerLabel = label
        let upstream = ClaudeTokenProxy.guardedUpstream(
            ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(redirector.port)"),
            policy: .enforce, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
        let proxy = ClaudeTokenProxy(
            tokenProvider: { token }, upstream: upstream, limitPolicy: limits, log: log)
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")], body: "{}")
        }
        let answer = try #require(response)
        // The client sees the 307 itself, with its Location, not what the Location names.
        #expect(answer.status == 307)
        #expect(answer.header("Location") == location)
        #expect(redirector.requestCount == 1)
        // A followed redirect would have reached the second listener before the 307 could be
        // delivered: it is quiet.
        #expect(elsewhere.observation.requestHeads.isEmpty)
        // The bearer went to the host the proxy was configured for, and only there.
        let head = try #require(redirector.requestHeads.first)
        e1Check(head.contains("Bearer \(token)"), "the first host got the provider's bearer")
        e1Check(
            e1LeakCount(in: log.lines + [answer.text], of: [token]) == 0,
            "no credential in a line or the answer")
    }

    @Test("ER3: over the real upstream the method-override headers never arrive", .timeLimit(.minutes(1)))
    func methodOverrideHeadersNeverArrive() async throws {
        try await withRealProxy(token: e1Sentinel()) { client, fake, _ in
            let response = try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [
                    ("X-HTTP-Method-Override", "DELETE"), ("X-HTTP-Method", "PUT"),
                    ("X-Method-Override", "PATCH"), ("anthropic-version", "2023-06-01"),
                ], body: "{}")
            #expect(response?.status == 200)
            try await fake.observation.wait { !$0.requestHeads.isEmpty }
            let head = try #require(fake.observation.requestHeads.first).lowercased()
            #expect(!head.contains("x-http-method"))
            #expect(!head.contains("x-method-override"))
            #expect(head.contains("anthropic-version: 2023-06-01\r\n"))
        }
    }
}

#endif
