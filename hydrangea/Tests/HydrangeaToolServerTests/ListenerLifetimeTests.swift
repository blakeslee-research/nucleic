import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaces
import Testing

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private typealias F = ToolServerFixtures

/// The control socket a container mounts must outlive a turn (so the container does), while no
/// request is served without a live lease's token. These pin both halves over a real Unix socket.
@Suite(.serialized) struct ListenerLifetimeTests {
    private static let guestPort: UInt16 = 7777

    private func containerRequest(session: SessionID = F.session) -> ToolEndpointRequest {
        F.request(F.container(), session: session)
    }

    private func callbacks() -> ToolEndpointCallbacks {
        ToolEndpointCallbacks(
            permissionPrompt: { _ in .deny(message: "no") },
            preToolUse: { _ in .allow },
            shellObserved: { _ in })
    }

    /// A server and the socket paths a test mints, both torn down however the body ends (a failed
    /// `#require` included): the listeners stop, and no socket, lock or scratch file stays behind.
    private func withServer(
        _ body: (ToolEndpointServer, SocketPaths) async throws -> Void
    ) async throws {
        let server = try F.server(guestBridgePort: Self.guestPort)
        let paths = SocketPaths()
        do {
            try await body(server, paths)
        } catch {
            await server.stop()
            paths.removeAll()
            throw error
        }
        await server.stop()
        paths.removeAll()
    }

    /// Bind `lease`'s run to `path` the way a workspace's control plane does, and retain it the way
    /// the container provider does.
    @discardableResult
    private func bind(
        _ server: ToolEndpointServer, _ lease: ToolEndpointLease, at path: String, retain: Bool = true
    ) async throws -> String {
        let binder = ToolServerEndpointBinder(server: server)
        let bound = try await binder.bind(
            WorkspaceEndpointRef(token: lease.token), to: .unixSocket(hostPath: path))
        if retain { #expect(await server.retainSocket(path, forToken: lease.token)) }
        guard case .unixSocket(let hostPath) = bound else { return "" }
        return hostPath
    }

    @Test("with no lease held, every request on the kept socket is refused exactly as an unknown token is")
    func aRequestWithNoLeaseHeldIsRefused() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let lease = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, lease, at: path)
            let client = TestHTTPClient(target: .unix(path))
            let before = try #require(fileIdentity(path))

            // Live: the lease's own token is served.
            #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 200)

            await server.release(lease)
            #expect(await server.activeLeaseCount == 0)
            #expect(await server.isListening(unixSocketPath: path))
            #expect(fileIdentity(path) == before)

            // Every route, for the finished lease's token, a stranger's and none: the same refusal an
            // unknown token gets, byte for byte.
            let post = [
                ("/mcp", F.rpc("ping")), ("/mcp", F.rpc("tools/list")),
                ("/mcp", F.rpc("tools/call", params: #"{"name":"approve","arguments":{}}"#)),
                ("/pre-tool-use", #"{"tool_name":"Bash","tool_input":{}}"#),
                ("/shell-event", #"{"events":[]}"#), ("/healthz", "{}"), ("/", "{}"),
            ]
            for (route, body) in post {
                let dead = try await client.post(route, json: body, bearer: lease.token)
                let stranger = try await client.post(route, json: body, bearer: "not-a-token")
                let none = try await client.post(route, json: body)
                #expect(dead.status == 401, "POST \(route) with a finished lease's token")
                #expect(dead.status == stranger.status && dead.body == stranger.body)
                #expect(none.status == stranger.status && none.body == stranger.body)
            }
            for route in ["/mcp", "/healthz", "/"] {
                let dead = try await client.get(route, bearer: lease.token)
                let stranger = try await client.get(route, bearer: "not-a-token")
                #expect(dead.status == stranger.status && dead.body == stranger.body)
                #expect(dead.status != 200)
            }
            // The same with an SSE-capable client (the streaming branch needs a live binding).
            let streamed = try await client.post(
                "/mcp", json: F.rpc("tools/call", params: #"{"name":"approve","arguments":{}}"#),
                bearer: lease.token, accept: "text/event-stream")
            #expect(streamed.status == 401)
            await server.stop()
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("a connection kept open across the release is refused on its next request")
    func aKeptAliveConnectionIsRefusedAfterRelease() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let lease = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, lease, at: path)
            let connection = try RawUnixConnection(path: path)
            defer { connection.close() }

            try await connection.send(Self.keepAliveRequest("/mcp", F.rpc("ping"), token: lease.token))
            #expect(await connection.readResponse()?.status == 200)
            await server.release(lease)
            // The release closes what the turn left connected; a client that still manages to send
            // gets the refusal or a closed connection, never a served reply and never silence:
            // `readResponse` is nil both when the peer closed and when its 10 s bound ran out, so
            // a nil is accepted only when the connection really has ended (a read after the end
            // returns it again at once; a hung server would time out here too).
            try? await connection.send(Self.keepAliveRequest("/mcp", F.rpc("ping"), token: lease.token))
            if let reply = await connection.readResponse() {
                #expect(reply.status == 401)
            } else {
                #expect(
                    await connection.waitForEnd(timeout: 2),
                    "no reply and the connection is still open: the server hung")
            }
        }
    }

    @Test("the next turn binds the same socket file; the finished lease's token stays dead")
    func theNextTurnBindsTheSameFile() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let first = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, first, at: path)
            let identity = try #require(fileIdentity(path))
            await server.release(first)

            let second = try await server.lease(containerRequest(), callbacks: callbacks())
            #expect(try await bind(server, second, at: path) == path)
            #expect(fileIdentity(path) == identity)
            let client = TestHTTPClient(target: .unix(path))
            #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: second.token).status == 200)
            #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: first.token).status == 401)
        }
    }

    @Test("an open stream ends the moment its lease is released, and the socket stays up")
    func anOpenStreamEndsWithItsLease() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let blocked = ToolEndpointCallbacks(permissionPrompt: { _ in
                // A person who never answers; the release cancels this.
                try? await Task.sleep(for: .seconds(120))
                return .deny(message: "late")
            })
            let lease = try await server.lease(containerRequest(), callbacks: blocked)
            try await bind(server, lease, at: path)
            let connection = try RawUnixConnection(path: path)
            defer { connection.close() }

            try await connection.send(
                Self.keepAliveRequest(
                    "/mcp",
                    F.rpc("tools/call", params: #"{"name":"approve","arguments":{"tool_name":"Bash","input":{}}}"#),
                    token: lease.token, accept: "text/event-stream"))
            #expect(await connection.readUntil("keepalive", timeout: 10))
            await server.release(lease)
            #expect(await connection.waitForEnd(timeout: 10), "the stream outlived its lease")
            #expect(await server.isListening(unixSocketPath: path))
        }
    }

    @Test("an SSE tool call is chunk-framed and keeps its connection for the next request, unless the client asked to close")
    func anSSEResponseKeepsTheConnectionAlive() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let lease = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, lease, at: path, retain: false)
            let call = F.rpc(
                "tools/call", params: #"{"name":"approve","arguments":{"tool_name":"Bash","input":{}}}"#)
            let terminator = "\r\n0\r\n\r\n"

            let reused = try RawUnixConnection(path: path)
            defer { reused.close() }
            try await reused.send(
                Self.keepAliveRequest("/mcp", call, token: lease.token, accept: "text/event-stream"))
            #expect(await reused.readUntil(terminator, timeout: 10))
            let stream = reused.text().lowercased()
            #expect(stream.contains("content-type: text/event-stream"))
            #expect(stream.contains("transfer-encoding: chunked"))
            #expect(stream.contains("connection: keep-alive"))
            #expect(stream.contains("data: "))
            reused.discard()
            try await reused.send(Self.keepAliveRequest("/mcp", F.rpc("ping"), token: lease.token))
            #expect(await reused.readResponse()?.status == 200)

            let closing = try RawUnixConnection(path: path)
            defer { closing.close() }
            try await closing.send(
                Self.keepAliveRequest(
                    "/mcp", call, token: lease.token, accept: "text/event-stream", connection: "close"))
            #expect(await closing.readUntil(terminator, timeout: 10))
            #expect(closing.text().lowercased().contains("connection: close"))
            #expect(await closing.waitForEnd(timeout: 10))
        }
    }

    @Test("a retained socket stops with its container, its session or the server; an unretained one with its last lease")
    func aRetainedSocketStopsWhenTheContainerSessionOrServerEnds() async throws {
        try await withServer { server, paths in
            let other = SessionID(rawValue: "6F0D1C2B-0000-4000-8000-0000000000D2")

            // The container stops: released at once when nothing holds it.
            let containerPath = paths.make()
            let a = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, a, at: containerPath)
            await server.release(a)
            #expect(await server.isListening(unixSocketPath: containerPath))
            await server.releaseRetainedSocket(containerPath)
            #expect(!(await server.isListening(unixSocketPath: containerPath)))
            #expect(!FileManager.default.fileExists(atPath: containerPath))

            // ... and when a lease still holds it, once that lease releases.
            let heldPath = paths.make()
            let b = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, b, at: heldPath)
            await server.releaseRetainedSocket(heldPath)
            #expect(await server.isListening(unixSocketPath: heldPath))
            await server.release(b)
            #expect(!(await server.isListening(unixSocketPath: heldPath)))
            #expect(!FileManager.default.fileExists(atPath: heldPath))

            // The session ends: only its own retained sockets go.
            let mine = paths.make()
            let theirs = paths.make()
            let c = try await server.lease(containerRequest(), callbacks: callbacks())
            let d = try await server.lease(containerRequest(session: other), callbacks: callbacks())
            try await bind(server, c, at: mine)
            try await bind(server, d, at: theirs)
            await server.release(c)
            await server.release(d)
            #expect(await server.isListening(unixSocketPath: mine))
            #expect(await server.isListening(unixSocketPath: theirs))
            await server.endSession(F.session)
            #expect(!(await server.isListening(unixSocketPath: mine)))
            #expect(await server.isListening(unixSocketPath: theirs))

            // The server stops: the rest goes, files included.
            await server.stop()
            #expect(!(await server.isListening(unixSocketPath: theirs)))
            #expect(!FileManager.default.fileExists(atPath: theirs))
            #expect(await server.unixSocketPaths.isEmpty)
        }
    }

    @Test("a socket nobody retained still closes with its last lease")
    func anUnretainedSocketClosesWithItsLastLease() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let lease = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, lease, at: path, retain: false)
            #expect(await server.isListening(unixSocketPath: path))
            await server.release(lease)
            #expect(!(await server.isListening(unixSocketPath: path)))
            #expect(!FileManager.default.fileExists(atPath: path))
            // Retaining needs a live lease that bound the socket.
            #expect(!(await server.retainSocket(path, forToken: lease.token)))
        }
    }

    @Test("a socket file replaced under the kept listener is noticed, and a live stranger's socket is not taken over")
    func aReplacedSocketFileIsNotServedAndNotClobbered() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let first = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, first, at: path)
            await server.release(first)
            let identity = try #require(fileIdentity(path))

            // Someone who can write the directory replaces the socket file with their own live listener.
            let stranger = try RawUnixListener(path: path + ".new")
            defer { stranger.close() }
            #expect(rename(path + ".new", path) == 0)
            #expect(fileIdentity(path) != identity)
            #expect(!(await server.isListening(unixSocketPath: path)))

            // The next turn cannot bind there: the bind is refused and the stranger's file is left alone.
            let second = try await server.lease(containerRequest(), callbacks: callbacks())
            await #expect(throws: (any Error).self) {
                _ = try await ToolServerEndpointBinder(server: server).bind(
                    WorkspaceEndpointRef(token: second.token), to: .unixSocket(hostPath: path))
            }
            #expect(stranger.stillAnswers(at: path))
            await server.release(second)
        }
    }

    // MARK: The kept listener admits only live tokens

    @Test("with no lease held, connections with made-up tokens and unfinished bodies take no handler slot and are refused at once, while a live token is served")
    func unknownTokensNeverTakeAHandlerSlot() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let finished = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, finished, at: path)
            await server.release(finished)
            // The kept listener has no holder now; a new turn's lease is the only live token.
            let live = try await server.lease(containerRequest(), callbacks: callbacks())
            let baseline = try #require(await server.listenerStats(unixSocketPath: path))
            #expect(baseline.peakActiveHandlers == 0)
            // What a live token is served, as the server has always served it, to compare with
            // what it is served while strangers are connected.
            let client = TestHTTPClient(target: .unix(path))
            let before = try await client.post("/mcp", json: F.rpc("ping"), bearer: live.token)
            #expect(before.status == 200)
            #expect(before.headers["content-type"] == "application/json")
            #expect(before.headers["connection"] == "keep-alive")
            #expect(before.headers["content-length"] == String(before.body.count))
            #expect(before.text == #"{"id":1,"jsonrpc":"2.0","result":{}}"#)

            // Made-up tokens (one connection without any) that declare a large body and send a byte.
            var strangers: [RawUnixConnection] = []
            defer { for stranger in strangers { stranger.close() } }
            for index in 0..<6 {
                let connection = try RawUnixConnection(path: path)
                strangers.append(connection)
                try await connection.send(
                    Self.unfinishedRequest(token: index == 5 ? nil : "made-up-\(index)"))
            }

            // A live token is served on the same listener while those are in flight ...
            let during = try await client.post("/mcp", json: F.rpc("ping"), bearer: live.token)
            #expect(during.status == before.status)
            #expect(during.headers == before.headers)
            #expect(during.body == before.body)
            // ... and every stranger is refused without its body.
            for (index, stranger) in strangers.enumerated() {
                #expect(await stranger.readResponse(timeout: 10)?.status == 401, "stranger \(index)")
            }

            // Only the live pings ever held a handler slot, one at a time.
            let stats = try #require(await server.listenerStats(unixSocketPath: path))
            #expect(stats.peakActiveHandlers == 1)
            #expect(await Self.eventually {
                await server.listenerStats(unixSocketPath: path)?.activeHandlers == 0
            })
            #expect(await Self.eventually {
                await server.listenerStats(unixSocketPath: path)?.activeConnections == 0
            }, "the refused connections were closed")
        }
    }

    @Test("a token is admitted from the moment its lease is returned until its release returns")
    func aTokenIsAdmittedExactlyWhileItsLeaseIsLive() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let first = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, first, at: path)
            await server.release(first)
            let client = TestHTTPClient(target: .unix(path))
            for round in 0..<20 {
                let lease = try await server.lease(containerRequest(), callbacks: callbacks())
                #expect(
                    try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 200,
                    "round \(round): a live lease refused")
                await server.release(lease)
                #expect(
                    try await client.post("/mcp", json: F.rpc("ping"), bearer: lease.token).status == 401,
                    "round \(round): a released lease admitted")
            }
        }
    }

    @Test("when the last lease of a kept socket releases, what connected during the turn is closed and the listener stays")
    func theLastReleaseClosesTheTurnsConnections() async throws {
        try await withServer { server, paths in
            let path = paths.make()
            let lease = try await server.lease(containerRequest(), callbacks: callbacks())
            try await bind(server, lease, at: path)
            let identity = try #require(fileIdentity(path))

            // One keep-alive connection that is idle, one that is in the middle of a request body.
            let idle = try RawUnixConnection(path: path)
            defer { idle.close() }
            try await idle.send(Self.keepAliveRequest("/mcp", F.rpc("ping"), token: lease.token))
            #expect(await idle.readResponse()?.status == 200)
            let partial = try RawUnixConnection(path: path)
            defer { partial.close() }
            try await partial.send(Self.unfinishedRequest(token: lease.token))
            // The server has both connections (an accept may still be in the backlog) and the
            // request in a handler.
            #expect(await Self.eventually {
                let stats = await server.listenerStats(unixSocketPath: path)
                return stats?.activeConnections == 2 && stats?.activeHandlers == 1
            })

            await server.release(lease)
            #expect(await idle.waitForEnd(timeout: 10), "an idle connection outlived the turn")
            #expect(await partial.waitForEnd(timeout: 10), "a half-sent request outlived the turn")
            #expect(await server.isListening(unixSocketPath: path))
            #expect(fileIdentity(path) == identity)

            // The listener itself is untouched: the next turn is served on it.
            let next = try await server.lease(containerRequest(), callbacks: callbacks())
            #expect(try await bind(server, next, at: path) == path)
            let client = TestHTTPClient(target: .unix(path))
            #expect(try await client.post("/mcp", json: F.rpc("ping"), bearer: next.token).status == 200)
        }
    }

    // MARK: The writer

    @Test("a keepalive asked for after a response has finished writes nothing after its terminating chunk")
    func aKeepaliveNeverFollowsTheTerminatingChunk() async throws {
        let paths = SocketPaths()
        defer { paths.removeAll() }
        let path = paths.make()
        let server = ControlSocketServer(handler: { _, writer in
            try? await writer.writeHead(
                status: 200, reason: "OK", headers: [("Content-Type", "text/plain")])
            try? await writer.writeBody(Data("hello".utf8))
            await writer.finish()
            // The timer's last fire, landing after the handler has ended the response.
            for _ in 0..<5 { writer.writeKeepaliveIfWritable(Data("KEEPALIVE".utf8)) }
        })
        _ = try await server.startUnix(path: path)
        defer { server.stop() }

        let connection = try RawUnixConnection(path: path)
        defer { connection.close() }
        try await connection.send(Self.keepAliveRequest("/", "{}", token: "t"))
        #expect(await connection.readUntil("\r\n0\r\n\r\n", timeout: 10))
        // Let the event loop run the late writes, if any would happen.
        try? await Task.sleep(for: .milliseconds(300))
        let text = connection.text()
        #expect(text.hasSuffix("\r\n0\r\n\r\n"), "bytes followed the terminating chunk")
        #expect(!text.contains("KEEPALIVE"))
    }

    // MARK: Helpers

    private static func keepAliveRequest(
        _ path: String, _ body: String, token: String, accept: String = "application/json",
        connection: String = "keep-alive"
    ) -> Data {
        var head = "POST \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: \(connection)\r\n"
        head += "Content-Type: application/json\r\nAccept: \(accept)\r\n"
        head += "Content-Length: \(body.utf8.count)\r\nAuthorization: Bearer \(token)\r\n\r\n"
        return Data((head + body).utf8)
    }

    /// A POST that declares a large body and sends only the first byte of it.
    private static func unfinishedRequest(token: String?) -> Data {
        var head = "POST /mcp HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n"
        head += "Content-Type: application/json\r\nContent-Length: 1000000\r\n"
        if let token { head += "Authorization: Bearer \(token)\r\n" }
        return Data((head + "\r\n{").utf8)
    }

    private static func eventually(
        timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

/// The socket paths one test minted, so they and their lock and scratch files go on every path.
private final class SocketPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func make() -> String {
        let path = F.socketPath()
        lock.withLock { paths.append(path) }
        return path
    }

    func removeAll() {
        for path in lock.withLock({ paths }) {
            for suffix in ["", ".lock", ".new"] { unlink(path + suffix) }
        }
    }
}

/// The file's identity as the container provider reads it: inode and change time, so a recreated
/// file that reuses an inode number still differs.
private func fileIdentity(_ path: String) -> String? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    #if canImport(Glibc)
    return "\(info.st_ino):\(info.st_ctim.tv_sec).\(info.st_ctim.tv_nsec)"
    #else
    return "\(info.st_ino):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    #endif
}

private func unixAddress(_ path: String) -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in bytes.enumerated() where index < raw.count - 1 { raw[index] = byte }
    }
    return address
}

private func makeUnixSocket() -> Int32 {
    #if canImport(Glibc)
    socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #else
    socket(AF_UNIX, SOCK_STREAM, 0)
    #endif
}

private func closeFD(_ descriptor: Int32) {
    #if canImport(Glibc)
    _ = Glibc.close(descriptor)
    #else
    _ = Darwin.close(descriptor)
    #endif
}

private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

/// A stranger's own listening socket, to stand where the tool server's file was.
private final class RawUnixListener: @unchecked Sendable {
    private let descriptor: Int32

    init(path: String) throws {
        descriptor = makeUnixSocket()
        var address = unixAddress(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else {
            closeFD(descriptor)
            throw TestHTTPClient.Failure.connect(errno)
        }
    }

    /// Whether a connect to `path` succeeds (it would, to this listener's backlog).
    func stillAnswers(at path: String) -> Bool {
        let probe = makeUnixSocket()
        defer { closeFD(probe) }
        var address = unixAddress(path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    func close() { closeFD(descriptor) }
}

/// One client connection that stays open across several exchanges. Blocking reads run on their own
/// threads (never the cooperative pool) and give up after a timeout.
private final class RawUnixConnection: @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: Data
    }

    private let descriptor: Int32
    private let lock = NSLock()
    private var buffered = Data()

    init(path: String) throws {
        descriptor = makeUnixSocket()
        var address = unixAddress(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            closeFD(descriptor)
            throw TestHTTPClient.Failure.connect(errno)
        }
        #if canImport(Darwin)
        // A write to a connection the server closed fails with EPIPE instead of killing the process.
        var noSigPipe: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    func close() { closeFD(descriptor) }

    /// Everything read so far and not yet discarded.
    func text() -> String { lock.withLock { String(decoding: buffered, as: UTF8.self) } }
    func discard() { lock.withLock { buffered.removeAll() } }

    func send(_ data: Data) async throws {
        let descriptor = descriptor
        let ok = await offPool { () -> Bool in
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    #if canImport(Glibc)
                    // MSG_NOSIGNAL: a closed peer is an EPIPE here, not a SIGPIPE for the whole run.
                    let sent = Glibc.send(
                        descriptor, raw.baseAddress! + offset, raw.count - offset,
                        Int32(MSG_NOSIGNAL))
                    #else
                    let sent = write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                    #endif
                    if sent <= 0 { return false }
                    offset += sent
                }
                return true
            }
        }
        guard ok else { throw TestHTTPClient.Failure.malformed }
    }

    /// Read until `needle` has arrived (true), or the peer ended or `timeout` seconds passed (false).
    func readUntil(_ needle: String, timeout: TimeInterval) async -> Bool {
        let target = Data(needle.utf8)
        return await offPool { [self] in
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                if lock.withLock({ buffered.range(of: target) != nil }) { return true }
                guard readChunk(until: deadline) == .data else { return false }
            }
        }
    }

    /// Read (and discard) until the peer closes: true; false when `timeout` seconds pass first.
    func waitForEnd(timeout: TimeInterval) async -> Bool {
        await offPool { [self] in
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                switch readChunk(until: deadline) {
                case .data: continue
                case .ended: return true
                case .timedOut: return false
                }
            }
        }
    }

    /// One complete `Content-Length` response, or nil when the peer ended or timed out first.
    func readResponse(timeout: TimeInterval = 10) async -> Reply? {
        await offPool { [self] in
            let deadline = Date().addingTimeInterval(timeout)
            let separator = Data("\r\n\r\n".utf8)
            while true {
                let snapshot = lock.withLock { buffered }
                if let split = snapshot.range(of: separator) {
                    let head = String(decoding: snapshot[snapshot.startIndex..<split.lowerBound], as: UTF8.self)
                    let lines = head.components(separatedBy: "\r\n")
                    let status = lines[0].split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
                    let length = lines.compactMap { line -> Int? in
                        let lower = line.lowercased()
                        guard lower.hasPrefix("content-length:") else { return nil }
                        return Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                    }.first ?? 0
                    if snapshot.count - split.upperBound >= length {
                        let end = snapshot.index(split.upperBound, offsetBy: length)
                        lock.withLock { buffered = Data(snapshot[end...]) }
                        return Reply(status: status, body: Data(snapshot[split.upperBound..<end]))
                    }
                }
                guard readChunk(until: deadline) == .data else { return nil }
            }
        }
    }

    private enum Chunk { case data, ended, timedOut }

    private func readChunk(until deadline: Date) -> Chunk {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return .timedOut }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining, 1) * 1000))
            if ready < 0, errno == EINTR { continue }
            if ready <= 0 { continue }
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = read(descriptor, &buffer, buffer.count)
            if count <= 0 { return .ended }
            lock.withLock { buffered.append(contentsOf: buffer[0..<count]) }
            return .data
        }
    }
}
