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

    // MARK: EP2, EP3

    // MARK: ER2 on the real listener

    // MARK: ER9 at the URLSession bridge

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
}

#endif
