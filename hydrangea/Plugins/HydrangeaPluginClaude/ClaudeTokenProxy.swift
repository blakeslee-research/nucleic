import Foundation
import HydrangeaPluginKit
import HydrangeaRuntime

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Listener lifecycle and the orphaned-handler path, at notice level and public in the unified log
/// (the proxy's own sink is the host's auth log, which does not persist what it logs at info).
private let claudeTokenProxyLifecycleLog = LifecycleLog(category: "claude-token-proxy")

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
/// The Claude plugin's (A2 P8): diagnostics go to an injected ``HydrangeaLogSink`` and the upload
/// pump's queue label is host data, so the host's own init overload, declared host-side, passes its
/// auth log and its label, and this file names no host logger.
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
        /// The label of the queue confining this request's upload pump (host data; live requests).
        private var uploadPumpQueueLabel: String

        public init(
            method: String, path: String, headers: [(name: String, value: String)], body: Data
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
            self.streamingBody = nil
            self.hasDeclaredBody = !body.isEmpty
            self.uploadPumpQueueLabel = ClaudeTokenProxy.defaultUploadPumpQueueLabel
        }

        fileprivate init(
            method: String, path: String, headers: [(name: String, value: String)],
            streamingBody: StreamingRequestBody, hasDeclaredBody: Bool, uploadPumpQueueLabel: String
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = Data()
            self.streamingBody = streamingBody
            self.hasDeclaredBody = hasDeclaredBody
            self.uploadPumpQueueLabel = uploadPumpQueueLabel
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
            #if canImport(FoundationNetworking)
            // corelibs has no pump; the live upstream collects the body (`collectedUploadBody`).
            return nil
            #else
            guard hasDeclaredBody, let streamingBody else { return nil }
            return BoundPairUploadPump(streamingBody, queueLabel: uploadPumpQueueLabel)
            #endif
        }

        /// The client's declared body, collected for a URLSession that cannot stream it, or nil
        /// when the client framed none (the same rule as ``makeUploadPump()``). The streaming
        /// body enforces the proxy's body cap as it is read, and the transport already reserved
        /// the declared bytes against the process budget, so collecting stays inside both.
        fileprivate func collectedUploadBody() async throws -> Data? {
            guard hasDeclaredBody, streamingBody != nil else { return nil }
            return try await collectBody()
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

    /// Told, with this proxy's consumer label only, each time a request was served a broker token
    /// that did not resolve to a lease key. Never given the token (C3 A6). The binder owns session
    /// attribution for these requests: a request that presents a lease key this proxy issued is
    /// attributed to that lease's lessee through ``LeasedCredentialServedObserver`` instead, but a
    /// request without a key (legacy mode, or a host proxy built for one session that issues none)
    /// carries no session metadata, so that observer is bound per session by whoever built the
    /// proxy, and a shared listener's observer reports for every lessee.
    public typealias CredentialServedObserver = @Sendable (_ consumer: String) -> Void
    public static let credentialConsumer = "claude-token-proxy"
    private var credentialServed: CredentialServedObserver?

    public func setCredentialServedObserver(_ observer: CredentialServedObserver?) {
        credentialServed = observer
    }

    /// Told, with the consumer label and the lessee string the request's lease key was issued for,
    /// each time a request that resolved to a lease was served a broker token. Never given the token
    /// or the key. When set, a keyed request reports here INSTEAD of ``CredentialServedObserver``
    /// (which a shared listener fans out to every lessee); a request without a key still reports
    /// there.
    public typealias LeasedCredentialServedObserver =
        @Sendable (_ consumer: String, _ lessee: String) -> Void
    private var leasedCredentialServed: LeasedCredentialServedObserver?

    public func setLeasedCredentialServedObserver(_ observer: LeasedCredentialServedObserver?) {
        leasedCredentialServed = observer
    }

    /// Tests only: whether a leased observer is installed.
    var hasLeasedCredentialObserver: Bool { leasedCredentialServed != nil }

    // MARK: - Lease keys

    /// This listener's per-lease keys. The owner issues one per lease and revokes it on release;
    /// they live as long as this proxy object (a listener repair restarts the same proxy, so its
    /// keys survive), and the owner calls ``ClaudeProxyLeaseKeys/revokeAll()`` when it tears the
    /// listener down for good.
    public nonisolated let leaseKeys = ClaudeProxyLeaseKeys()

    /// The request header a lease key travels in. Removed before every upstream request.
    public static let leaseKeyHeader = "X-Hydrangea-Proxy-Lease"

    /// What admission does with a request that carries no usable lease key: none at all, or one
    /// this listener does not know (a CLI that outlived an app relaunch, a process that outlived its
    /// lease, an agent holding a key the registry has since revoked).
    public enum LeaseKeyMode: Sendable {
        /// Admitted against its bearer exactly as before lease keys, and counted. This is the first
        /// release's default: nothing that worked before lease keys stops working, a stale key
        /// included.
        case legacyAllowsAbsent
        /// Refused with 403 `absent` (no key) or `unknown` (a key this listener never issued or has
        /// revoked).
        case required
    }

    /// Why a request was admitted in legacy mode without resolving to a lease.
    enum LegacyAdmitReason: String, Sendable {
        /// No lease key on the request.
        case absent
        /// A lease key that is not in this listener's table.
        case unknown
    }

    /// Read on the transport's event loop by the admission resolver, synchronously, so it lives in a
    /// lock-protected box rather than in actor state: it is `nonisolated` and settable from any
    /// context (`proxy.leaseKeyMode = .required`), and the next request's admission sees the change.
    public nonisolated var leaseKeyMode: LeaseKeyMode {
        get { leaseKeyModeBox.value }
        set { leaseKeyModeBox.value = newValue }
    }
    private nonisolated let leaseKeyModeBox = LeaseKeyModeBox()
    /// Requests admitted without a key, for the rate-limited `[legacy-admit]` line.
    private nonisolated let legacyAdmissions = LegacyAdmissionCounter()

    final class LeaseKeyModeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var mode: LeaseKeyMode = .legacyAllowsAbsent
        var value: LeaseKeyMode {
            get { lock.withLock { mode } }
            set { lock.withLock { mode = newValue } }
        }
    }

    /// Counts key-less admissions and allows one line per interval, carrying how many were admitted
    /// since the last line.
    final class LegacyAdmissionCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let interval: Duration
        private var lastLine: ContinuousClock.Instant?
        private var suppressed = 0
        private var admitted = 0

        /// Every admission counted so far.
        var total: Int { lock.withLock { admitted } }

        init(interval: Duration = .seconds(60)) {
            self.interval = interval
        }

        /// Count one admission. Returns how many more were admitted since the last line when a line
        /// is due now, else nil.
        func note(now: ContinuousClock.Instant = .now) -> Int? {
            lock.withLock {
                admitted += 1
                if let lastLine, now - lastLine < interval {
                    suppressed += 1
                    return nil
                }
                let more = suppressed
                suppressed = 0
                lastLine = now
                return more
            }
        }
    }

    /// The `[legacy-admit]` line. Carries the listener label, whether the request's key was `absent`
    /// or `unknown`, and a count; never a header value, never the key.
    static func legacyAdmitLine(label: String, reason: LegacyAdmitReason, more: Int) -> String {
        "[legacy-admit] \(label) admitted a request, lease key \(reason.rawValue) (+\(more) more)"
    }

    /// The lease key a request presents, or nil: the `X-Hydrangea-Proxy-Lease` header, else a bearer
    /// that carries the key prefix (so a later step can make the key the bearer without changing
    /// admission). Header names and the `Bearer` scheme compare case-insensitively.
    static func presentedLeaseKey(headers: [String: String]) -> String? {
        if let header = headerValue(leaseKeyHeader, in: headers) {
            return header.trimmingCharacters(in: .whitespaces)
        }
        let authorization = headerValue("authorization", in: headers) ?? ""
        if let credential = bearerCredential(authorization),
            credential.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix)
        {
            return credential
        }
        return nil
    }

    /// The credential after a `Bearer` scheme (any case), trimmed; nil when the value is not a
    /// bearer authorization.
    private static func bearerCredential(_ authorization: String) -> String? {
        let trimmed = authorization.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 7, trimmed.prefix(7).lowercased() == "bearer " else { return nil }
        return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
    }

    /// The inbound bearer exactly as the transport derived its admission key before lease keys:
    /// the `Authorization` value after a case-sensitive `Bearer `, else empty.
    static func bearerToken(headers: [String: String]) -> String {
        let authorization = headerValue("authorization", in: headers) ?? ""
        return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
    }

    private static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        if let exact = headers[name.lowercased()] { return exact }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Whether an inbound header must not reach the upstream because it carries a lease key: the
    /// lease header itself, or an `Authorization` whose bearer is a lease key.
    static func carriesLeaseKey(name: String, value: String) -> Bool {
        if name.caseInsensitiveCompare(leaseKeyHeader) == .orderedSame { return true }
        guard name.caseInsensitiveCompare("authorization") == .orderedSame else { return false }
        guard let credential = bearerCredential(value) else { return false }
        return credential.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix)
    }

    /// Admission for one request on this proxy's listener, decided on the transport's event loop.
    ///
    /// - The health route is exempt (no per-key caps; the service and global caps still apply).
    /// - A presented key that resolves is counted against `lease:<lease id>`, so the per-token caps
    ///   apply per lease.
    /// - No key, or a key that does not resolve: `.legacyAllowsAbsent` admits against the bearer
    ///   exactly as before lease keys (the empty bearer included) and calls `onLegacyAdmit` with
    ///   `absent` or `unknown`; `.required` refuses with 403 and the same word. An unknown key is
    ///   not a malformed request: the registry that issued it may have restarted, revoked it, or
    ///   never reached this process, and legacy mode exists so that nothing that worked before lease
    ///   keys stops working.
    /// - The admission key is never key-shaped: a stale key presented as the bearer is counted
    ///   against the empty bearer rather than carried into counts, logs or telemetry.
    static func admissionDecision(
        path: String, headers: [String: String], leaseKeys: ClaudeProxyLeaseKeys,
        mode: LeaseKeyMode, onLegacyAdmit: (LegacyAdmitReason) -> Void
    ) -> ControlSocketAdmissionDecision {
        if isHealthRoute(path: path) { return .exempt }
        var reason = LegacyAdmitReason.absent
        if let presented = presentedLeaseKey(headers: headers) {
            if let leaseID = leaseKeys.resolve(presented: presented) {
                return .key("lease:\(leaseID)")
            }
            reason = .unknown
        }
        switch mode {
        case .required:
            return .refuse(status: 403, reason: .unauthenticated, detail: reason.rawValue)
        case .legacyAllowsAbsent:
            onLegacyAdmit(reason)
            let bearer = bearerToken(headers: headers)
            return .key(bearer.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix) ? "" : bearer)
        }
    }

    /// The resolver this proxy's transport admits with. It captures the key table, the mode box,
    /// the legacy counter and the log, never the actor.
    ///
    /// The `[legacy-admit]` line is logged only once this proxy's table has issued a key: a proxy
    /// that never issues one (the host-run and translation proxies) admits every request this way,
    /// and a line a minute from each would bury the signal the owner reads to decide when to switch
    /// to required mode. Admission itself does not depend on it.
    private func makeAdmissionResolver() -> ControlSocketAdmissionResolver {
        let leaseKeys = self.leaseKeys
        let modeBox = self.leaseKeyModeBox
        let legacy = self.legacyAdmissions
        let log = self.log
        let label = limitPolicy.listenerLabel
        return { _, path, headers in
            ClaudeTokenProxy.admissionDecision(
                path: path, headers: headers, leaseKeys: leaseKeys, mode: modeBox.value,
                onLegacyAdmit: { reason in
                    guard leaseKeys.hasEverIssued else { return }
                    // The resolver has no peer pid to add; the line carries none.
                    if let more = legacy.note() {
                        log.notice(
                            ClaudeTokenProxy.legacyAdmitLine(
                                label: label, reason: reason, more: more))
                    }
                })
        }
    }

    /// Report one served credential: to the request's lessee when it resolved to a lease and a
    /// leased observer is set, otherwise as before.
    private func noteCredentialServed(headers: [String: String]) {
        if let leasedCredentialServed, let presented = Self.presentedLeaseKey(headers: headers),
            let lessee = leaseKeys.lessee(presented: presented)
        {
            leasedCredentialServed(Self.credentialConsumer, lessee)
            return
        }
        credentialServed?(Self.credentialConsumer)
    }

    private let tokenProvider: TokenProvider
    private let upstream: Upstream
    /// The one pooled upstream session of this proxy (see ``UpstreamTransport``). Bound around
    /// every call to ``upstream``, invalidated by ``stop()``, and by its own `deinit` when the
    /// proxy is dropped without one. Created without a session; the first live request makes it.
    nonisolated let upstreamTransport = UpstreamTransport()
    private let limitPolicy: LimitPolicy
    /// Where the proxy's token-free diagnostics go (upstream failures, pressure rejections).
    private let log: any HydrangeaLogSink
    /// The label of the queue confining a streamed request body's upload pump (host data).
    private let uploadPumpQueueLabel: String
    /// How long ``serve(reader:writer:)`` waits for the token provider before answering 503 (row
    /// ER7). Assigned only by the internal initializer (tests shorten it); every other proxy keeps
    /// the default.
    private var tokenProviderDeadline: Duration = ClaudeProxiedLogin.tokenProviderDeadline
    /// Row ER7's single-flight token call: at most one provider call in flight per proxy, shared
    /// by every request that needs a token. Its bookkeeping sits behind its own lock (see
    /// ``ClaudeProxiedLogin/TokenFlight``), not in this actor, so a waiting request never ties up
    /// the actor; it is cancelled by ``stop()`` and when the proxy is deallocated, never by a
    /// request.
    private let tokenFlight: ClaudeProxiedLogin.TokenFlight
    /// The rate limiters of this listener's local notices (LE1-1 and LE1-3).
    private let localNotices = LocalNoticeLimiters()
    /// The upload pump's queue label for a host that names none of its own.
    public static let defaultUploadPumpQueueLabel = "claude-token-proxy.upload-pump"
    private var controlTransport: ControlSocketServer?
    /// Names this proxy in the lifecycle lines, so a handler that fires after its proxy is gone
    /// can be matched with the start and stop that came before it.
    private let lifecycleTag = String(UUID().uuidString.prefix(8))
    private static let bufferedInputBudget = ProxyBufferedInputBudget()

    /// Names this proxy's listener in local-limit refusal bodies, log lines and the local-rejection
    /// reader (`ControlSocketLocalRejections`).
    public static let listenerLabel = "model-proxy"

    /// Proxy-specific Phase-1 limits. `maximumRequestBytes` includes the HTTP head in the shared
    /// transport, so it carries one extra maximum-head allowance; the handler independently caps
    /// body bytes at exactly `maximumRequestBodyBytes`.
    ///
    /// The per-token caps (`tokenConnections`, `tokenHandlers`) are 64, not the approval listener's
    /// 8 and 16. The transport counts them per admission key, and this proxy's admission resolver
    /// (``admissionDecision(path:headers:leaseKeys:mode:onLegacyAdmit:)``) decides that key. A
    /// request that presents a lease key this proxy issued is counted per lease, so the cap is a
    /// per-session cap. A request without one (legacy mode, the first release's default, or a
    /// listener that issues no keys) is counted against its inbound `Authorization: Bearer`, which
    /// is the same staged access token for every containerized agent on the listener, so for those
    /// requests the cap is still an app-wide cap, and at 8 it refused the ninth concurrent model
    /// request of the whole app with a 429 the agent CLI reported as an API rate limit. The service
    /// cap (128 connections), the global handler cap (256) and the buffered-input budget still bound
    /// descriptors, tasks and memory, and the listener is reachable only by local processes that can
    /// open its socket.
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
        /// The listener's label in refusal bodies, log lines and the local-rejection reader. Only
        /// tests name another, so a refusal they provoke does not mark the process-wide proxy label.
        var listenerLabel: String = ClaudeTokenProxy.listenerLabel

        static let phase1 = LimitPolicy(
            transport: ControlSocketLimitPolicy(
                serviceConnections: 128,
                tokenConnections: 64,
                tokenHandlers: 64,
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
        log: any HydrangeaLogSink,
        uploadPumpQueueLabel: String = ClaudeTokenProxy.defaultUploadPumpQueueLabel
    ) {
        self.tokenProvider = tokenProvider
        self.tokenFlight = ClaudeProxiedLogin.TokenFlight(tokenProvider)
        self.upstream = upstream
        self.limitPolicy = .phase1
        self.log = log
        self.uploadPumpQueueLabel = uploadPumpQueueLabel
    }

    init(
        tokenProvider: @escaping TokenProvider,
        upstream: @escaping Upstream,
        limitPolicy: LimitPolicy,
        log: any HydrangeaLogSink,
        uploadPumpQueueLabel: String = ClaudeTokenProxy.defaultUploadPumpQueueLabel,
        tokenProviderDeadline: Duration = ClaudeProxiedLogin.tokenProviderDeadline
    ) {
        self.tokenProvider = tokenProvider
        self.tokenFlight = ClaudeProxiedLogin.TokenFlight(tokenProvider)
        self.upstream = upstream
        self.limitPolicy = limitPolicy
        self.log = log
        self.uploadPumpQueueLabel = uploadPumpQueueLabel
        self.tokenProviderDeadline = tokenProviderDeadline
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
        // The health route answers before anything else: no token read, no upstream.
        if Self.isHealthRoute(path: request.path) {
            await Self.writeHealthResponse(method: request.method, generation: healthGeneration, to: writer)
            return
        }
        // Row ER2: a target that is not a single-`/` origin form, and any CONNECT, is refused here,
        // before the body is read or the token provider is asked, so no bearer can follow it to a
        // host the client names.
        if ClaudeProxiedLogin.targetVerdict(method: request.method, target: request.path)
            == .refused
        {
            noteTargetRefused(method: request.method)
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
        // A lease key never goes upstream, resolved or not: the lease header always goes, and so
        // does an `Authorization` whose bearer is a lease key (even with no broker token to put in
        // its place). The proxied login's stand-in goes the same way (row ER4): it is never
        // forwarded, whatever the provider answers.
        var headers = request.headers
        headers.removeAll { Self.carriesLeaseKey(name: $0.name, value: $0.value) }
        headers.removeAll {
            ClaudeProxiedLogin.isStandInAuthorization(name: $0.name, value: $0.value)
        }
        // `X-HTTP-Method-Override` and its variants never go upstream.
        headers.removeAll { ClaudeProxiedLogin.isMethodOverrideHeader($0.name) }
        // A request for a translated lane (another provider behind the same listener) also waits
        // on the Claude token flight, because the route is decided inside the upstream, after this
        // step. Accepted: the app's credential broker answers a valid token without queueing. It
        // is recorded as an open point in the plan.
        switch await ClaudeProxiedLogin.awaitToken(tokenFlight, within: tokenProviderDeadline) {
        case .timedOut:
            // Row ER7: this request's own deadline passed while the shared provider call is still
            // running; that call is left running and answers the next request that needs a token.
            noteTokenWaitTimedOut()
            noteLocalRejection()
            await Self.writeTokenWaitResponse(to: writer)
            return
        case .stopped:
            // The proxy stopped while the request waited: the same local 503, no token-wait line.
            noteLocalRejection()
            await Self.writeTokenWaitResponse(to: writer)
            return
        case .cancelled:
            // The client went away while it waited: nothing to answer, nothing to log.
            return
        case .answered(let token):
            if let bearer = token,
                !bearer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers.removeAll {
                    $0.name.caseInsensitiveCompare("authorization") == .orderedSame
                }
                headers.append((name: "Authorization", value: "Bearer \(bearer)"))
                noteCredentialServed(
                    headers: Dictionary(
                        request.headers.map { ($0.name.lowercased(), $0.value) },
                        uniquingKeysWith: { _, last in last }))
            }
        }
        let forwarded = UpstreamRequest(
            method: request.method, path: request.path, headers: headers, body: request.body)

        let response: UpstreamResponse
        do {
            let upstream = self.upstream
            response = try await upstreamTransport.run { try await upstream(forwarded) }
        } catch {
            log.error("Claude token proxy upstream failed: \(Self.upstreamFailureText(error))")
            await Self.writeSimpleResponse(502, "Bad Gateway", to: writer)
            return
        }
        await Self.writeResponse(response, to: writer, log: log)
    }

    // MARK: - Health route

    /// The local health route (A3 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md). It sits outside the
    /// Anthropic API namespace, is answered before the token provider and the upstream are
    /// touched, and carries no credential in or out. A 200 proves one thing: a request framed by
    /// this listener reached this proxy and was answered. It says nothing about provider auth, the
    /// token broker or the upstream, and a probe must never read it as such.
    public static let healthPath = "/__proxy/health"
    /// The `service` member of a health answer.
    public static let healthServiceName = "claude-token-proxy"
    /// The `version` member: the health answer's own schema version.
    public static let healthSchemaVersion = 1

    /// Whether `path` (query and fragment ignored) names the health route.
    static func isHealthRoute(path: String) -> Bool {
        let end = path.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? path.endIndex
        return path[..<end] == healthPath
    }

    /// The Unix listener's generation, or 0 when only a TCP (host-run) listener or none is up.
    var healthGeneration: UInt64 { controlTransport?.unixListenerState()?.generation ?? 0 }

    /// The answer to a health request: exactly service, version and generation.
    static func healthResponse(
        method: String, generation: UInt64
    ) -> (status: Int, reason: String, contentType: String, body: Data) {
        switch method {
        case "GET", "HEAD":
            let json =
                "{\"service\":\"\(healthServiceName)\",\"version\":\(healthSchemaVersion),"
                + "\"generation\":\(generation)}"
            return (200, "OK", "application/json", Data(json.utf8))
        default:
            return (405, "Method Not Allowed", "text/plain", Data("Method Not Allowed".utf8))
        }
    }

    private static func writeHealthResponse(
        method: String, generation: UInt64, to writer: ByteWriter
    ) async {
        let framed = healthResponse(method: method, generation: generation)
        let head =
            "HTTP/1.1 \(framed.status) \(framed.reason)\r\nContent-Type: \(framed.contentType)\r\n"
            + "Content-Length: \(framed.body.count)\r\nCache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        await writer.write(Data(head.utf8))
        if method != "HEAD" { await writer.write(framed.body) }
    }

    /// Live transport entry point. NIO has already framed the request head; consume its body one
    /// chunk at a time so there is exactly one pending inbound read and enforce the body-only cap
    /// independently of the transport's total-request ceiling.
    private func serve(
        _ incoming: ControlSocketRequest, writer: ControlSocketResponseWriter
    ) async {
        // The health route answers before the input budget, the token provider and the upstream:
        // it proves the listener can frame a request and answer it, nothing more. A body the
        // probe sent is never read; the connection closes after the answer.
        if Self.isHealthRoute(path: incoming.path) {
            let framed = Self.healthResponse(method: incoming.method, generation: healthGeneration)
            try? await writer.writeHead(
                status: framed.status, reason: framed.reason,
                headers: [
                    ("Content-Type", framed.contentType),
                    ("Content-Length", String(framed.body.count)),
                    ("Cache-Control", "no-store"),
                    ("Connection", "close"),
                ])
            if incoming.method != "HEAD" { try? await writer.writeBody(framed.body) }
            await writer.finish(close: true)
            return
        }
        // Row ER2: a target that is not a single-`/` origin form, and any CONNECT, is refused
        // before the body, the input budget or the token provider is touched. As for the health
        // route, a body the client sent is never read and the connection closes after the answer.
        if ClaudeProxiedLogin.targetVerdict(method: incoming.method, target: incoming.path)
            == .refused
        {
            noteTargetRefused(method: incoming.method)
            try? await Self.writeSimpleResponse(400, "Bad Request", to: writer)
            await writer.finish(close: true)
            return
        }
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
            // A lease key never goes upstream, on any lane, resolved or not: the lease header
            // always goes, and so does an `Authorization` whose bearer is a lease key (even when the
            // broker has no token to put in its place).
            guard !Self.carriesLeaseKey(name: name, value: value) else { return nil }
            // Row ER4: the proxied login's stand-in never goes upstream either.
            guard !ClaudeProxiedLogin.isStandInAuthorization(name: name, value: value) else {
                return nil
            }
            // `X-HTTP-Method-Override` and its variants never go upstream.
            guard !ClaudeProxiedLogin.isMethodOverrideHeader(name) else { return nil }
            return (name: name, value: value)
        }
        // Keep the token injection path byte-for-byte equivalent to the original translation:
        // replace every client Authorization field only when the broker supplies a non-blank token
        // within the deadline (rows ER5 to ER7).
        // A request for a translated lane (another provider behind the same listener) also waits
        // on the Claude token flight, because the route is decided inside the upstream, after this
        // step. Accepted: the app's credential broker answers a valid token without queueing. It
        // is recorded as an open point in the plan.
        switch await ClaudeProxiedLogin.awaitToken(tokenFlight, within: tokenProviderDeadline) {
        case .timedOut:
            // Row ER7: a local 503 the CLI retries; this request's own deadline passed and the
            // shared provider call is left running. The request body was never read, so release
            // its reservation here.
            streamingBody.cancel()
            noteTokenWaitTimedOut()
            noteLocalRejection()
            try? await Self.writeTokenWaitResponse(to: writer)
            await writer.finish(close: true)
            return
        case .stopped:
            // The proxy stopped while the request waited: the same local 503, no token-wait line.
            streamingBody.cancel()
            noteLocalRejection()
            try? await Self.writeTokenWaitResponse(to: writer)
            await writer.finish(close: true)
            return
        case .cancelled:
            // The client went away while it waited: nothing to answer, nothing to log.
            streamingBody.cancel()
            await writer.finish(close: true)
            return
        case .answered(let token):
            if let bearer = token,
                !bearer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers.removeAll {
                    $0.name.caseInsensitiveCompare("authorization") == .orderedSame
                }
                headers.append((name: "Authorization", value: "Bearer \(bearer)"))
                noteCredentialServed(headers: incoming.headers)
            }
        }
        let forwarded = UpstreamRequest(
            method: incoming.method, path: incoming.path, headers: headers,
            streamingBody: streamingBody, hasDeclaredBody: hasDeclaredBody,
            uploadPumpQueueLabel: uploadPumpQueueLabel)

        let response: UpstreamResponse
        defer { forwarded.cancelStreamingBody() }
        do {
            let upstream = self.upstream
            let transport = self.upstreamTransport
            response = try await Self.withDeadline(
                limitPolicy.upstreamHeaderDeadline, error: .upstreamHeaderTimeout
            ) {
                try await transport.run { try await upstream(forwarded) }
            }
        } catch {
            log.error("Claude token proxy upstream failed: \(Self.upstreamFailureText(error))")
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
            log.notice("Claude token proxy response stream ended early: \(Self.upstreamFailureText(error))")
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
            log.notice("Claude token proxy response stream ended early: \(Self.upstreamFailureText(error))")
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
            // Row ER9: the upstream keeps the base's scheme, host and port whatever the target
            // says; the error carries a fixed text, never the target.
            guard let baseURL = URL(string: base),
                let url = ClaudeProxiedLogin.upstreamURL(base: baseURL, target: request.path)
            else {
                throw ProxyError.badUpstreamURL(ClaudeProxiedLogin.refusedTargetText)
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
            #if canImport(FoundationNetworking)
            // corelibs runs every URLSession in the process on one shared work queue and reads an
            // `httpBodyStream` synchronously from libcurl's callback on it, so a stream that waits
            // for the client's next chunk stalls all URLSession traffic in the process (and
            // deadlocks an in-process client). A live request's body is collected first instead.
            if let collected = try await request.collectedUploadBody() {
                urlRequest.httpBody = collected
            } else if !request.body.isEmpty {
                urlRequest.httpBody = request.body
            }
            #else
            if let bodyPump {
                urlRequest.httpBodyStream = bodyPump.bodyStream
            } else if !request.body.isEmpty {
                urlRequest.httpBody = request.body
            }
            #endif

            // The pooled session of the proxy serving this request; a call made outside any proxy
            // gets a session of its own for this one request, as every call did before.
            let (http, stream, bridge) = try await StreamingUpstreamTask.start(
                urlRequest, bodyPump: bodyPump,
                transport: UpstreamTransport.current ?? UpstreamTransport(oneShot: true))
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
        let tag = lifecycleTag
        let transport = ControlSocketServer(
            policy: limitPolicy.transport,
            onPressure: {
                log.notice(
                    "health_event=claude_token_proxy_transport_pressure result=rejected status=503")
            },
            label: limitPolicy.listenerLabel,
            handler: { [weak self] request, writer in
                guard let self else {
                    // The listener outlived its proxy, which its owner must never allow (it holds
                    // the proxy until the listener's stop has finished). Count the broken
                    // invariant and answer with a status rather than a bare EOF: nothing of a
                    // response has been written yet, so a 503 is still legal framing. The write
                    // is bounded, then the connection closes.
                    let failures = ClaudeTokenProxy.orphanedHandlerInvariant.record()
                    claudeTokenProxyLifecycleLog.notice(
                        site: "orphaned-handler",
                        "claude token proxy \(tag) was released while its listener still served "
                            + "a \(request.method) request (invariant failure \(failures) in this "
                            + "process); answering 503 and closing the connection")
                    try? await ClaudeTokenProxy.withDeadline(
                        ClaudeTokenProxy.orphanedResponseDeadline, error: .streamIdleTimeout
                    ) {
                        try await ClaudeTokenProxy.writeSimpleResponse(
                            503, "Service Unavailable", to: writer)
                    }
                    await writer.finish(close: true)
                    return
                }
                await self.serve(request, writer: writer)
            },
            admissionResolver: makeAdmissionResolver())
        controlTransport = transport
        return transport
    }

    /// How long an orphaned handler may spend writing its 503 before it just closes.
    static let orphanedResponseDeadline: Duration = .seconds(2)

    /// Process-wide count of requests a listener admitted after its proxy was gone.
    static let orphanedHandlerInvariant = InvariantFailureCounter()

    final class InvariantFailureCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        /// Count one failure; returns the running total.
        func record() -> Int { lock.withLock { count += 1; return count } }

        var total: Int { lock.withLock { count } }
    }

    /// The Unix listener as its owner verifies it: the socket bound at start and what is at the
    /// path now. Nil when no Unix listener is installed.
    public func unixListenerState() -> ControlSocketUnixListenerState? {
        controlTransport?.unixListenerState()
    }

    /// The live transport, for tests that must outlive the proxy.
    var transportForTesting: ControlSocketServer? { controlTransport }

    /// Start a loopback TCP listener for a host run. Returns the bound ephemeral port; point `claude`
    /// at `http://127.0.0.1:<port>` via `ANTHROPIC_BASE_URL`.
    @discardableResult
    public func start(host: String = "127.0.0.1") async throws -> UInt16 {
        upstreamTransport.reopen()
        do {
            let port = try await transportServer().startTCP(host: host)
            claudeTokenProxyLifecycleLog.notice(
                site: "start", "claude token proxy \(lifecycleTag) listening on \(host):\(port)")
            return port
        } catch {
            claudeTokenProxyLifecycleLog.notice(
                site: "start-failed",
                "claude token proxy \(lifecycleTag) failed to listen on \(host): "
                    + describeSocketError(error))
            throw error
        }
    }

    /// Start an `AF_UNIX` listener at `path` (the host end of a container's relayed proxy socket).
    /// Returns the listener as bound: its socket's device and inode, which the owner records so it
    /// can later prove the file at the path is still this listener's.
    @discardableResult
    public func start(unixSocketPath path: String) async throws -> ControlSocketUnixListenerState {
        #if os(Windows)
        throw ProxyError.listenerFailed("the unix-socket token proxy does not exist on Windows")
        #else
        upstreamTransport.reopen()
        do {
            let transport = transportServer()
            _ = try await transport.startUnix(path: path)
            guard let state = transport.unixListenerState(), state.path == path,
                state.boundIdentity != nil
            else {
                throw ProxyError.listenerFailed("the listener at \(path) has no bound socket identity")
            }
            claudeTokenProxyLifecycleLog.notice(
                site: "start",
                "claude token proxy \(lifecycleTag) listening at \(path): generation "
                    + "\(state.generation), socket "
                    + "\(state.boundIdentity.map(String.init(describing:)) ?? "unknown")")
            return state
        } catch {
            claudeTokenProxyLifecycleLog.notice(
                site: "start-failed",
                "claude token proxy \(lifecycleTag) failed to listen at \(path): "
                    + describeSocketError(error))
            throw error
        }
        #endif
    }

    /// Tear down every listener and every admitted proxy request. Idempotent.
    public func stop() {
        let state = controlTransport?.unixListenerState()
        claudeTokenProxyLifecycleLog.notice(
            site: "stop",
            "claude token proxy \(lifecycleTag) stopping; listener "
                + (controlTransport == nil ? "was already gone" : "closed")
                + (state.map {
                    " (unix generation \($0.generation), "
                        + ($0.ownsPath ? "path still its socket" : "path no longer its socket") + ")"
                } ?? ""))
        tokenFlight.cancelAll()
        controlTransport?.stop()
        controlTransport = nil
        // After the listener: in-flight upstream requests are cancelled, the pooled session is
        // invalidated, and a request that arrives later fails cleanly (`start` reopens it).
        upstreamTransport.shutdown()
    }

    /// ``stop()``, then wait until the listener has closed and given its path back, including a
    /// bind still in flight. An owner replacing this listener at the same path awaits this first.
    public func stopAndWait() async {
        let transport = controlTransport
        stop()
        await transport?.unixListenerStopped()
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

#if !canImport(FoundationNetworking)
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
    /// Set (under `abortLock`, before the producer is stopped) once the upload is being torn down
    /// for any reason other than a clean end of body; it suppresses every clean (EOF) close.
    private let abortLock = NSLock()
    private var aborted = false
    /// How long an aborted pair's write end stays open before the backstop force-closes it. The
    /// URLSession task has been cancelled by then; this only bounds how long an unread pair lives.
    private static let abortBackstopSeconds: Double = 3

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
            if sourceFailed {
                // Ordering matters: mark aborted first so no clean close can slip in, then cancel
                // the task, and only then arm the backstop. The write end is NOT closed here —
                // CFNetwork would read that EOF as a complete body and frame a chunked terminator
                // (`0\r\n\r\n`) for the truncated upload before the async cancel lands.
                self.markAborted()
                onSourceFailure()
                self.scheduleBackstopClose()
                return
            }
            await self.closeWriteEnd()
        }
    }

    /// Stops the NIO producer and severs the bound pair from its write end. CFNetwork exclusively
    /// owns closing `bodyStream` after request submission; closing that read end concurrently with
    /// `RequestBodyStream::cleanup()` corrupts CFStream cleanup state (canary SIGSEGV, 2026-08-08).
    ///
    /// The write end is deliberately not closed immediately: `URLSessionTask.cancel()` is
    /// asynchronous (and the bridge calls this before it), and an early close hands CFNetwork a
    /// clean EOF on a truncated body, which it frames as a well-formed chunked upload. Leaving the
    /// pair open until the cancelled task tears the read end down means the upstream only ever sees
    /// an aborted body; the backstop closes the write end after a bounded delay so nothing leaks.
    /// A clean end of body still closes promptly via `closeWriteEnd()` in `start`.
    func cancel() {
        markAborted()
        source.cancel()
        scheduleBackstopClose()
    }

    private func markAborted() {
        abortLock.lock()
        aborted = true
        abortLock.unlock()
    }

    private var abortedState: Bool {
        abortLock.lock()
        defer { abortLock.unlock() }
        return aborted
    }

    private func scheduleBackstopClose() {
        queue.asyncAfter(deadline: .now() + Self.abortBackstopSeconds) {
            self.closeWriteEndOnQueue()
        }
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

    /// Clean (EOF-signalling) close at the end of the body. Skipped once aborted: `source.next()`
    /// also returns nil after `cancel()`, which must not be mistaken for a complete body.
    private func closeWriteEnd() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if !self.abortedState { self.closeWriteEndOnQueue() }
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
/// corelibs gets no upload pump: its URLSession reads a body stream synchronously on the work queue
/// every session in the process shares, so the live upstream collects the body instead (see
/// `makeLiveUpstream`). This uninhabited stand-in keeps the bridge's pump plumbing platform-neutral.
fileprivate enum BoundPairUploadPump: Sendable {
    func start(onSourceFailure: @escaping @Sendable () -> Void) { switch self {} }
    func cancel() { switch self {} }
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
///
/// The bridge is not a `URLSession` delegate: its transport's one ``UpstreamSessionRouter`` is, and
/// it hands each callback to the bridge that owns the task (see ``UpstreamTransport``).
private final class StreamingUpstreamTask: @unchecked Sendable {
    typealias Body = AsyncThrowingStream<Data, Error>

    /// Suspend the upstream task once this many bytes wait on the downstream writer.
    private static let suspendHighWatermarkBytes = 4 * 1024 * 1024
    /// Resume it once the queue drains below this.
    private static let resumeLowWatermarkBytes = 1024 * 1024
    /// Overshoot allowance past the high watermark for CFNetwork's in-flight deliveries.
    private static let bufferHardLimitBytes = 64 * 1024 * 1024
    /// Whether the bridge suspends the task at the high watermark. Not on corelibs: there
    /// `suspend()`/`resume()` pause libcurl mid-delivery and it re-delivers bytes the delegate
    /// already received, duplicating stream content (the Linux leg's burst test, A2 P8), so a Linux
    /// stream buffers up to ``bufferHardLimitBytes`` and fails past it instead.
    #if canImport(FoundationNetworking)
    private static let suspendsAtHighWatermark = false
    #else
    private static let suspendsAtHighWatermark = true
    #endif

    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bodyContinuation: CheckedContinuation<Data?, Error>?
    /// FIFO of chunks received ahead of downstream demand. Invariant: `bodyContinuation` is only
    /// parked while this is empty, so delivery order is buffer-drain first, then direct hand-off.
    private var bufferedChunks: [Data] = []
    private var bufferedBytes = 0
    private var task: URLSessionDataTask?
    /// The router this bridge's task is registered with; set together with `task`.
    private var router: UpstreamSessionRouter?
    /// Only for a one-shot transport (no proxy bound one): kept alive by its single request and
    /// told to finish and invalidate its session when that request ends, as every request's own
    /// session did before the transport existed. Nil for a proxy's long-lived transport, which a
    /// bridge must never keep alive.
    private var oneShotTransport: UpstreamTransport?
    private var uploadPump: BoundPairUploadPump?
    private var finished = false
    /// The router refused an authentication challenge and handed over the response that carried it.
    private var challengeRefused = false
    private var bodyProductionSuspended = false
    private var terminalError: Error?

    static func start(
        _ request: URLRequest, bodyPump: BoundPairUploadPump? = nil, transport: UpstreamTransport
    ) async throws -> (HTTPURLResponse, Body, StreamingUpstreamTask) {
        let bridge = StreamingUpstreamTask()
        if transport.isOneShot { bridge.oneShotTransport = transport }
        bridge.adoptUploadPump(bodyPump)
        bodyPump?.start(onSourceFailure: { [weak bridge] in bridge?.cancel() })
        let response = try await bridge.response(for: request, on: transport)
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

    private func response(
        for request: URLRequest, on transport: UpstreamTransport
    ) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if finished {
                    let error = terminalError ?? CancellationError()
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                self.responseContinuation = continuation
                lock.unlock()

                // The transport creates the task and registers it with its router in one step,
                // before `resume()`, so no callback can precede the registration. It refuses once
                // shut down: a task created on an invalidated session raises on Darwin.
                let created: (task: URLSessionDataTask, router: UpstreamSessionRouter)
                do {
                    created = try transport.makeTask(request, for: self)
                } catch {
                    complete(error)
                    return
                }
                lock.lock()
                if finished {
                    // Completed (cancelled) while the task was being created; nothing has run.
                    lock.unlock()
                    created.router.unregister(created.task)
                    created.task.cancel()
                    return
                }
                self.task = created.task
                self.router = created.router
                lock.unlock()
                created.task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// The router calls these for the task this bridge owns, and only for it.
    func handleResponse(
        _ response: URLResponse,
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

    func handleData(_ data: Data, from dataTask: URLSessionDataTask) {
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
        if Self.suspendsAtHighWatermark, !bodyProductionSuspended,
            bufferedBytes >= Self.suspendHighWatermarkBytes
        {
            bodyProductionSuspended = true
            dataTask.suspend()
        }
        lock.unlock()
    }

    /// The router refused an authentication challenge (see ``UpstreamSessionRouter``): the response
    /// that carried it is this request's response, with an empty body, and the cancellation the
    /// refusal causes is how the body ends. Never a second send, never a credential.
    func relayRefusedChallenge(_ response: HTTPURLResponse) {
        lock.lock()
        guard !finished, !challengeRefused else {
            lock.unlock()
            return
        }
        challengeRefused = true
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume(returning: response)
    }

    /// The task ended on its own (finished or failed); there is nothing left to cancel.
    func handleCompletion(_ error: (any Error)?) {
        lock.lock()
        let refused = challengeRefused
        lock.unlock()
        // The cancellation that a refused challenge causes is the end of the relayed response, not
        // a failure. Any other error still is one.
        if refused, (error as? URLError)?.code == .cancelled {
            complete(nil, taskEnded: true)
        } else {
            complete(error, taskEnded: true)
        }
    }

    fileprivate func cancel() {
        complete(CancellationError())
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

    /// Ends the request exactly once, on every path (completion, error, cancellation, buffer
    /// overflow, transport shutdown): wakes the waiters, stops the upload, removes the task from
    /// its router's map, and, unless the task already ended by itself, cancels it. The shared
    /// session is never touched: cancelling one request is `task.cancel()` and nothing wider.
    private func complete(_ error: Error?, taskEnded: Bool = false) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        terminalError = error
        let response = responseContinuation
        responseContinuation = nil
        let body = bodyContinuation
        bodyContinuation = nil
        let oneShot = oneShotTransport
        oneShotTransport = nil
        let uploadPump = self.uploadPump
        self.uploadPump = nil
        bodyProductionSuspended = false
        let task = self.task
        self.task = nil
        let router = self.router
        self.router = nil
        lock.unlock()
        if let task { router?.unregister(task) }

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
        if !taskEnded { task?.cancel() }
        oneShot?.finishAndInvalidate()
    }
}

// MARK: - Pooled upstream session (one per proxy)

/// Why a request could not start on a transport.
enum UpstreamTransportError: Error, Equatable {
    /// The transport's session was invalidated by ``ClaudeTokenProxy/stop()`` (or the proxy's
    /// deallocation). Fixed text only: no request data in the error.
    case shutDown
}

/// The upstream `URLSession` of one ``ClaudeTokenProxy``: one long-lived session, so consecutive
/// model calls reuse a warm connection (no new TCP and TLS handshake per call, and HTTP/2
/// multiplexing where the server negotiates it) instead of paying for a session of their own.
///
/// **Nothing but connections is shared between requests.** The session is `.ephemeral` with the
/// cookie store, the URL cache and the credential store removed (see ``makeConfiguration()``), so
/// no response can leave state that a later request reads: no `Set-Cookie` echoed back, no cached
/// body, no stored or reused credential (an HTTP authentication challenge is refused by the router
/// without a credential and without a second send, see ``UpstreamSessionRouter``: the
/// `Authorization` header a request carries is set per request by the proxy and by nobody else,
/// and an `Authorization` set on one request cannot reach another). Redirects are never followed (see ``UpstreamSessionRouter``), so a
/// bearer cannot follow a 3xx to another host. HTTP/1.1 pipelining is off, so a connection carries
/// one exchange at a time; on HTTP/2 each request is its own stream with its own response. Which
/// response goes to which request is decided in one place only, by the router, below.
///
/// **Ownership.** A proxy owns one transport and binds it (``run(_:)``) around every call it makes
/// to its `Upstream`, so ``ClaudeTokenProxy/makeLiveUpstream(base:)``, however it is wrapped by
/// the guard or the translation dispatcher, finds the transport of the proxy that is serving the
/// request. One physical proxy serves every session of a container, so the session is shared by
/// requests that carry different credentials; that is acceptable only because the session holds no
/// credential: each request brings its own header and the connection pool is keyed by
/// scheme, host and port, never by credential. A call made with no proxy around it (a direct call
/// of the live upstream) gets a one-shot transport that behaves like the per-request session this
/// type replaced.
///
/// **Lifetime.** The session is created on first use. It is invalidated by ``shutdown()``
/// (`ClaudeTokenProxy.stop()`), by `deinit` (a proxy that is dropped without `stop()`), and, for a
/// one-shot transport, when its single request ends. A `URLSession` keeps its delegate (the
/// router) alive until it is invalidated, but neither the session nor the router refers to this
/// transport or to the proxy, so dropping the proxy releases the transport and its `deinit`
/// invalidates the session: there is no cycle to break by hand. The request itself holds only the
/// router (through its map entry), but not everything started on its behalf does: an unstructured
/// `Task { }` created inside the bound scope (the Darwin upload pump in `BoundPairUploadPump.start`,
/// the translated-stream producer in `TranslatingUpstream`) inherits the task-local and so keeps
/// this transport, and through it the session, alive until that task ends. A proxy dropped without
/// `stop()` therefore invalidates its session when its last such task ends, not at the drop; those
/// tasks never call an upstream, so nothing is leaked or misrouted, only the invalidation is late.
final class UpstreamTransport: @unchecked Sendable {
    /// The transport of the proxy whose request is being forwarded, if any.
    @TaskLocal static var current: UpstreamTransport?

    /// Concurrent connections per host. A proxy admits up to 256 requests at once and a response
    /// can stream for minutes; the default of six would queue the seventh behind the others over
    /// HTTP/1.1, which a session per request never did.
    static let maximumConnectionsPerHost = 256

    private struct Generation {
        let session: URLSession
        let router: UpstreamSessionRouter
    }

    let isOneShot: Bool
    private let lock = NSLock()
    private var generation: Generation?
    private var isShutDown = false

    init(oneShot: Bool = false) {
        self.isOneShot = oneShot
    }

    deinit {
        generation?.session.invalidateAndCancel()
    }

    /// The configuration of the shared session: connections are the only thing it keeps.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // HTTP/1 pipelining stays at its default (off; the property is deprecated), so a connection
        // carries one exchange at a time.
        configuration.httpMaximumConnectionsPerHost = maximumConnectionsPerHost
        return configuration
    }

    /// Runs `operation` with this transport bound for the live upstream.
    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        try await Self.$current.withValue(self, operation: operation)
    }

    /// Creates the data task for `request` on the shared session and registers it with the router
    /// under its identifier, in one step under this transport's lock, so that a concurrent
    /// ``shutdown()`` either happens before (and this throws) or after (and cancels the task).
    fileprivate func makeTask(
        _ request: URLRequest, for bridge: StreamingUpstreamTask
    ) throws -> (task: URLSessionDataTask, router: UpstreamSessionRouter) {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown else { throw UpstreamTransportError.shutDown }
        let live: Generation
        if let generation {
            live = generation
        } else {
            let router = UpstreamSessionRouter()
            // `delegateQueue: nil` is one serial queue for this session: the router's callbacks
            // run in order per task and never block (they take a short lock and resume waiters).
            let session = URLSession(
                configuration: Self.makeConfiguration(), delegate: router, delegateQueue: nil)
            live = Generation(session: session, router: router)
            generation = live
        }
        let task = live.session.dataTask(with: request)
        live.router.register(task, for: bridge)
        return (task, live.router)
    }

    /// Cancels every request in flight and invalidates the session; later requests fail with
    /// ``UpstreamTransportError/shutDown``. Idempotent. The one place a proxy invalidates it.
    func shutdown() {
        lock.lock()
        isShutDown = true
        let old = generation
        generation = nil
        lock.unlock()
        old?.session.invalidateAndCancel()
    }

    /// Accepts requests again after ``shutdown()`` (a proxy that is started again after `stop()`);
    /// the next request creates a fresh session. No-op on a transport that is not shut down.
    func reopen() {
        lock.lock()
        defer { lock.unlock() }
        guard !isOneShot else { return }
        isShutDown = false
    }

    /// One-shot only: lets the single request finish, then invalidates the session.
    fileprivate func finishAndInvalidate() {
        lock.lock()
        isShutDown = true
        let old = generation
        generation = nil
        lock.unlock()
        old?.session.finishTasksAndInvalidate()
    }

    // Test observation.
    var session: URLSession? { lock.withLock { generation?.session } }
    var router: UpstreamSessionRouter? { lock.withLock { generation?.router } }
}

/// The one delegate of a transport's session. It maps `taskIdentifier` to the bridge that owns the
/// task, and is the only place a callback is routed.
///
/// - The map is behind a lock. An entry is added before the task is resumed and removed when the
///   task completes, fails, is cancelled, or the session is invalidated (the bridge removes its own
///   entry on every one of those paths), so the map is empty when no request is in flight.
/// - A callback for a task with no entry (finished, cancelled, or never registered) is dropped.
/// - An entry matches only the very task object registered under that identifier. Identifiers are
///   unique within one session (and the session numbers its tasks upward), but the router does not
///   rely on that: a callback whose task object is not the registered one is dropped as well, so
///   a callback can never reach a request other than the one that created the task.
/// - Redirects are never followed (row ER9): a 3xx could name another host, and the request
///   carries the bearer. `nil` makes the session deliver the 3xx itself as the response, which
///   goes back to the client as it is.
/// - An HTTP authentication challenge (Basic, Digest, NTLM, Negotiate) is never answered with a
///   credential and never lets the system send the request again (on Darwin it would, for any
///   disposition but cancelling): the challenged response goes back to the client as the response,
///   head only, and the TLS challenges keep the system's own handling. See the challenge section.
final class UpstreamSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Entry {
        let task: URLSessionTask
        let bridge: StreamingUpstreamTask
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var invalidated = false

    /// Requests whose task is registered and not yet ended.
    var registeredTaskCount: Int { lock.withLock { entries.count } }
    /// Whether the session told this delegate it is invalidated.
    var isInvalidated: Bool { lock.withLock { invalidated } }

    fileprivate func register(_ task: URLSessionTask, for bridge: StreamingUpstreamTask) {
        lock.withLock { entries[task.taskIdentifier] = Entry(task: task, bridge: bridge) }
    }

    func unregister(_ task: URLSessionTask) {
        lock.withLock {
            if entries[task.taskIdentifier]?.task === task {
                entries[task.taskIdentifier] = nil
            }
        }
    }

    private func bridge(for task: URLSessionTask) -> StreamingUpstreamTask? {
        lock.withLock {
            guard let entry = entries[task.taskIdentifier], entry.task === task else { return nil }
            return entry.bridge
        }
    }

    private func take(_ task: URLSessionTask) -> StreamingUpstreamTask? {
        lock.withLock {
            guard let entry = entries[task.taskIdentifier], entry.task === task else { return nil }
            entries[task.taskIdentifier] = nil
            return entry.bridge
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let bridge = bridge(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        bridge.handleResponse(response, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    #if !canImport(FoundationNetworking)
    // Authentication challenges (Darwin only; corelibs delivers an upstream 401 or 407 untouched
    // and was never given a handler: the pooled-session tests passed there as they were).
    //
    // What Darwin does with a challenge nobody answers (measured, with and without a delegate, and
    // with every disposition): for an HTTP Basic, Digest, NTLM or Negotiate challenge from the
    // upstream the URL loading system SENDS THE REQUEST AGAIN, with no credential, and delivers the
    // reply to the second send; `.performDefaultHandling`, `.rejectProtectionSpace` and
    // `.useCredential` with no credential all do the same. For a POST whose body is a stream (every
    // upload of this proxy) it cannot send it again without a new stream, so it asks for one,
    // again and again, until the request times out. Either way the model call is sent twice, or
    // hangs: a billable, non-idempotent request must never be repeated by the system, and no
    // credential but the one this proxy set is ours to send. The only answer that stops it is
    // `.cancelAuthenticationChallenge`, which ends the task with `NSURLErrorCancelled` and no
    // response at all, but the challenge itself carries the response that caused it
    // (`failureResponse`: status and headers; the body is not available), so the router hands
    // that to the request as ITS response, and the cancellation that follows ends the body.
    // Only the head and its headers reach the client: the system does not expose the body of a
    // challenged response.
    //
    // Everything else gets the system's own handling: the server's certificate chain and a client
    // certificate request are evaluated by the system exactly as without a delegate. Nothing here
    // can accept a certificate, and there is no hook that could.

    /// How a challenge for `method` is answered.
    static func disposition(
        forAuthenticationMethod method: String
    ) -> URLSession.AuthChallengeDisposition {
        switch method {
        case NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate:
            return .performDefaultHandling
        default:
            return .cancelAuthenticationChallenge
        }
    }

    /// Every challenge of a task (not implementing the session-level method makes the system send
    /// the TLS and NTLM/Negotiate ones here too, with the task they belong to).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler:
            @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let disposition = Self.disposition(
            forAuthenticationMethod: challenge.protectionSpace.authenticationMethod)
        if disposition == .cancelAuthenticationChallenge,
            let refused = challenge.failureResponse as? HTTPURLResponse
        {
            bridge(for: task)?.relayRefusedChallenge(refused)
        }
        completionHandler(disposition, nil)
    }
    #endif

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data
    ) {
        bridge(for: dataTask)?.handleData(data, from: dataTask)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        take(task)?.handleCompletion(error)
    }

    /// Anything still registered when the session goes away ends with the session's error (or a
    /// cancellation); normally `invalidateAndCancel()` has completed every task first.
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        let remaining: [Entry] = lock.withLock {
            invalidated = true
            let all = Array(entries.values)
            entries.removeAll()
            return all
        }
        for entry in remaining {
            entry.bridge.handleCompletion(error ?? URLError(.cancelled))
        }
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

// MARK: - Local answers, notices and the container listener's path guard

extension ClaudeTokenProxy {
    /// The rate limiters of one listener's local notices: LE1-1 (a refused request target) and
    /// LE1-3 (a token wait that timed out), each at most one line a minute with a count of the rest.
    final class LocalNoticeLimiters: @unchecked Sendable {
        let targetRefused = LegacyAdmissionCounter()
        let tokenWait = LegacyAdmissionCounter()
    }

    /// LE1-1: a request whose target row ER2 refused. Never carries the target.
    func noteTargetRefused(method: String) {
        guard let more = localNotices.targetRefused.note() else { return }
        log.notice(
            Self.targetRefusedLine(label: limitPolicy.listenerLabel, method: method, more: more))
    }

    /// Marks a refusal this listener answered itself (row ER7's 503) in the process-wide
    /// local-rejection reader, so a retry the agent CLI reports as an API error is attributed to
    /// the local proxy. Every such answer marks; only the log line is rate limited.
    func noteLocalRejection() {
        ControlSocketLocalRejections.shared.note(label: limitPolicy.listenerLabel)
    }

    /// What the upstream-failure line may say of an error: its type, domain and code, never its
    /// description or user info (a `URLError` carries the failing URL, query included).
    static func upstreamFailureText(_ error: Error) -> String {
        let bridged = error as NSError
        return "\(String(describing: type(of: error))), domain \(bridged.domain), code \(bridged.code)"
    }

    /// LE1-3: a token wait that row ER7 ended with a local 503.
    func noteTokenWaitTimedOut() {
        guard let more = localNotices.tokenWait.note() else { return }
        log.notice(
            Self.tokenWaitLine(
                label: limitPolicy.listenerLabel, deadline: tokenProviderDeadline, more: more))
    }

    static func targetRefusedLine(label: String, method: String, more: Int) -> String {
        "[target-refused] \(label) \(ClaudeProxiedLogin.loggableMethod(method)) "
            + "request target is not origin-form (+\(more) more)"
    }

    static func pathRefusedLine(
        label: String, method: String, target: String, enforced: Bool, more: Int
    ) -> String {
        "[path-refused] \(label) \(ClaudeProxiedLogin.loggableMethod(method)) "
            + "\(ClaudeProxiedLogin.loggablePath(target)) \(enforced ? "enforced" : "observed") "
            + "(+\(more) more)"
    }

    static func tokenWaitLine(label: String, deadline: Duration, more: Int) -> String {
        "[token-wait] \(label) answered 503 locally: token provider did not answer within "
            + "\(secondsText(deadline)) s (+\(more) more)"
    }

    private static func secondsText(_ duration: Duration) -> String {
        let parts = duration.components
        let value = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// Row ER7's answer on the in-memory transport: 503, `Retry-After`, an Anthropic-shaped
    /// `api_error` that says the local credential proxy could not obtain a token.
    fileprivate static func writeTokenWaitResponse(to writer: ByteWriter) async {
        let body = ClaudeProxiedLogin.tokenWaitBody
        let head =
            "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n"
            + "Retry-After: \(ClaudeProxiedLogin.retryAfterSeconds)\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        await writer.write(Data(head.utf8))
        await writer.write(body)
    }

    /// Row ER7's answer on the live transport.
    fileprivate static func writeTokenWaitResponse(
        to writer: ControlSocketResponseWriter
    ) async throws {
        let body = ClaudeProxiedLogin.tokenWaitBody
        try await writer.writeHead(
            status: 503, reason: "Service Unavailable",
            headers: [
                ("Content-Type", "application/json"),
                ("Retry-After", String(ClaudeProxiedLogin.retryAfterSeconds)),
                ("Content-Length", String(body.count)),
                ("Connection", "close"),
            ])
        try await writer.writeBody(body)
    }

    // MARK: Table EP

    /// What a container listener's guard does with an Anthropic-bound request outside table EP's
    /// allowlist: `enforce` answers it locally (the default), `observe` forwards it and logs it.
    public enum UpstreamPathPolicy: Sendable, Equatable { case enforce, observe }

    /// Table EP around `upstream`: `POST /v1/messages` is forwarded, `HEAD /api/hello` is answered
    /// locally (200, empty body), anything else is answered locally with a 403 `permission_error`
    /// under `enforce` and forwarded under `observe`, logging LE1-2 either way: the first
    /// occurrence of each distinct method and path at once (at most 64 distinct pairs per
    /// listener), then at most one line a minute with a count of the rest, so a log-only day
    /// shows every path. A refusal under `enforce` is not marked in
    /// ``ControlSocketLocalRejections`` (the CLI does not retry a 403). The returned closure is `@Sendable`; its rate limiter is
    /// an `NSLock` box held for a few statements, never across an await. The guard sees the path
    /// and the method only: no header, query or body reaches a log line.
    public static func guardedUpstream(
        _ upstream: @escaping Upstream, policy: UpstreamPathPolicy, log: any HydrangeaLogSink
    ) -> Upstream {
        guardedUpstream(
            upstream, policy: policy, log: log, label: listenerLabel,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
    }

    /// ``guardedUpstream(_:policy:log:)`` with the listener label and the rate limiter named, so a
    /// test can read the lines of one listener it names and control the limiter's clock.
    static func guardedUpstream(
        _ upstream: @escaping Upstream, policy: UpstreamPathPolicy, log: any HydrangeaLogSink,
        label: String, notices: ClaudeProxiedLogin.PathNoticeLimiter
    ) -> Upstream {
        { request in
            switch ClaudeProxiedLogin.pathVerdict(method: request.method, target: request.path) {
            case .forward:
                return try await upstream(request)
            case .answerLocally:
                request.cancelStreamingBody()
                return localUpstreamResponse(status: 200, body: Data())
            case .notAllowed:
                if let more = notices.note(method: request.method, target: request.path) {
                    log.notice(
                        pathRefusedLine(
                            label: label, method: request.method, target: request.path,
                            enforced: policy == .enforce, more: more))
                }
                switch policy {
                case .observe:
                    return try await upstream(request)
                case .enforce:
                    request.cancelStreamingBody()
                    // Row EP3's 403 is deliberately not marked as a local rejection: the CLI does
                    // not retry a 403, and the mark is process-wide, so it would only add
                    // "(local token-proxy limit)" to other sessions' genuine retry lines.
                    return localUpstreamResponse(
                        status: 403, body: ClaudeProxiedLogin.pathNotAllowedBody)
                }
            }
        }
    }

    /// A response the guard answers with itself: JSON when it has a body, nothing upstream.
    private static func localUpstreamResponse(status: Int, body: Data) -> UpstreamResponse {
        UpstreamResponse(
            status: status,
            headers: body.isEmpty ? [] : [(name: "content-type", value: "application/json")],
            body: AsyncThrowingStream<Data, Error> { continuation in
                if !body.isEmpty { continuation.yield(body) }
                continuation.finish()
            })
    }
}
