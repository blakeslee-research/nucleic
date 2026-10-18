import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
/// A loopback token-injecting reverse proxy for Claude's API traffic.
///
/// The problem it solves: the host keeps the rotating refresh token broker-only and hands a session
/// only a *static* `CLAUDE_CODE_OAUTH_TOKEN`, fixed for the life of the `claude` process. Access
/// tokens are short-lived, so a single long turn can outlive its token and 401 mid-turn — and
/// `claude` can't self-refresh because it never held the refresh token. This proxy closes that gap
/// without loosening the security posture: `claude` is pointed at `http://127.0.0.1:<port>` via
/// `ANTHROPIC_BASE_URL`, and on **every request** the proxy overwrites the `Authorization` header
/// with a broker-fresh access token (``ClaudeCredentialBroker/freshAccessToken()``) before
/// forwarding to `https://api.anthropic.com`. The refresh token still never leaves the broker; a
/// mid-turn request simply picks up a freshly-rotated bearer.
///
/// The HTTP translation (parse request → rewrite auth → serialize the upstream response back, with
/// SSE streamed through untouched) is pure and unit-tested through an injected ``Upstream``; the
/// listeners (`AF_UNIX` for the container relay, loopback TCP for host runs) share the bounded,
/// event-driven ``ControlSocketServer`` transport with ``MCPApprovalServer``.
///
/// Diagnostics go to an injected ``HydrangeaLogSink`` (platform plan A2): the host's own init
/// overloads, declared host-side, pass its auth log, so this file names no host logger and can move
/// into the Claude plugin unchanged.
public actor ClaudeTokenProxy {
    /// Supplies the current access token to inject, refreshing through the host's own OAuth when near
    /// expiry. `nil` result ⇒ no subscription login (API-key mode or signed out); the proxy then
    /// forwards whatever `Authorization` the client sent, so an API key still works.
    public typealias TokenProvider = @Sendable () async -> String?

    /// One upstream round-trip, streamed. Injected so the HTTP translation is testable without the
    /// network; the default drives `URLSession` against `api.anthropic.com`.
    public typealias Upstream = @Sendable (_ request: UpstreamRequest) async throws -> UpstreamResponse

    /// The forwarded request as the proxy reconstructs it from the inbound connection.
    public struct UpstreamRequest: Sendable {
        public var method: String
        /// Path + query, e.g. `/v1/messages?beta=true`.
        public var path: String
        /// Header order preserved; `Authorization` already rewritten to the fresh bearer (or dropped
        /// when there is no bearer and the client sent none).
        public var headers: [(name: String, value: String)]
        public var body: Data
        private var streamingBody: StreamingRequestBody?
        /// Whether the *client* framed a body at all (RFC 9112 §6). On the live transport a
        /// streaming body is always constructed — even for a bodyless `GET`/`HEAD` — so the
        /// presence of `streamingBody` says nothing about whether an upload should be sent
        /// upstream; this does.
        private var hasDeclaredBody: Bool

        public init(
            method: String, path: String, headers: [(name: String, value: String)], body: Data
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
            self.streamingBody = nil
            self.hasDeclaredBody = !body.isEmpty
        }

        fileprivate init(
            method: String, path: String, headers: [(name: String, value: String)],
            streamingBody: StreamingRequestBody, hasDeclaredBody: Bool
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = Data()
            self.streamingBody = streamingBody
            self.hasDeclaredBody = hasDeclaredBody
        }

        /// Internal transport seam used by tests and the URLSession upload bridge. A live request
        /// has no aggregate `Data`; each call pulls at most one chunk from the client connection.
        func nextStreamingBodyChunk() async throws -> Data? {
            try await streamingBody?.next()
        }

        /// Materialize a live transport request for an upstream that must rewrite the complete JSON
        /// body. Buffered unit-test requests return their existing bytes unchanged.
        public func collectBody(maximumBytes: Int = 32 * 1024 * 1024) async throws -> Data {
            guard streamingBody != nil else { return body }
            var collected = Data()
            while let chunk = try await nextStreamingBodyChunk() {
                guard chunk.count <= maximumBytes - collected.count else {
                    throw ProxyError.upstreamBufferOverflow
                }
                collected.append(chunk)
            }
            return collected
        }

        /// An upload pump exists only when the client actually framed a body. Handing URLSession an
        /// `httpBodyStream` for a bodyless request makes it submit a chunked upload on a method
        /// that has no body, which api.anthropic.com's edge answers by resetting the connection.
        fileprivate func makeUploadPump() -> BoundPairUploadPump? {
            guard hasDeclaredBody, let streamingBody else { return nil }
            return BoundPairUploadPump(
                streamingBody, queueLabel: ClaudeTokenProxy.uploadPumpQueueLabel)
        }

        fileprivate func cancelStreamingBody() {
            streamingBody?.cancel()
        }
    }

    /// The upstream response, its body streamed so SSE (`text/event-stream`) flows to the client as
    /// it arrives rather than buffering a long-lived turn.
    public struct UpstreamResponse: Sendable {
        public var status: Int
        public var headers: [(name: String, value: String)]
        public var body: AsyncThrowingStream<Data, Error>
        fileprivate var cancelBodyProduction: (@Sendable () -> Void)?
        public init(
            status: Int, headers: [(name: String, value: String)],
            body: AsyncThrowingStream<Data, Error>
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.cancelBodyProduction = nil
        }

        fileprivate init(
            status: Int, headers: [(name: String, value: String)],
            body: AsyncThrowingStream<Data, Error>,
            cancelBodyProduction: @escaping @Sendable () -> Void
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.cancelBodyProduction = cancelBodyProduction
        }

        /// Stop an upstream body before consuming it (used when a header-only 401 is retried with
        /// the next translated-provider credential).
        public func cancelBody() {
            cancelBodyProduction?()
        }
    }

    /// Told, with this proxy's consumer label only, each time a request was served a broker token.
    /// Never given the token (C3 A6). The binder owns session attribution: the proxy has no request
    /// level session metadata (it does not authenticate inbound requests), so a host proxy built for
    /// one session binds that session's observer, and nothing else reports.
    public typealias CredentialServedObserver = @Sendable (_ consumer: String) -> Void
    public static let credentialConsumer = "claude-token-proxy"
    private var credentialServed: CredentialServedObserver?

    public func setCredentialServedObserver(_ observer: CredentialServedObserver?) {
        credentialServed = observer
    }

    private let tokenProvider: TokenProvider
    private let upstream: Upstream
    private let limitPolicy: LimitPolicy
    /// Where the proxy's token-free diagnostics go (upstream failures, pressure rejections).
    private let log: any HydrangeaLogSink
    private var controlTransport: ControlSocketServer?
    private static let bufferedInputBudget = ProxyBufferedInputBudget()

    /// Proxy-specific Phase-1 limits. `maximumRequestBytes` includes the HTTP head in the shared
    /// transport, so it carries one extra maximum-head allowance; the handler independently caps
    /// body bytes at exactly `maximumRequestBodyBytes`.
    struct LimitPolicy: Sendable {
        var transport: ControlSocketLimitPolicy
        var maximumRequestBodyBytes: Int
        /// Aggregate declared upload bytes admitted across every proxy instance in this process.
        /// Reserving before the first body read bounds both NIO's queued chunks and URLSession's
        /// one-chunk bridge even when all 128 service connections upload concurrently.
        var maximumBufferedInputBytes: Int
        /// How long the upstream may take to answer with response headers. Anthropic sends none
        /// until prefill finishes, which for a near-1M-token context takes well over 30 seconds
        /// even with a warm cache, so this must sit far above that. A shorter value turned every
        /// large-session request into a self-generated 502 retry loop.
        var upstreamHeaderDeadline: Duration
        var streamIdleLease: Duration

        static let phase1 = LimitPolicy(
            transport: ControlSocketLimitPolicy(
                serviceConnections: 128,
                tokenConnections: 8,
                tokenHandlers: 16,
                globalHandlers: 256,
                pipelinedRequests: 1,
                maximumHeaderBytes: 64 * 1024,
                maximumRequestBytes: (64 * 1024) + (32 * 1024 * 1024),
                outputHighWatermark: 4 * 1024 * 1024,
                outputLowWatermark: 1024 * 1024,
                headerIdleTimeout: .seconds(15),
                bodyIdleTimeout: .seconds(90),
                outputIdleTimeout: .seconds(90),
                requestTooLargeResponse: ClaudeTokenProxy.requestTooLargeResponse),
            maximumRequestBodyBytes: 32 * 1024 * 1024,
            maximumBufferedInputBytes: 64 * 1024 * 1024,
            upstreamHeaderDeadline: .seconds(300),
            streamIdleLease: .seconds(90))
    }

    public init(
        tokenProvider: @escaping TokenProvider,
        upstream: @escaping Upstream = ClaudeTokenProxy.liveUpstream,
        log: any HydrangeaLogSink
    ) {
        self.tokenProvider = tokenProvider
        self.upstream = upstream
        self.limitPolicy = .phase1
        self.log = log
    }

    init(
        tokenProvider: @escaping TokenProvider,
        upstream: @escaping Upstream,
        limitPolicy: LimitPolicy,
        log: any HydrangeaLogSink
    ) {
        self.tokenProvider = tokenProvider
        self.upstream = upstream
        self.limitPolicy = limitPolicy
        self.log = log
    }

    // MARK: - Request handling (pure; unit-tested over in-memory byte streams)

    /// Serve one client connection: read one HTTP/1.1 request, rewrite its auth, forward it, and
    /// stream the response back. One request per connection (`Connection: close`) — simplest correct
    /// framing for a mix of short JSON calls and long SSE streams, and `claude`'s pooled client just
    /// opens a fresh connection for the next request.
    func serve(reader: ByteReader, writer: ByteWriter) async {
        defer { Task { await writer.close() } }
        guard let request = await Self.readRequest(from: reader) else {
            await Self.writeSimpleResponse(400, "Bad Request", to: writer)
            return
        }
        guard request.body.count <= limitPolicy.maximumRequestBodyBytes else {
            await Self.writeRejectionResponse(
                limitPolicy.transport.requestTooLargeResponse, to: writer)
            return
        }
        // Overwrite Authorization with a broker-fresh bearer. When the broker has no token (API-key
        // mode / signed out) leave whatever the client sent, so an `ANTHROPIC_API_KEY` path is
        // untouched. `x-api-key` (API-key auth) is likewise left as the client set it.
        var headers = request.headers
        if let bearer = await tokenProvider(), !bearer.isEmpty {
            headers.removeAll { $0.name.caseInsensitiveCompare("authorization") == .orderedSame }
            headers.append((name: "Authorization", value: "Bearer \(bearer)"))
            credentialServed?(Self.credentialConsumer)
        }
        let forwarded = UpstreamRequest(
            method: request.method, path: request.path, headers: headers, body: request.body)

        let response: UpstreamResponse
        do {
            response = try await upstream(forwarded)
        } catch {
            log.error("Claude token proxy upstream failed: \(String(describing: error))")
            await Self.writeSimpleResponse(502, "Bad Gateway", to: writer)
            return
        }
        await Self.writeResponse(response, to: writer, log: log)
    }

    /// Live transport entry point. NIO has already framed the request head; consume its body one
    /// chunk at a time so there is exactly one pending inbound read and enforce the body-only cap
    /// independently of the transport's total-request ceiling.
    private func serve(
        _ incoming: ControlSocketRequest, writer: ControlSocketResponseWriter
    ) async {
        let declaredBodyBytes = incoming.headers["content-length"].flatMap(Int.init)
        if let declaredBodyBytes,
            declaredBodyBytes < 0 || declaredBodyBytes > limitPolicy.maximumRequestBodyBytes
        {
            try? await Self.writeRejectionResponse(
                limitPolicy.transport.requestTooLargeResponse, to: writer)
            await writer.finish(close: true)
            return
        }
        // A request carries a body only when it frames one — `Content-Length` greater than zero or
        // a `Transfer-Encoding` (RFC 9112 §6). This single signal both sizes the input reservation
        // and decides whether an upload is forwarded upstream at all; deriving it twice is what let
        // bodyless requests acquire a chunked upload and 502 (see `makeUploadPump`).
        let chunkedUpload = incoming.headers["transfer-encoding"] != nil
        let hasDeclaredBody = (declaredBodyBytes ?? 0) > 0 || chunkedUpload
        let reservationBytes: Int
        if !hasDeclaredBody {
            reservationBytes = 0
        } else if let declaredBodyBytes {
            reservationBytes = declaredBodyBytes
        } else {
            reservationBytes = limitPolicy.maximumRequestBodyBytes
        }
        guard let inputLease = Self.bufferedInputBudget.reserve(
            reservationBytes, limit: limitPolicy.maximumBufferedInputBytes)
        else {
            log.notice(
                "health_event=claude_token_proxy_input_pressure result=rejected status=503 requested_bytes=\(reservationBytes) budget_bytes=\(self.limitPolicy.maximumBufferedInputBytes)")
            try? await Self.writeSimpleResponse(503, "Service Unavailable", to: writer)
            await writer.finish(close: true)
            return
        }
        let streamingBody = StreamingRequestBody(
            incoming.body, maximumBytes: limitPolicy.maximumRequestBodyBytes, lease: inputLease)

        var headers = incoming.headers.compactMap { name, value -> (name: String, value: String)? in
            let lower = name.lowercased()
            guard lower != "host", lower != "connection", lower != "proxy-connection",
                lower != "transfer-encoding"
            else {
                return nil
            }
            return (name: name, value: value)
        }
        // Keep the token injection path byte-for-byte equivalent to the original translation:
        // replace every client Authorization field only when the broker supplies a non-empty token.
        if let bearer = await tokenProvider(), !bearer.isEmpty {
            headers.removeAll { $0.name.caseInsensitiveCompare("authorization") == .orderedSame }
            headers.append((name: "Authorization", value: "Bearer \(bearer)"))
            credentialServed?(Self.credentialConsumer)
        }
        let forwarded = UpstreamRequest(
            method: incoming.method, path: incoming.path, headers: headers,
            streamingBody: streamingBody, hasDeclaredBody: hasDeclaredBody)

        let response: UpstreamResponse
        defer { forwarded.cancelStreamingBody() }
        do {
            let upstream = self.upstream
            response = try await Self.withDeadline(
                limitPolicy.upstreamHeaderDeadline, error: .upstreamHeaderTimeout
            ) {
                try await upstream(forwarded)
            }
        } catch {
            log.error("Claude token proxy upstream failed: \(String(describing: error))")
            // A header timeout is the gateway giving up, not the upstream answering badly, so it
            // gets its own status; otherwise it reads as an Anthropic 502 in the client.
            if (error as? ProxyError) == .upstreamHeaderTimeout {
                try? await Self.writeSimpleResponse(504, "Gateway Timeout", to: writer)
            } else {
                try? await Self.writeSimpleResponse(502, "Bad Gateway", to: writer)
            }
            await writer.finish(close: true)
            return
        }

        do {
            try await Self.writeResponse(
                response, to: writer, idleLease: limitPolicy.streamIdleLease)
        } catch {
            // Once the upstream head is on the wire a 502 is no longer legal. Closing both the
            // response iterator (which cancels the live URLSession) and the downstream channel is
            // the only unambiguous failure signal for a truncated HTTP/SSE response.
            log.notice("Claude token proxy response stream ended early: \(String(describing: error))")
        }
        await writer.finish(close: true)
    }

    private static func writeResponse(
        _ response: UpstreamResponse,
        to writer: ControlSocketResponseWriter,
        idleLease: Duration
    ) async throws {
        defer { response.cancelBodyProduction?() }
        var headers: [(String, String)] = []
        for (name, value) in response.headers {
            let lower = name.lowercased()
            if lower == "content-length" || lower == "transfer-encoding"
                || lower == "content-encoding" || lower == "connection" { continue }
            headers.append((name, value))
        }
        headers.append(("Connection", "close"))
        try await writer.writeHead(
            status: response.status, reason: reasonPhrase(response.status), headers: headers)

        let iterator = ProxyResponseBodyIterator(response.body.makeAsyncIterator())
        while let chunk = try await withDeadline(idleLease, error: .streamIdleTimeout, operation: {
            try await iterator.next()
        }) {
            guard !chunk.isEmpty else { continue }
            try await withDeadline(idleLease, error: .streamIdleTimeout) {
                try await writer.writeBody(chunk)
            }
        }
    }

    private static func writeSimpleResponse(
        _ status: Int, _ phrase: String, to writer: ControlSocketResponseWriter
    ) async throws {
        let body = Data(phrase.utf8)
        try await writer.writeHead(
            status: status, reason: phrase,
            headers: [
                ("Content-Length", String(body.count)),
                ("Connection", "close"),
            ])
        try await writer.writeBody(body)
    }

    /// A cancellable structured race. The live upstream and body iterators propagate task
    /// cancellation into URLSession, so expiry tears down production rather than merely abandoning
    /// a Swift waiter.
    private static func withDeadline<T: Sendable>(
        _ duration: Duration,
        error timeoutError: ProxyError,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw timeoutError
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    /// Parse one HTTP/1.1 request: request line, headers, then a `Content-Length` body (the only
    /// framing `claude`'s client sends — JSON bodies with an explicit length, or no body). Returns
    /// nil on a malformed head or a truncated body.
    static func readRequest(from reader: ByteReader) async -> ParsedRequest? {
        let head = await readUntilDoubleCRLF(reader)
        guard let (headText, leftover) = head else { return nil }
        var lines = headText.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count >= 2 else { return nil }
        let method = requestLine[0]
        let path = requestLine[1]

        var headers: [(name: String, value: String)] = []
        var contentLength = 0
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            // Drop hop-by-hop / host-specific headers we re-derive; keep everything else (anthropic
            // beta, version, content-type, user-agent…) so the upstream sees an unchanged request.
            let lower = name.lowercased()
            if lower == "host" || lower == "connection" || lower == "proxy-connection" { continue }
            if lower == "content-length", let n = Int(value) { contentLength = n }
            headers.append((name: name, value: value))
        }

        var body = leftover
        while body.count < contentLength {
            guard let chunk = await reader.read(), !chunk.isEmpty else { return nil }
            body.append(chunk)
        }
        if body.count > contentLength { body = body.prefix(contentLength) }  // no pipelining
        return ParsedRequest(method: method, path: path, headers: headers, body: body)
    }

    /// A parsed inbound request (distinct from the auth-rewritten ``UpstreamRequest``).
    struct ParsedRequest: Sendable, Equatable {
        var method: String
        var path: String
        var headers: [(name: String, value: String)]
        var body: Data
        static func == (l: ParsedRequest, r: ParsedRequest) -> Bool {
            l.method == r.method && l.path == r.path && l.body == r.body
                && l.headers.count == r.headers.count
                && zip(l.headers, r.headers).allSatisfy { $0.name == $1.name && $0.value == $1.value }
        }
    }

    /// Serialize an upstream response back to the client: status line, headers (hop-by-hop and stale
    /// representation framing stripped), `Connection: close`, then the body chunks as they arrive.
    /// URLSession transparently decodes compressed upstream bodies, so forwarding the original
    /// `Content-Encoding` would make Claude's fetch decode those bytes a second time (`ZlibError`).
    static func writeResponse(
        _ response: UpstreamResponse, to writer: ByteWriter, log: any HydrangeaLogSink
    ) async {
        defer { response.cancelBodyProduction?() }
        var head = "HTTP/1.1 \(response.status) \(reasonPhrase(response.status))\r\n"
        for (name, value) in response.headers {
            let lower = name.lowercased()
            if lower == "content-length" || lower == "transfer-encoding"
                || lower == "content-encoding" || lower == "connection" { continue }
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        await writer.write(Data(head.utf8))
        do {
            for try await chunk in response.body where !chunk.isEmpty {
                await writer.write(chunk)
            }
        } catch {
            // The upstream stream faulted mid-body; we've already sent the head, so the best we can
            // do is close (below, via the caller's defer). The client sees a truncated stream.
            log.notice("Claude token proxy response stream ended early: \(String(describing: error))")
        }
    }

    static func writeSimpleResponse(_ status: Int, _ phrase: String, to writer: ByteWriter) async {
        let body = Data(phrase.utf8)
        let head = "HTTP/1.1 \(status) \(phrase)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        await writer.write(Data(head.utf8))
        await writer.write(body)
    }

    private static func writeRejectionResponse(
        _ response: ControlSocketRejectionResponse, to writer: ByteWriter
    ) async {
        var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        if let contentType = response.contentType { head += "Content-Type: \(contentType)\r\n" }
        head += "Connection: close\r\n\r\n"
        await writer.write(Data(head.utf8))
        if !response.body.isEmpty { await writer.write(response.body) }
    }

    private static func writeRejectionResponse(
        _ response: ControlSocketRejectionResponse, to writer: ControlSocketResponseWriter
    ) async throws {
        var headers = [
            ("Content-Length", String(response.body.count)),
            ("Connection", "close"),
        ]
        if let contentType = response.contentType {
            headers.append(("Content-Type", contentType))
        }
        try await writer.writeHead(
            status: response.status, reason: response.reason, headers: headers)
        if !response.body.isEmpty { try await writer.writeBody(response.body) }
    }

    /// Read from `reader` until the header terminator (`\r\n\r\n`), returning the header text (without
    /// the terminator) and any bytes already read past it (the start of the body). Nil on EOF first.
    private static func readUntilDoubleCRLF(_ reader: ByteReader) async -> (head: String, leftover: Data)? {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)
        // Bound the header size so a nonsense client can't grow the buffer without limit.
        let maxHead = 64 * 1024
        while buffer.count <= maxHead {
            if let range = buffer.range(of: terminator) {
                let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                let leftover = Data(buffer[range.upperBound...])
                return (head, leftover)
            }
            guard let chunk = await reader.read(), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
        return nil
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return status < 400 ? "OK" : "Error"
        }
    }

    static let requestTooLargeMessage =
        "This chat request is too large. Shorten the message, attach large content as a file, "
        + "or start a new chat, then try again."

    private static let requestTooLargeResponse = ControlSocketRejectionResponse(
        status: 413,
        reason: "Payload Too Large",
        contentType: "application/json",
        body: (try? TranslationErrors.envelope(
            status: 413,
            message: requestTooLargeMessage).encodedData()) ?? Data())

    // MARK: - Live upstream (URLSession → api.anthropic.com)

    /// Where forwarded requests go. Overridable via `ANTHROPIC_PROXY_UPSTREAM` for local testing;
    /// defaults to the real API base.
    public static let upstreamBase: String =
        ProcessInfo.processInfo.environment["ANTHROPIC_PROXY_UPSTREAM"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "https://api.anthropic.com"

    /// The default `Upstream`: forward to `api.anthropic.com` and stream the response body through
    /// a URLSession data delegate under watermark flow control.
    public static let liveUpstream: Upstream = makeLiveUpstream(base: upstreamBase)

    /// URLSession's idle timeout for forwarded requests: just past the header deadline so the
    /// deadline fires first and reports itself, while mid-stream silence is still bounded by
    /// `streamIdleLease`.
    static let upstreamRequestTimeout: TimeInterval = 330

    /// Internal seam so tests can run the real URLSession bridge against a loopback server.
    static func makeLiveUpstream(base: String) -> Upstream {
        { request in
            guard let url = URL(string: base + request.path) else {
                throw ProxyError.badUpstreamURL(request.path)
            }
            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = request.method
            // URLSession's 60s default would cut a long prefill off before the proxy's own
            // header deadline; the deadline stays the single authority on how long to wait.
            urlRequest.timeoutInterval = ClaudeTokenProxy.upstreamRequestTimeout
            for (name, value) in request.headers {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
            // Claude's fetch advertises gzip/br. URLSession decodes compressed responses before exposing
            // their bytes but can retain the upstream Content-Encoding header, which would make the
            // downstream fetch decompress the decoded stream again. Request identity as the primary
            // defense; writeResponse also drops stale encoding metadata defensively.
            urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let bodyPump = request.makeUploadPump()
            if let bodyPump {
                urlRequest.httpBodyStream = bodyPump.bodyStream
            } else if !request.body.isEmpty {
                urlRequest.httpBody = request.body
            }

            let (http, stream, bridge) = try await StreamingUpstreamTask.start(
                urlRequest, bodyPump: bodyPump)
            return UpstreamResponse(
                status: http.statusCode, headers: ClaudeTokenProxy.headerPairs(http), body: stream,
                cancelBodyProduction: { bridge.cancel() })
        }
    }

    private static func headerPairs(_ http: HTTPURLResponse?) -> [(name: String, value: String)] {
        guard let http else { return [] }
        return http.allHeaderFields.compactMap { key, value in
            guard let name = key as? String else { return nil }
            return (name: name, value: String(describing: value))
        }
    }

    public enum ProxyError: Error, Equatable {
        case badUpstreamURL(String)
        case listenerFailed(String)
        case upstreamHeaderTimeout
        case streamIdleTimeout
        case upstreamBufferOverflow
    }

    // MARK: - Listeners

    private func transportServer() -> ControlSocketServer {
        if let controlTransport { return controlTransport }
        let log = self.log
        let transport = ControlSocketServer(
            policy: limitPolicy.transport,
            onPressure: {
                log.notice(
                    "health_event=claude_token_proxy_transport_pressure result=rejected status=503")
            }
        ) { [weak self] request, writer in
            guard let self else {
                await writer.finish(close: true)
                return
            }
            await self.serve(request, writer: writer)
        }
        controlTransport = transport
        return transport
    }

    /// Start a loopback TCP listener for a host run. Returns the bound ephemeral port; point `claude`
    /// at `http://127.0.0.1:<port>` via `ANTHROPIC_BASE_URL`.
    @discardableResult
    public func start(host: String = "127.0.0.1") async throws -> UInt16 {
        try await transportServer().startTCP(host: host)
    }

    /// Start an `AF_UNIX` listener at `path` (the host end of a container's relayed proxy socket).
    public func start(unixSocketPath path: String) async throws {
        #if os(Windows)
        throw ProxyError.listenerFailed("the unix-socket token proxy does not exist on Windows")
        #else
        _ = try await transportServer().startUnix(path: path)
        #endif
    }

    /// Tear down every listener and every admitted proxy request. Idempotent.
    public func stop() {
        controlTransport?.stop()
        controlTransport = nil
    }
}

/// Process-wide admission budget for inbound upload bytes. A lease reserves the declared body size
/// before the transport begins forwarding; release is idempotent so EOF, cancellation, and error
/// paths can all close it without coordination.
private final class ProxyBufferedInputBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var reservedBytes = 0

    func reserve(_ bytes: Int, limit: Int) -> ProxyBufferedInputLease? {
        guard bytes >= 0, limit >= 0 else { return nil }
        lock.lock()
        guard reservedBytes <= limit - bytes else {
            lock.unlock()
            return nil
        }
        reservedBytes += bytes
        lock.unlock()
        return ProxyBufferedInputLease(bytes: bytes) { [weak self] releasedBytes in
            self?.release(releasedBytes)
        }
    }

    private func release(_ bytes: Int) {
        lock.lock()
        reservedBytes -= bytes
        lock.unlock()
    }
}

private final class ProxyBufferedInputLease: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int
    private let releaseHandler: @Sendable (Int) -> Void

    init(bytes: Int, releaseHandler: @escaping @Sendable (Int) -> Void) {
        self.bytes = bytes
        self.releaseHandler = releaseHandler
    }

    deinit { release() }

    func release() {
        lock.lock()
        let releasedBytes = bytes
        bytes = 0
        lock.unlock()
        if releasedBytes > 0 { releaseHandler(releasedBytes) }
    }
}

/// A single-consumer view of NIO's request body. Neither this object nor its URLSession bridge
/// aggregates chunks; the next socket chunk is requested only when URLSession calls `read`.
fileprivate final class StreamingRequestBody: @unchecked Sendable {
    private let body: ControlSocketRequestBody
    private let maximumBytes: Int
    private let lock = NSLock()
    private var receivedBytes = 0
    private var terminal = false
    private var lease: ProxyBufferedInputLease?

    init(
        _ body: ControlSocketRequestBody, maximumBytes: Int, lease: ProxyBufferedInputLease
    ) {
        self.body = body
        self.maximumBytes = maximumBytes
        self.lease = lease
    }

    func next() async throws -> Data? {
        guard !isFinished else { return nil }
        do {
            guard let chunk = try await body.next() else {
                finish()
                return nil
            }
            guard account(chunk.count) else {
                finish()
                throw ControlSocketServerError.requestTooLarge
            }
            return chunk
        } catch {
            finish()
            throw error
        }
    }

    func cancel() { finish() }

    /// True once the body ended, errored, or was cancelled. The upload pump polls this to bail out
    /// of a full transfer buffer that no reader will ever drain.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminal
    }

    private func account(_ bytes: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !terminal, receivedBytes <= maximumBytes - bytes else { return false }
        receivedBytes += bytes
        return true
    }

    private func finish() {
        lock.lock()
        guard !terminal else {
            lock.unlock()
            return
        }
        terminal = true
        let lease = self.lease
        self.lease = nil
        lock.unlock()
        lease?.release()
    }
}

#if !os(Linux)
/// Bridges the demand-driven NIO body into URLSession through a bound stream pair
/// (`Stream.getBoundStreams`).
///
/// URLSession must be handed a concrete Foundation `InputStream`: `NSInputStream` is a class
/// cluster, and CFNetwork's HTTP/2 submission path calls `CFReadStreamSetClient` on the body
/// stream, which toll-free-bridges into private concrete-class hooks that the abstract class stubs
/// with `NSRequestConcreteImplementation` — a custom subclass aborts the process the moment a body
/// is submitted over HTTP/2 (canary SIGABRT, 2026-08-06).
///
/// The pump pulls at most one NIO chunk at a time and copies it into the pair's bounded transfer
/// buffer, so host-side buffering stays capped at `transferBufferBytes` plus the chunk in flight
/// and backpressure is preserved in both directions. Writes are gated on `hasSpaceAvailable`
/// instead of blocking: a writer blocked on a full pair can only be woken by the reader, and
/// CFNetwork never opens the read end if the task dies before request submission.
fileprivate final class BoundPairUploadPump: @unchecked Sendable {
    /// Caps bytes staged between the NIO chunk in flight and CFNetwork's reads.
    private static let transferBufferBytes = 64 * 1024
    /// Re-check cadence while the transfer buffer is full.
    private static let spacePollNanoseconds: UInt64 = 20_000_000

    /// The concrete input stream handed to `URLRequest.httpBodyStream`.
    let bodyStream: InputStream
    private let writeEnd: OutputStream
    private let source: StreamingRequestBody
    /// Confines all `writeEnd` operations; streams are not thread-safe. Its label is host data.
    private let queue: DispatchQueue
    /// Accessed only on `queue`; makes normal EOF and cancellation teardown idempotent.
    private var writeEndClosed = false

    init(_ source: StreamingRequestBody, queueLabel: String) {
        queue = DispatchQueue(label: queueLabel)
        var readEnd: InputStream?
        var writeEnd: OutputStream?
        Stream.getBoundStreams(
            withBufferSize: Self.transferBufferBytes, inputStream: &readEnd, outputStream: &writeEnd)
        guard let readEnd, let writeEnd else {
            preconditionFailure("Stream.getBoundStreams produced nil streams")
        }
        self.bodyStream = readEnd
        self.writeEnd = writeEnd
        self.source = source
    }

    /// Starts pumping chunks. `onSourceFailure` fires when the NIO side errors mid-body (client
    /// disconnect, body cap); the caller must cancel the URLSession task so the truncated upload
    /// fails fast instead of ending in a clean-looking EOF.
    func start(onSourceFailure: @escaping @Sendable () -> Void) {
        queue.async {
            guard !self.source.isFinished else {
                self.closeWriteEndOnQueue()
                return
            }
            self.writeEnd.open()
        }
        Task {
            var sourceFailed = false
            do {
                while let chunk = try await self.source.next() {
                    guard await self.write(chunk) else {
                        self.source.cancel()
                        break
                    }
                }
            } catch {
                sourceFailed = true
            }
            if sourceFailed { onSourceFailure() }
            await self.closeWriteEnd()
        }
    }

    /// Stops the NIO producer and severs the bound pair from its write end. CFNetwork exclusively
    /// owns closing `bodyStream` after request submission; closing that read end concurrently with
    /// `RequestBodyStream::cleanup()` corrupts CFStream cleanup state (canary SIGSEGV, 2026-08-08).
    func cancel() {
        source.cancel()
        queue.async { self.closeWriteEndOnQueue() }
    }

    /// Copies `chunk` into the transfer buffer, yielding between partial writes until the reader
    /// makes room. Returns false when the read end is gone or the request was torn down.
    private func write(_ chunk: Data) async -> Bool {
        var offset = 0
        while offset < chunk.count {
            let writeOffset = offset
            let step: Int = await withCheckedContinuation { continuation in
                queue.async {
                    guard !self.source.isFinished, !self.writeEndClosed else {
                        continuation.resume(returning: -1)
                        return
                    }
                    guard self.writeEnd.hasSpaceAvailable else {
                        continuation.resume(returning: 0)
                        return
                    }
                    let written = chunk.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return self.writeEnd.write(
                            base.assumingMemoryBound(to: UInt8.self) + writeOffset,
                            maxLength: chunk.count - writeOffset)
                    }
                    continuation.resume(returning: written)
                }
            }
            if step > 0 {
                offset += step
            } else if step == 0 {
                // Buffer full. URLSession opens and drains the read end once the connection is
                // up; if the request died first, the source goes terminal and we bail out.
                if source.isFinished { return false }
                try? await Task.sleep(nanoseconds: Self.spacePollNanoseconds)
            } else {
                return false
            }
        }
        return true
    }

    private func closeWriteEnd() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.closeWriteEndOnQueue()
                continuation.resume()
            }
        }
    }

    private func closeWriteEndOnQueue() {
        guard !writeEndClosed else { return }
        writeEndClosed = true
        writeEnd.close()
    }
}
#else
/// Bridges the demand-driven NIO body into swift-corelibs-foundation's URLSession upload stream.
/// Each synchronous read pulls at most one NIO chunk, preserving backpressure without relying on
/// Darwin's unavailable `Stream.getBoundStreams` concrete CFStream pair.
fileprivate final class BoundPairUploadPump: @unchecked Sendable {
    let bodyStream: InputStream
    private let stream: DemandDrivenUploadStream

    /// `queueLabel` names the Darwin pump's queue; this leg has none.
    init(_ source: StreamingRequestBody, queueLabel: String) {
        let stream = DemandDrivenUploadStream(source)
        self.stream = stream
        self.bodyStream = stream
    }

    func start(onSourceFailure: @escaping @Sendable () -> Void) {
        stream.start(onSourceFailure: onSourceFailure)
    }

    func cancel() {
        stream.close()
    }
}

/// URLSession's upload API is synchronous at the `InputStream` boundary. This adapter blocks its
/// worker only while one async NIO body read is outstanding, then exposes just that chunk.
fileprivate final class DemandDrivenUploadStream: InputStream {
    private let coordinator: DemandDrivenUploadCoordinator

    init(_ source: StreamingRequestBody) {
        self.coordinator = DemandDrivenUploadCoordinator(source)
        super.init(data: Data())
    }

    func start(onSourceFailure: @escaping @Sendable () -> Void) {
        coordinator.start(onSourceFailure: onSourceFailure)
    }

    override func open() { coordinator.open() }
    override func close() { coordinator.close() }
    override var streamStatus: Stream.Status { coordinator.status }
    override var streamError: Error? { coordinator.error }
    override var hasBytesAvailable: Bool { coordinator.hasBytesAvailable }
    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        coordinator.read(buffer, maxLength: len)
    }
}

/// `InputStream` inherits an explicitly unavailable Sendable conformance, so the asynchronous fetch
/// lives in this separately synchronized coordinator rather than capturing the stream subclass.
private final class DemandDrivenUploadCoordinator: @unchecked Sendable {
    private let source: StreamingRequestBody
    private let condition = NSCondition()
    private var statusValue: Stream.Status = .notOpen
    private var errorValue: Error?
    private var buffered: Data?
    private var bufferedOffset = 0
    private var fetchInFlight = false
    private var onSourceFailure: (@Sendable () -> Void)?

    init(_ source: StreamingRequestBody) {
        self.source = source
    }

    func start(onSourceFailure: @escaping @Sendable () -> Void) {
        condition.lock()
        self.onSourceFailure = onSourceFailure
        condition.unlock()
    }

    func open() {
        condition.lock()
        if statusValue == .notOpen { statusValue = .open }
        condition.broadcast()
        condition.unlock()
    }

    func close() {
        condition.lock()
        statusValue = .closed
        buffered = nil
        onSourceFailure = nil
        condition.broadcast()
        condition.unlock()
        source.cancel()
    }

    var status: Stream.Status {
        condition.lock()
        defer { condition.unlock() }
        return statusValue
    }

    var error: Error? {
        condition.lock()
        defer { condition.unlock() }
        return errorValue
    }

    var hasBytesAvailable: Bool {
        condition.lock()
        defer { condition.unlock() }
        return buffered != nil || statusValue == .open || statusValue == .reading
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        guard len > 0 else { return 0 }
        condition.lock()
        if statusValue == .notOpen { statusValue = .open }
        while buffered == nil && statusValue != .atEnd && statusValue != .closed
            && statusValue != .error
        {
            if !fetchInFlight {
                fetchInFlight = true
                statusValue = .reading
                Task { [source] in
                    let result: Result<Data?, Error>
                    do { result = .success(try await source.next()) }
                    catch { result = .failure(error) }
                    self.accept(result)
                }
            }
            condition.wait()
        }
        guard let data = buffered else {
            let result = statusValue == .error ? -1 : 0
            condition.unlock()
            return result
        }
        let count = min(len, data.count - bufferedOffset)
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            buffer.update(
                from: base.assumingMemoryBound(to: UInt8.self) + bufferedOffset, count: count)
        }
        bufferedOffset += count
        if bufferedOffset == data.count {
            buffered = nil
            bufferedOffset = 0
            statusValue = .open
        }
        condition.unlock()
        return count
    }

    private func accept(_ result: Result<Data?, Error>) {
        condition.lock()
        fetchInFlight = false
        guard statusValue != .closed else {
            condition.broadcast()
            condition.unlock()
            return
        }
        let failureCallback: (@Sendable () -> Void)?
        switch result {
        case .success(.some(let data)) where !data.isEmpty:
            buffered = data
            bufferedOffset = 0
            statusValue = .open
            failureCallback = nil
        case .success(.some):
            statusValue = .open
            failureCallback = nil
        case .success(.none):
            statusValue = .atEnd
            failureCallback = nil
        case .failure(let error):
            errorValue = error
            statusValue = .error
            failureCallback = onSourceFailure
            onSourceFailure = nil
        }
        condition.broadcast()
        condition.unlock()
        failureCallback?()
    }
}
#endif

/// Demand-driven URLSession delegate bridge for one streamed upstream request. Incoming chunks
/// queue under watermark flow control: the data task runs freely until
/// `suspendHighWatermarkBytes` are buffered, suspends, and resumes once the downstream writer
/// drains the queue below `resumeLowWatermarkBytes`. `URLSessionTask.suspend()` is asynchronous —
/// CFNetwork still delivers every `didReceive` it already read off the socket — so post-suspend
/// deliveries are expected and buffered; only a queue past `bufferHardLimitBytes` (a producer that
/// ignores suspension outright) aborts the stream. Treating the first post-suspend delivery as
/// fatal was the canary bug that truncated live SSE turns (`upstreamBufferOverflow`, 2026-08-06).
private final class StreamingUpstreamTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Body = AsyncThrowingStream<Data, Error>

    /// Suspend the upstream task once this many bytes wait on the downstream writer.
    private static let suspendHighWatermarkBytes = 4 * 1024 * 1024
    /// Resume it once the queue drains below this.
    private static let resumeLowWatermarkBytes = 1024 * 1024
    /// Overshoot allowance past the high watermark for CFNetwork's in-flight deliveries.
    private static let bufferHardLimitBytes = 64 * 1024 * 1024

    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bodyContinuation: CheckedContinuation<Data?, Error>?
    /// FIFO of chunks received ahead of downstream demand. Invariant: `bodyContinuation` is only
    /// parked while this is empty, so delivery order is buffer-drain first, then direct hand-off.
    private var bufferedChunks: [Data] = []
    private var bufferedBytes = 0
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var uploadPump: BoundPairUploadPump?
    private var finished = false
    private var bodyProductionSuspended = false
    private var terminalError: Error?

    static func start(
        _ request: URLRequest, bodyPump: BoundPairUploadPump? = nil
    ) async throws -> (HTTPURLResponse, Body, StreamingUpstreamTask) {
        let bridge = StreamingUpstreamTask()
        bridge.adoptUploadPump(bodyPump)
        bodyPump?.start(onSourceFailure: { [weak bridge] in bridge?.cancel() })
        let response = try await bridge.response(for: request)
        let body = Body(unfolding: { try await bridge.nextBodyChunk() })
        return (response, body, bridge)
    }

    /// Records the pump before the task exists so every teardown path stops the producer and closes
    /// the pair's write end even when URLSession never opens the read end.
    private func adoptUploadPump(_ pump: BoundPairUploadPump?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            pump?.cancel()
            return
        }
        uploadPump = pump
        lock.unlock()
    }

    private func response(for request: URLRequest) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = URLSession(
                    configuration: .ephemeral, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)

                lock.lock()
                if finished {
                    let error = terminalError ?? CancellationError()
                    lock.unlock()
                    session.invalidateAndCancel()
                    continuation.resume(throwing: error)
                    return
                }
                self.responseContinuation = continuation
                self.session = session
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            complete(ClaudeTokenProxy.ProxyError.listenerFailed("non-HTTP upstream response"))
            return
        }

        lock.lock()
        guard !finished else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data
    ) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        if let continuation = bodyContinuation {
            bodyContinuation = nil
            lock.unlock()
            continuation.resume(returning: data)
            return
        }
        bufferedChunks.append(data)
        bufferedBytes += data.count
        guard bufferedBytes <= Self.bufferHardLimitBytes else {
            lock.unlock()
            complete(ClaudeTokenProxy.ProxyError.upstreamBufferOverflow)
            dataTask.cancel()
            return
        }
        if !bodyProductionSuspended, bufferedBytes >= Self.suspendHighWatermarkBytes {
            bodyProductionSuspended = true
            dataTask.suspend()
        }
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        complete(error)
    }

    fileprivate func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        complete(CancellationError())
        task?.cancel()
    }

    private func nextBodyChunk() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !bufferedChunks.isEmpty {
                    let data = bufferedChunks.removeFirst()
                    bufferedBytes -= data.count
                    if bodyProductionSuspended, bufferedBytes <= Self.resumeLowWatermarkBytes,
                        let task, !finished
                    {
                        bodyProductionSuspended = false
                        task.resume()
                    }
                    lock.unlock()
                    continuation.resume(returning: data)
                    return
                }
                if finished {
                    let error = terminalError
                    lock.unlock()
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: nil) }
                    return
                }
                guard bodyContinuation == nil else {
                    lock.unlock()
                    continuation.resume(throwing: ClaudeTokenProxy.ProxyError.upstreamBufferOverflow)
                    return
                }
                bodyContinuation = continuation
                // Unreachable while the watermark invariants hold (suspension implies a non-empty
                // queue), but kept so a parked consumer can never coexist with a suspended task.
                if bodyProductionSuspended, let task {
                    bodyProductionSuspended = false
                    task.resume()
                }
                lock.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func complete(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        terminalError = error
        let response = responseContinuation
        responseContinuation = nil
        let body = bodyContinuation
        bodyContinuation = nil
        let session = self.session
        self.session = nil
        let uploadPump = self.uploadPump
        self.uploadPump = nil
        bodyProductionSuspended = false
        task = nil
        lock.unlock()

        if let error {
            response?.resume(throwing: error)
            body?.resume(throwing: error)
        } else if let response {
            let error = ClaudeTokenProxy.ProxyError.listenerFailed("upstream ended before response")
            response.resume(throwing: error)
            body?.resume(throwing: error)
        } else {
            body?.resume(returning: nil)
        }
        uploadPump?.cancel()
        session?.finishTasksAndInvalidate()
    }
}

/// Serializes access to the mutating async-stream iterator while each `next()` is raced against the
/// renewable idle lease. There is never more than one caller; unchecked sendability is only needed
/// because the deadline child task owns each call while it is in flight.
private final class ProxyResponseBodyIterator: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator

    init(_ iterator: AsyncThrowingStream<Data, Error>.Iterator) {
        self.iterator = iterator
    }

    func next() async throws -> Data? {
        try await iterator.next()
    }
}

// MARK: - Byte-stream seams (in-memory in tests; socket-backed in the listeners)

/// A one-directional byte source. `read()` returns the next available bytes, or nil at EOF.
protocol ByteReader: Sendable {
    func read() async -> Data?
}

/// A one-directional byte sink.
protocol ByteWriter: Sendable {
    func write(_ data: Data) async
    func close() async
}
