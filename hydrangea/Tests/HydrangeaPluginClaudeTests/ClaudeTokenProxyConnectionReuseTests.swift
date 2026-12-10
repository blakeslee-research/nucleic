import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import HydrangeaPluginClaude

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// OPT-0.4: one pooled upstream `URLSession` per proxy. The proxy used to build a session for every
// upstream call, so every model step paid for a new connection. Now a proxy owns one session whose
// connections are reused, and these tests pin both halves of that: the reuse, and the isolation
// that has to survive it (nothing but a connection is shared between two requests).
//
// The upstream is a keep-alive HTTP/1.1 server on 127.0.0.1 (an ephemeral port), written here
// because the suites' other fake answers one request per connection and does not count them.
// Every credential in these tests is an obviously fake string built at run time; no assertion
// compares or prints one (they compare to a Bool first).

// MARK: - A keep-alive upstream that counts connections

private final class PoolProbeServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [(name: String, value: String)]
        let body: Data

        func values(of name: String) -> [String] {
            headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value)
        }
    }

    enum Reply: Sendable {
        /// A complete response: `Content-Length` framed, connection kept alive.
        case ok(body: String, status: Int = 200, headers: [(String, String)] = [])
        /// The head and the first `prefix` bytes of `body` now; the rest when `release()` runs.
        case deferred(
            body: String, prefix: Int, status: Int = 200, headers: [(String, String)] = [])
        /// Read the request and never answer.
        case silence
        /// A head that promises 100 bytes, ten of them, then the connection closes.
        case truncated
        /// A complete response (as `.ok`), then the server closes the connection: the connection
        /// the client keeps for reuse is dead from here on.
        case okThenClose(body: String)
        /// Close the connection on receiving the request, without an answer: what an idle timeout
        /// that fires at the instant a request arrives looks like to the client.
        case dropConnection
    }

    typealias Responder = @Sendable (Request, Int) -> Reply

    private final class Core: @unchecked Sendable {
        let lock = NSLock()
        var accepted = 0
        var closed = 0
        var requests: [Request] = []
        var pending: [@Sendable () -> Void] = []
        var channels: [any Channel] = []
        let responder: Responder
        init(_ responder: @escaping Responder) { self.responder = responder }
    }

    let port: Int
    private let core: Core
    private let channel: any Channel

    init(_ responder: @escaping Responder) async throws {
        let core = Core(responder)
        self.core = core
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                core.lock.withLock {
                    core.accepted += 1
                    core.channels.append(child)
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(Handler(core: core))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else { throw ProbeError("no port bound") }
        self.port = port
    }

    var acceptedConnections: Int { core.lock.withLock { core.accepted } }
    /// Connections that are no longer open, whoever closed them.
    var closedConnections: Int { core.lock.withLock { core.closed } }
    var requests: [Request] { core.lock.withLock { core.requests } }
    var deferredCount: Int { core.lock.withLock { core.pending.count } }

    /// Writes the rest of every deferred response.
    func release() {
        let writers = core.lock.withLock { () -> [@Sendable () -> Void] in
            let all = core.pending
            core.pending.removeAll()
            return all
        }
        for write in writers { write() }
    }

    func shutdown() {
        let open = core.lock.withLock { core.channels }
        for channel in open { channel.close(promise: nil) }
        channel.close(promise: nil)
    }

    func waitUntil(
        timeout: Duration = .seconds(20), _ condition: @Sendable () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else { throw ProbeError("timed out waiting for the server") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    struct ProbeError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let core: Core
        private var buffer = Data()

        init(core: Core) { self.core = core }

        func channelInactive(context: ChannelHandlerContext) {
            core.lock.withLock { core.closed += 1 }
            context.fireChannelInactive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            buffer.append(contentsOf: bytes.readBytes(length: bytes.readableBytes) ?? [])
            while let (request, consumed) = Self.parse(buffer) {
                buffer = Data(buffer.dropFirst(consumed))
                let index = core.lock.withLock { () -> Int in
                    core.requests.append(request)
                    return core.requests.count - 1
                }
                respond(core.responder(request, index), context: context)
            }
        }

        private func respond(_ reply: Reply, context: ChannelHandlerContext) {
            switch reply {
            case .ok(let body, let status, let headers):
                write(Self.response(status: status, body: body, headers: headers), context)
            case .deferred(let body, let prefix, let status, let headers):
                let bytes = Data(body.utf8)
                let head = Self.head(status: status, length: bytes.count, headers: headers)
                write(head + bytes.prefix(prefix), context)
                let rest = Data(bytes.dropFirst(prefix))
                let loop = context.eventLoop
                let bound = NIOLoopBound(context, eventLoop: loop)
                core.lock.withLock {
                    core.pending.append {
                        loop.execute {
                            bound.value.writeAndFlush(
                                NIOAny(ByteBuffer(bytes: rest)), promise: nil)
                        }
                    }
                }
            case .silence:
                break
            case .truncated:
                let head = Self.head(status: 200, length: 100, headers: [])
                write(head + Data(repeating: 0x78, count: 10), context)
                context.close(promise: nil)
            case .okThenClose(let body):
                write(Self.response(status: 200, body: body, headers: []), context)
                context.close(promise: nil)
            case .dropConnection:
                context.close(promise: nil)
            }
        }

        private func write(_ data: Data, _ context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: data)), promise: nil)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            context.close(promise: nil)
        }

        /// A well-formed head: a status line, a `Content-Length`, and a `Content-Type` unless the
        /// reply names its own. A real upstream always names one, and Darwin's URL loading system
        /// withholds the head of a reply that has none until enough body bytes have arrived to
        /// sniff its type, so a head without one is held back (or, for a reply cut short, turned
        /// into a failed task) by the test server, not by the proxy.
        private static func head(status: Int, length: Int, headers: [(String, String)]) -> Data {
            var text = "HTTP/1.1 \(status) Probe\r\nContent-Length: \(length)\r\n"
            if !headers.contains(where: { $0.0.lowercased() == "content-type" }) {
                text += "Content-Type: application/json\r\n"
            }
            for (name, value) in headers { text += "\(name): \(value)\r\n" }
            return Data((text + "\r\n").utf8)
        }

        private static func response(
            status: Int, body: String, headers: [(String, String)]
        ) -> Data {
            let bytes = Data(body.utf8)
            return head(status: status, length: bytes.count, headers: headers) + bytes
        }

        /// One complete request from the front of `data` (head, then a `Content-Length` or
        /// chunked body) and how many bytes it took, or nil while it is incomplete.
        private static func parse(_ data: Data) -> (Request, Int)? {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let headText = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            var lines = headText.components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
            guard requestLine.count >= 2 else { return nil }
            var headers: [(name: String, value: String)] = []
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers.append(
                    (
                        String(line[..<colon]),
                        String(line[line.index(after: colon)...])
                            .trimmingCharacters(in: .whitespaces)
                    ))
            }
            let bodyStart = end.upperBound
            let lower = headers.map { ($0.name.lowercased(), $0.value.lowercased()) }
            if lower.contains(where: { $0.0 == "transfer-encoding" && $0.1.contains("chunked") }) {
                guard let (body, used) = dechunk(Data(data[bodyStart...])) else { return nil }
                return (
                    Request(
                        method: requestLine[0], path: requestLine[1], headers: headers, body: body),
                    bodyStart - data.startIndex + used
                )
            }
            let length = lower.first { $0.0 == "content-length" }.flatMap { Int($0.1) } ?? 0
            guard data.count - (bodyStart - data.startIndex) >= length else { return nil }
            let body = Data(data[bodyStart..<(bodyStart + length)])
            return (
                Request(method: requestLine[0], path: requestLine[1], headers: headers, body: body),
                bodyStart - data.startIndex + length
            )
        }

        /// The decoded body and the bytes the chunked framing took, or nil while incomplete.
        private static func dechunk(_ raw: Data) -> (Data, Int)? {
            let bytes = [UInt8](raw)
            var decoded = Data()
            var index = 0
            while true {
                guard let lineEnd = crlf(bytes, from: index) else { return nil }
                let sizeText = String(decoding: bytes[index..<lineEnd], as: UTF8.self)
                    .split(separator: ";").first.map(String.init) ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16)
                else { return nil }
                index = lineEnd + 2
                if size == 0 {
                    guard let trailerEnd = crlf(bytes, from: index) else { return nil }
                    return (decoded, trailerEnd + 2)
                }
                guard bytes.count >= index + size + 2 else { return nil }
                decoded.append(contentsOf: bytes[index..<(index + size)])
                index += size + 2
            }
        }

        private static func crlf(_ bytes: [UInt8], from start: Int) -> Int? {
            var index = start
            while index + 1 < bytes.count {
                if bytes[index] == 0x0D, bytes[index + 1] == 0x0A { return index }
                index += 1
            }
            return nil
        }
    }
}


// MARK: - Helpers

private func fakeSecret(_ role: String) -> String {
    "fake-\(role)-\(UUID().uuidString.lowercased())"
}

private func makeProxy(
    base: String, token: String? = nil
) -> ClaudeTokenProxy {
    var limits = ClaudeTokenProxy.LimitPolicy.phase1
    // A label of this test's own, so a refusal here never marks the process-wide proxy label.
    limits.listenerLabel = "test-pool-\(UUID().uuidString.prefix(8))"
    return ClaudeTokenProxy(
        tokenProvider: { token }, upstream: ClaudeTokenProxy.makeLiveUpstream(base: base),
        limitPolicy: limits)
}

private func clientSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    // The test's own client keeps no state either, or it would hand the proxy the very cookie or
    // cached answer the proxy is being checked not to keep.
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
}

/// One request to the proxy over a socket of the test's own, and what came back, read to the end of
/// the connection (the proxy answers `Connection: close`). Not a `URLSession`: on Darwin a client
/// session answers a Basic challenge by sending the request again, which would count a second
/// request at the upstream that the proxy never made.
private func rawCall(
    port: UInt16, method: String = "POST", path: String
) async throws -> (status: Int, body: String, headers: [String: String]) {
    final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let done: EventLoopPromise<Data>
        var data = Data()
        init(_ done: EventLoopPromise<Data>) { self.done = done }
        func channelRead(context: ChannelHandlerContext, data incoming: NIOAny) {
            var bytes = unwrapInboundIn(incoming)
            data.append(contentsOf: bytes.readBytes(length: bytes.readableBytes) ?? [])
        }
        func channelInactive(context: ChannelHandlerContext) { done.succeed(data) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            done.fail(error)
            context.close(promise: nil)
        }
    }
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    let done = loop.makePromise(of: Data.self)
    let channel = try await ClientBootstrap(group: loop)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(Collector(done))
            }
        }
        .connect(host: "127.0.0.1", port: Int(port)).get()
    let body = method == "POST" ? "{}" : ""
    let head =
        "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
        + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    try await channel.writeAndFlush(ByteBuffer(string: head)).get()
    let raw = try await done.futureResult.get()
    let separator = Data("\r\n\r\n".utf8)
    guard let end = raw.range(of: separator) else { return (0, "", [:]) }
    let lines = String(decoding: raw[..<end.lowerBound], as: UTF8.self)
        .components(separatedBy: "\r\n")
    let status = lines.first?.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] =
            line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    var payload = Data(raw[end.upperBound...])
    if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
        // The proxy frames a streamed body in chunks: decode them.
        var decoded = Data()
        var rest = payload[...]
        while let lineEnd = rest.range(of: Data("\r\n".utf8)) {
            let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16),
                size > 0, rest.distance(from: lineEnd.upperBound, to: rest.endIndex) >= size
            else { break }
            let start = lineEnd.upperBound
            decoded.append(rest[start..<rest.index(start, offsetBy: size)])
            rest = rest[start...].dropFirst(size + 2)
        }
        payload = decoded
    }
    return (status, String(decoding: payload, as: UTF8.self), headers)
}

private func call(
    _ session: URLSession, port: UInt16, method: String = "POST", path: String = "/v1/messages",
    bearer: String? = nil
) async throws -> (status: Int, body: String, headers: [String: String]) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
    request.httpMethod = method
    if method == "POST" { request.httpBody = Data("{}".utf8) }
    if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
    let (body, response) = try await session.data(for: request)
    let http = response as? HTTPURLResponse
    // Header names lower-cased: a name's case is the transport's to choose.
    var headers: [String: String] = [:]
    for (name, value) in http?.allHeaderFields ?? [:] {
        headers[String(describing: name).lowercased()] = String(describing: value)
    }
    return (http?.statusCode ?? 0, String(decoding: body, as: UTF8.self), headers)
}

private func upstreamRequest(path: String = "/v1/messages") -> ClaudeTokenProxy.UpstreamRequest {
    ClaudeTokenProxy.UpstreamRequest(method: "GET", path: path, headers: [], body: Data())
}

private func liveTaskCount(_ session: URLSession?) async -> Int {
    guard let session else { return 0 }
    return await withCheckedContinuation { continuation in
        session.getAllTasks { continuation.resume(returning: $0.count) }
    }
}

private func liveTasks(_ session: URLSession) async -> [URLSessionTask] {
    await withCheckedContinuation { continuation in
        session.getAllTasks { continuation.resume(returning: $0) }
    }
}

/// Waits until the transport's router has no registered task and the session has no live one.
private func expectIdle(
    session: URLSession?, router: UpstreamSessionRouter?, _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(20)
    while true {
        let registered = router?.registeredTaskCount ?? 0
        let live = await liveTaskCount(session)
        if registered == 0, live == 0 { return }
        guard clock.now < deadline else {
            Issue.record(
                "\(what): \(registered) registered and \(live) live tasks remain",
                sourceLocation: sourceLocation)
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func drain(_ response: ClaudeTokenProxy.UpstreamResponse) async throws -> Data {
    var data = Data()
    for try await chunk in response.body { data.append(chunk) }
    return data
}

// MARK: - Tests

struct ClaudeTokenProxyConnectionReuseTests {
    // MARK: Reuse

    @Test("five sequential proxied requests reach the upstream over one connection", .timeLimit(.minutes(2)))
    func consecutiveRequestsReuseOneConnection() async throws {
        let server = try await PoolProbeServer { _, _ in .ok(body: "ok") }
        defer { server.shutdown() }
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: fakeSecret("token"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let client = clientSession()
        defer { client.invalidateAndCancel() }

        for _ in 0..<5 {
            let answer = try await call(client, port: port)
            #expect(answer.status == 200)
        }

        #expect(server.requests.count == 5)
        // Before the pooled session each request opened its own connection: this was 5.
        #expect(server.acceptedConnections == 1)
        // The encoding rule of the live upstream is unchanged by the pool.
        let identity = server.requests.allSatisfy { $0.values(of: "accept-encoding") == ["identity"] }
        #expect(identity)
    }

    // MARK: Isolation between requests

    @Test("two requests with different bearers each reach the upstream with their own header only", .timeLimit(.minutes(2)))
    func twoLeasesNeverSeeEachOthersHeaders() async throws {
        let server = try await PoolProbeServer { request, _ in
            // Held until both of a pair have arrived, so the pair is in flight together.
            .deferred(body: "reply-for-\(request.path)", prefix: 0)
        }
        defer { server.shutdown() }
        // No token of the proxy's own: each client's `Authorization` goes upstream as it is.
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: nil)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let client = clientSession()
        defer { client.invalidateAndCancel() }
        let tokenA = fakeSecret("lease-a")
        let tokenB = fakeSecret("lease-b")

        for round in 0..<8 {
            let a = Task { try await call(client, port: port, path: "/a/\(round)", bearer: tokenA) }
            let b = Task { try await call(client, port: port, path: "/b/\(round)", bearer: tokenB) }
            try await server.waitUntil { server.deferredCount == 2 }
            server.release()
            let answerA = try await a.value
            let answerB = try await b.value
            // Each caller got the answer to its own request, never the other's.
            #expect(answerA.body == "reply-for-/a/\(round)")
            #expect(answerB.body == "reply-for-/b/\(round)")
        }

        for request in server.requests {
            let own = request.path.hasPrefix("/a/") ? tokenA : tokenB
            let other = request.path.hasPrefix("/a/") ? tokenB : tokenA
            let authorizations = request.values(of: "authorization")
            let ownOnly = authorizations == ["Bearer \(own)"]
            let sawOther = request.headers.contains { $0.value.contains(other) }
            #expect(ownOnly)
            #expect(!sawOther)
        }
        #expect(server.requests.count == 16)
        // The pool did its work across both credentials: far fewer connections than requests.
        #expect(server.acceptedConnections < 16)
    }

    @Test("no cookie, cached answer or challenge result of one request reaches the next", .timeLimit(.minutes(2)))
    func nothingButConnectionsIsSharedBetweenRequests() async throws {
        let server = try await PoolProbeServer { _, index in
            switch index {
            case 0:
                return .ok(
                    body: "first",
                    headers: [
                        ("Set-Cookie", "session=fake-cookie-value; Path=/"),
                        ("Cache-Control", "max-age=3600"), ("ETag", "\"fake-etag\""),
                    ])
            case 1:
                return .ok(
                    body: "challenge", status: 401,
                    headers: [("WWW-Authenticate", "Basic realm=\"probe\"")])
            default:
                return .ok(body: "later")
            }
        }
        defer { server.shutdown() }
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: nil)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let client = clientSession()
        defer { client.invalidateAndCancel() }

        // The first request is the only one that carries a credential.
        let first = try await call(
            client, port: port, method: "GET", path: "/v1/models", bearer: fakeSecret("only-once"))
        #expect(first.status == 200)
        // Cacheable, and the same URL: a URL cache would answer without reaching the server.
        // Over a socket of the test's own: a URLSession client would answer the Basic challenge
        // by sending the request again, and the upstream's count would show it.
        let second = try await rawCall(port: port, method: "GET", path: "/v1/models")
        #expect(second.status == 401)
        for _ in 0..<2 {
            let third = try await call(client, port: port, method: "GET", path: "/v1/models")
            #expect(third.status == 200)
        }

        #expect(server.requests.count == 4)
        let laterRequests = server.requests.dropFirst()
        let noState = laterRequests.allSatisfy { request in
            ["cookie", "authorization", "if-none-match", "if-modified-since"].allSatisfy {
                request.values(of: $0).isEmpty
            }
        }
        #expect(noState)
    }

    // MARK: Authentication challenges

    /// The ways an upstream (or a proxy on the way) can ask for a credential, which the URL loading
    /// system would otherwise answer on its own, by asking its stores and sending the request again.
    struct Challenge: Sendable, CustomTestStringConvertible {
        let label: String
        let status: Int
        let header: String
        let value: String
        /// Whether Darwin's URL loading system treats it as an authentication challenge (it does
        /// for Basic, Digest, NTLM and Negotiate from an origin; not for Bearer, and not for a 407
        /// when no proxy is configured), which the router answers by relaying the head only.
        let isSystemChallenge: Bool
        var testDescription: String { label }
    }

    static let challenges: [Challenge] = [
        Challenge(
            label: "401 Basic", status: 401, header: "WWW-Authenticate",
            value: "Basic realm=\"probe\"", isSystemChallenge: true),
        Challenge(
            label: "401 Bearer", status: 401, header: "WWW-Authenticate",
            value: "Bearer realm=\"probe\"", isSystemChallenge: false),
        Challenge(
            label: "401 Digest", status: 401, header: "WWW-Authenticate",
            value: "Digest realm=\"probe\", nonce=\"fake-nonce\", qop=\"auth\"",
            isSystemChallenge: true),
        Challenge(
            label: "401 NTLM", status: 401, header: "WWW-Authenticate", value: "NTLM",
            isSystemChallenge: true),
        Challenge(
            label: "401 Negotiate", status: 401, header: "WWW-Authenticate", value: "Negotiate",
            isSystemChallenge: true),
        Challenge(
            label: "407 Proxy-Authenticate", status: 407, header: "Proxy-Authenticate",
            value: "Basic realm=\"probe\"", isSystemChallenge: false),
    ]

    @Test("an upstream challenge reaches the client as it is and the request is sent once", .timeLimit(.minutes(2)), arguments: challenges)
    func anUpstreamChallengeIsRelayedAndNeverRetried(_ challenge: Challenge) async throws {
        let server = try await PoolProbeServer { _, _ in
            .ok(
                body: "challenge-body", status: challenge.status,
                headers: [(challenge.header, challenge.value)])
        }
        defer { server.shutdown() }
        let token = fakeSecret("token")
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: token)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        // A POST, as a model call is: sending it twice would bill twice. Over a socket of the
        // test's own: a URLSession client answers a Basic challenge by sending the request again.
        let answer = try await rawCall(port: port, path: "/v1/messages")

        #expect(answer.status == challenge.status)
        #expect(answer.headers[challenge.header.lowercased()] == challenge.value)
        // Darwin hands the router only the head of a challenged response: the body is not
        // available there, and the client gets an empty one. Everywhere else it is the upstream's.
        #if canImport(FoundationNetworking)
        #expect(answer.body == "challenge-body")
        #else
        #expect(answer.body == (challenge.isSystemChallenge ? "" : "challenge-body"))
        #endif
        // Late enough for a second send, if the system were going to make one.
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requests.count == 1)
        // The only credential upstream saw is the proxy's own bearer, once.
        let ownBearerOnly = server.requests.allSatisfy {
            $0.values(of: "authorization") == ["Bearer \(token)"]
        }
        #expect(ownBearerOnly)
    }

    @Test("two concurrent requests, one challenged and one answered, each get their own reply", .timeLimit(.minutes(2)))
    func aChallengeNeverReachesAnotherRequest() async throws {
        let server = try await PoolProbeServer { request, _ in
            request.path.hasPrefix("/denied/")
                ? .deferred(body: "denied-body", prefix: 0, status: 401, headers: [("WWW-Authenticate", "Basic realm=\"probe\"")])
                : .deferred(body: "fine-for-\(request.path)", prefix: 0)
        }
        defer { server.shutdown() }
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: fakeSecret("token"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        for round in 0..<8 {
            let denied = Task { try await rawCall(port: port, path: "/denied/\(round)") }
            let fine = Task { try await rawCall(port: port, path: "/fine/\(round)") }
            // Both are in flight on the one session before either is answered.
            try await server.waitUntil { server.deferredCount == 2 }
            server.release()
            let challenged = try await denied.value
            let answered = try await fine.value
            #expect(challenged.status == 401)
            #expect(challenged.headers["www-authenticate"] == "Basic realm=\"probe\"")
            #if canImport(FoundationNetworking)
            #expect(challenged.body == "denied-body")
            #else
            #expect(challenged.body == "")  // Darwin relays the head of a challenged reply only.
            #endif
            #expect(answered.status == 200)
            #expect(answered.headers["www-authenticate"] == nil)
            #expect(answered.body == "fine-for-/fine/\(round)")
        }

        try await Task.sleep(for: .milliseconds(300))
        // Each request reached the upstream exactly once.
        let paths = server.requests.map(\.path)
        #expect(paths.count == 16)
        #expect(Set(paths).count == 16)
    }

    // The router answers challenges on Darwin only (corelibs never reaches this code).
    #if !canImport(FoundationNetworking)
    @Test("TLS challenges get the system's own handling and every HTTP authentication challenge is cancelled")
    func challengesAreAnsweredByKind() {
        let tls = [
            NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate,
        ]
        for method in tls {
            #expect(
                UpstreamSessionRouter.disposition(forAuthenticationMethod: method)
                    == .performDefaultHandling)
        }
        let http = [
            NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
            NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate,
            NSURLAuthenticationMethodDefault, "a-method-nobody-has-heard-of",
        ]
        for method in http {
            // Cancelling is the only answer that stops the system sending the request again.
            #expect(
                UpstreamSessionRouter.disposition(forAuthenticationMethod: method)
                    == .cancelAuthenticationChallenge)
        }
    }
    #endif

    // MARK: A connection the server closed

    @Test("a streamed request sent after the server closed the idle pooled connection goes over a new one", .timeLimit(.minutes(2)))
    func aConnectionTheServerClosedIsNotReused() async throws {
        let server = try await PoolProbeServer { request, _ in
            request.path.hasPrefix("/close/") ? .okThenClose(body: "closing") : .ok(body: "ok")
        }
        defer { server.shutdown() }
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: fakeSecret("token"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let client = clientSession()
        defer { client.invalidateAndCancel() }

        for round in 0..<5 {
            // Answered, then closed by the server: the connection the pool keeps is dead.
            let first = try await call(client, port: port, path: "/close/\(round)")
            #expect(first.status == 200)
            try await server.waitUntil { server.closedConnections == round + 1 }
            try await Task.sleep(for: .milliseconds(200))
            // The next upload (a streamed body on Darwin) must not be put on the dead connection.
            let second = try await call(client, port: port, path: "/next/\(round)")
            #expect(second.status == 200)
        }

        #expect(server.requests.count == 10)
        // One connection per closed one, and the last one still open.
        #expect(server.acceptedConnections == 6)
    }

    @Test("a callback for a task that is not registered, or only shares its identifier, never reaches a request", .timeLimit(.minutes(2)))
    func callbacksAreRoutedByTheTaskThatOwnsThem() async throws {
        let body = String(repeating: "0123456789", count: 10)
        let server = try await PoolProbeServer { _, _ in .deferred(body: body, prefix: 5) }
        defer { server.shutdown() }
        let transport = UpstreamTransport()
        let live = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(server.port)")
        let response = try await transport.run { try await live(upstreamRequest()) }
        let session = try #require(transport.session)
        let router = try #require(transport.router)
        let owned = try #require(await liveTasks(session).first)

        // A task of another session with the same identifier as the live one, and one the router
        // never saw at all: every callback for them is dropped.
        let other = URLSession(configuration: .ephemeral)
        defer { other.invalidateAndCancel() }
        var lookalike = other.dataTask(with: URL(string: "http://127.0.0.1:1/")!)
        while lookalike.taskIdentifier < owned.taskIdentifier {
            lookalike = other.dataTask(with: URL(string: "http://127.0.0.1:1/")!)
        }
        #expect(lookalike.taskIdentifier == owned.taskIdentifier)
        let unknown = other.dataTask(with: URL(string: "http://127.0.0.1:1/")!)
        for stranger in [lookalike, unknown] {
            router.urlSession(other, dataTask: stranger, didReceive: Data("not-your-bytes".utf8))
            let disposition = DispositionBox()
            router.urlSession(
                other, dataTask: stranger,
                didReceive: URLResponse(
                    url: URL(string: "http://127.0.0.1:1/")!, mimeType: nil,
                    expectedContentLength: 0, textEncodingName: nil),
                completionHandler: { disposition.set($0) })
            #expect(disposition.value == .cancel)
            router.urlSession(other, task: stranger, didCompleteWithError: URLError(.badServerResponse))
        }
        #expect(router.registeredTaskCount == 1)

        server.release()
        let received = try await drain(response)
        #expect(String(decoding: received, as: UTF8.self) == body)
        try await expectIdle(session: session, router: router, "after the owner finished")
    }

    // MARK: Teardown

    @Test("the task map and the session are empty after a request ends by completion, failure, cancellation or shutdown", .timeLimit(.minutes(2)))
    func aRequestLeavesNoTaskBehindWhateverEndsIt() async throws {
        let server = try await PoolProbeServer { request, _ in
            switch request.path {
            case "/complete": return .ok(body: "done")
            case "/truncated": return .truncated
            case "/silent": return .silence
            default: return .deferred(body: String(repeating: "x", count: 1000), prefix: 5)
            }
        }
        defer { server.shutdown() }
        let transport = UpstreamTransport()
        let live = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(server.port)")

        // Completion.
        let done = try await transport.run { try await live(upstreamRequest(path: "/complete")) }
        #expect(String(decoding: try await drain(done), as: UTF8.self) == "done")
        let session = try #require(transport.session)
        let router = try #require(transport.router)
        try await expectIdle(session: session, router: router, "after completion")

        // Error: the connection closes mid-body.
        let truncated = try await transport.run { try await live(upstreamRequest(path: "/truncated")) }
        await #expect(throws: (any Error).self) { try await drain(truncated) }
        try await expectIdle(session: session, router: router, "after a failed body")

        // Cancellation of the body.
        let held = try await transport.run { try await live(upstreamRequest(path: "/held")) }
        // (The body's reader is cancelled: what the proxy does when its client goes away.)
        let reading = Task { try await drain(held) }
        try await Task.sleep(for: .milliseconds(100))
        reading.cancel()
        await #expect(throws: (any Error).self) { _ = try await reading.value }
        try await expectIdle(session: session, router: router, "after the body was cancelled")

        // Cancellation of the caller before any response head.
        let before = server.requests.count
        let waiting = Task {
            try await transport.run { try await live(upstreamRequest(path: "/silent")) }
        }
        try await server.waitUntil { server.requests.count > before }
        waiting.cancel()
        await #expect(throws: (any Error).self) { _ = try await waiting.value }
        try await expectIdle(session: session, router: router, "after the caller was cancelled")

        // Shutdown with a request in flight.
        let inFlight = try await transport.run { try await live(upstreamRequest(path: "/held")) }
        transport.shutdown()
        await #expect(throws: (any Error).self) { try await drain(inFlight) }
        try await expectIdle(session: session, router: router, "after shutdown")
    }

    @Test("stop() invalidates the session, a request after it fails cleanly, and start() serves again", .timeLimit(.minutes(2)))
    func shutdownInvalidatesTheSession() async throws {
        let server = try await PoolProbeServer { _, _ in .ok(body: "ok") }
        defer { server.shutdown() }
        let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)", token: fakeSecret("token"))
        let port = try await proxy.start()
        let client = clientSession()
        defer { client.invalidateAndCancel() }
        #expect(try await call(client, port: port).status == 200)
        let router = try #require(proxy.upstreamTransport.router)
        #expect(!router.isInvalidated)

        await proxy.stop()

        try await server.waitUntil { router.isInvalidated }
        #expect(proxy.upstreamTransport.session == nil)
        let live = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(server.port)")
        await #expect(throws: UpstreamTransportError.shutDown) {
            _ = try await proxy.upstreamTransport.run { try await live(upstreamRequest()) }
        }
        // Stopping again is harmless.
        await proxy.stop()

        // The same proxy started again gets a fresh session.
        let secondPort = try await proxy.start()
        defer { Task { await proxy.stop() } }
        #expect(try await call(client, port: secondPort).status == 200)
        let fresh = try #require(proxy.upstreamTransport.router)
        #expect(fresh !== router)
    }

    @Test("a proxy dropped without stop() is released and its session is invalidated", .timeLimit(.minutes(2)))
    func aDroppedProxyReleasesItsSession() async throws {
        let server = try await PoolProbeServer { _, _ in .ok(body: "ok") }
        defer { server.shutdown() }
        final class Probe: @unchecked Sendable {
            weak var proxy: ClaudeTokenProxy?
            weak var transport: UpstreamTransport?
            var router: UpstreamSessionRouter?
        }
        let probe = Probe()
        do {
            let proxy = makeProxy(base: "http://127.0.0.1:\(server.port)")
            probe.proxy = proxy
            probe.transport = proxy.upstreamTransport
            let live = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(server.port)")
            let response = try await proxy.upstreamTransport.run {
                try await live(upstreamRequest())
            }
            #expect(String(decoding: try await drain(response), as: UTF8.self) == "ok")
            probe.router = proxy.upstreamTransport.router
        }
        let router = try #require(probe.router)
        // The session keeps its delegate until it is invalidated; nothing else may keep the
        // transport, or the proxy, alive.
        try await server.waitUntil { probe.proxy == nil && probe.transport == nil }
        try await server.waitUntil { router.isInvalidated }
    }
}

private final class DispositionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var disposition: URLSession.ResponseDisposition?
    func set(_ value: URLSession.ResponseDisposition) { lock.withLock { disposition = value } }
    var value: URLSession.ResponseDisposition? { lock.withLock { disposition } }
}
