import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The rules of a proxied login: what the agent CLI's
/// credential variable holds when its login never enters the container, which request targets the
/// token proxy will carry, which paths a container listener may reach Anthropic on, and how the
/// proxy waits for a token. Stateless: every member is a constant or a pure function.
///
/// Nothing here holds a secret. The stand-in is public, fixed and meaningless (the CLI sends the
/// value of its credential variable to hosts that are not the proxy, so it must never be worth
/// anything), and nothing here logs: the functions only shape text a caller may log.
enum ClaudeProxiedLogin {
    /// What `CLAUDE_CODE_OAUTH_TOKEN` holds in a proxied container. Fixed and public: the CLI sends
    /// this value to hosts that are not the proxy. Never key-shaped (no lease-key prefix, no API-key
    /// prefix).
    static let standIn = "proxied-login-stand-in"
    static let nonessentialTrafficVariable = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"
    /// Removed from a proxied spawn's environment (row ES7) before the stand-in is set.
    static let removedFromProxiedSpawn = ["CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "ANTHROPIC_AUTH_TOKEN"]
    /// Row ES5: the container was created without the relay.
    static let noRelayMessage =
        "Claude's credential proxy is not available in this container; "
        + "restart the container to start the turn"
    /// Row ES6: the listener is not serving.
    static let unavailableMessage =
        "Claude could not reach its credential proxy, so the turn was not started"
    /// Row ER9: the only payload of `ProxyError.badUpstreamURL`.
    static let refusedTargetText = "request target refused"
    static let tokenProviderDeadline: Duration = .seconds(30)
    static let retryAfterSeconds = 2
    static let loggedPathLimit = 64

    /// The Anthropic-shaped body of row ER7's local 503: `api_error` (not `overloaded_error`) and a
    /// fixed message, so a client that reports it does not pass it off as Anthropic's own.
    static let tokenWaitBody = Data(
        (#"{"type":"error","error":{"type":"api_error","message":"#
            + #""The local credential proxy could not obtain a token."}}"#).utf8)
    /// The Anthropic-shaped body of row EP3's local 403.
    static let pathNotAllowedBody = Data(
        (#"{"type":"error","error":{"type":"permission_error","message":"#
            + #""path not allowed by the local credential proxy"}}"#).utf8)

    // MARK: - Row ER4

    /// Row ER4: `Authorization: Bearer <standIn>`, header name and scheme compared
    /// case-insensitively, blanks around the value and between the scheme and the credential
    /// ignored.
    static func isStandInAuthorization(name: String, value: String) -> Bool {
        guard name.caseInsensitiveCompare("authorization") == .orderedSame else { return false }
        let blanks = CharacterSet(charactersIn: " \t")
        let trimmed = value.trimmingCharacters(in: blanks)
        guard let split = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return false
        }
        guard trimmed[..<split].lowercased() == "bearer" else { return false }
        return trimmed[split...].trimmingCharacters(in: blanks) == standIn
    }

    // MARK: - Row ER2

    enum TargetVerdict: Sendable, Equatable { case originForm, refused }

    /// Row ER2: `refused` when the method is `CONNECT`; when the target does not begin with exactly
    /// one `/` (empty, `*`, `//…`, `@…`, `http://…`, `host:port`); or when it holds `\`, `#`, a byte
    /// below 0x21, or a byte 0x7F or above. Judged on the target's bytes.
    static func targetVerdict(method: String, target: String) -> TargetVerdict {
        if method.uppercased() == "CONNECT" { return .refused }
        let bytes = Array(target.utf8)
        guard bytes.first == 0x2F else { return .refused }
        if bytes.count > 1, bytes[1] == 0x2F { return .refused }
        for byte in bytes where byte < 0x21 || byte >= 0x7F || byte == 0x5C || byte == 0x23 {
            return .refused
        }
        return .originForm
    }

    // MARK: - Table EP

    enum PathVerdict: Sendable, Equatable { case forward, answerLocally, notAllowed }

    /// Table EP (EP1 forward, EP2 answerLocally, EP3 notAllowed). Called on origin-form targets
    /// only. The path is the target up to the first `?`, compared byte for byte (no decoding, no
    /// normalisation, no case folding); the method is compared exactly.
    static func pathVerdict(method: String, target: String) -> PathVerdict {
        let path = pathWithoutQuery(target)
        if method == "POST", path.elementsEqual("/v1/messages".utf8) { return .forward }
        if method == "HEAD", path.elementsEqual("/api/hello".utf8) { return .answerLocally }
        return .notAllowed
    }

    /// The bytes of `target` before its first `?`.
    private static func pathWithoutQuery(_ target: String) -> String.UTF8View.SubSequence {
        let bytes = target.utf8
        let end = bytes.firstIndex(of: 0x3F) ?? bytes.endIndex
        return bytes[..<end]
    }

    // MARK: - What a log line may carry (LE1-1, LE1-2)

    /// The method if it is GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, CONNECT or TRACE, else
    /// `OTHER`: a closed set, so a client cannot write its own text into a line.
    static func loggableMethod(_ method: String) -> String {
        let known: Set<String> = [
            "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE",
        ]
        return known.contains(method) ? method : "OTHER"
    }

    /// The path without its query, every character outside printable ASCII without blanks
    /// (0x21 to 0x7E) replaced by `?`, cut to ``loggedPathLimit`` characters followed by `…`.
    static func loggablePath(_ target: String) -> String {
        var cleaned = ""
        var count = 0
        var cut = false
        for scalar in String(decoding: Array(pathWithoutQuery(target)), as: UTF8.self).unicodeScalars {
            if count == loggedPathLimit {
                cut = true
                break
            }
            cleaned.unicodeScalars.append(
                (0x21...0x7E).contains(scalar.value) ? scalar : "?")
            count += 1
        }
        return cut ? cleaned + "…" : cleaned
    }

    /// LE1-2's rate limiter, one per listener: the first occurrence of each distinct method and
    /// cleaned path is logged at once, so a day in log-only mode shows every path. At most
    /// ``distinctPairLimit`` distinct pairs are remembered; beyond that (and for a pair seen again
    /// within the interval) the line falls back to one a minute with a count of the rest. A
    /// repeated pair is counted, and is logged again only once the interval has passed since its
    /// own last line. Locked for a few statements, never across an await.
    final class PathNoticeLimiter: @unchecked Sendable {
        static let distinctPairLimit = 64

        private let lock = NSLock()
        private let interval: Duration
        private var lastLogged: [String: ContinuousClock.Instant] = [:]
        private var lastAnyLine: ContinuousClock.Instant?
        private var suppressed = 0

        init(interval: Duration = .seconds(60)) { self.interval = interval }

        /// Count one refused (or observed) request. Returns how many were suppressed since the last
        /// line when a line is due now, else nil.
        func note(method: String, target: String, now: ContinuousClock.Instant = .now) -> Int? {
            let key =
                ClaudeProxiedLogin.loggableMethod(method) + " "
                + ClaudeProxiedLogin.loggablePath(target)
            return lock.withLock { () -> Int? in
                if let last = lastLogged[key] {
                    guard now - last >= interval else {
                        suppressed += 1
                        return nil
                    }
                } else if lastLogged.count >= Self.distinctPairLimit {
                    if let lastAnyLine, now - lastAnyLine < interval {
                        suppressed += 1
                        return nil
                    }
                }
                if lastLogged[key] != nil || lastLogged.count < Self.distinctPairLimit {
                    lastLogged[key] = now
                }
                lastAnyLine = now
                let more = suppressed
                suppressed = 0
                return more
            }
        }
    }

    /// `X-HTTP-Method-Override` and its common variants: never forwarded, so a client cannot change
    /// the method the upstream sees after the path guard judged it. Case-insensitive.
    static func isMethodOverrideHeader(_ name: String) -> Bool {
        switch name.lowercased() {
        case "x-http-method-override", "x-http-method", "x-method-override": return true
        default: return false
        }
    }

    // MARK: - Row ER9

    /// Row ER9: the base's components with the target's path (after the base's own path, which a
    /// provider base such as `https://host/v1` carries) and query; nil unless the result's scheme,
    /// host and port equal the base's. Nil too for a target ``targetVerdict(method:target:)``
    /// refuses and for one holding a byte a URL cannot carry unencoded, so no input can reach
    /// `URLComponents`' setters in a shape that raises.
    static func upstreamURL(base: URL, target: String) -> URL? {
        guard targetVerdict(method: "GET", target: target) == .originForm else { return nil }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
            let scheme = base.scheme?.lowercased(), let host = base.host?.lowercased()
        else { return nil }
        let bytes = target.utf8
        let split = bytes.firstIndex(of: 0x3F)
        let pathBytes = bytes[..<(split ?? bytes.endIndex)]
        let queryBytes = split.map { bytes[bytes.index(after: $0)...] }
        guard isEncodedComponent(pathBytes, allowQuestionMark: false),
            queryBytes.map({ isEncodedComponent($0, allowQuestionMark: true) }) ?? true
        else { return nil }
        var prefix = components.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        components.percentEncodedPath = prefix + String(decoding: Array(pathBytes), as: UTF8.self)
        components.percentEncodedQuery = queryBytes.map { String(decoding: Array($0), as: UTF8.self) }
        components.fragment = nil
        guard let url = components.url, url.scheme?.lowercased() == scheme,
            url.host?.lowercased() == host, url.port == base.port
        else { return nil }
        return url
    }

    /// Whether `bytes` are RFC 3986 `pchar`s (plus `/`, and `?` in a query) with every `%` followed
    /// by two hexadecimal digits.
    private static func isEncodedComponent(
        _ bytes: String.UTF8View.SubSequence, allowQuestionMark: Bool
    ) -> Bool {
        let punctuation = Set("-._~!$&'()*+,;=:@/".utf8)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = bytes[index]
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                break
            case 0x25:
                let first = bytes.index(after: index)
                guard first < bytes.endIndex else { return false }
                let second = bytes.index(after: first)
                guard second < bytes.endIndex, isHex(bytes[first]), isHex(bytes[second]) else {
                    return false
                }
                index = second
            case 0x3F where allowQuestionMark:
                break
            default:
                guard punctuation.contains(byte) else { return false }
            }
            index = bytes.index(after: index)
        }
        return true
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x46, 0x61...0x66: return true
        default: return false
        }
    }

    // MARK: - Row ER7

    enum TokenWait: Sendable, Equatable {
        /// The shared provider call returned this value (nil and blank included, rows ER5, ER6).
        case answered(String?)
        /// This request's own deadline passed first: a local 503 and a token-wait line.
        case timedOut
        /// The waiting request itself was cancelled (its client went away): nothing to answer and
        /// nothing to log.
        case cancelled
        /// The proxy was stopped while the request waited: the same local 503, no token-wait line
        /// (the lifecycle lines already say the proxy stopped).
        case stopped
    }

    /// Row ER7: waits for `flight`'s token for at most `deadline`. The wait is this request's own;
    /// the provider call it joins is shared and nothing a request does cancels it (see
    /// ``TokenFlight``).
    static func awaitToken(_ flight: TokenFlight, within deadline: Duration) async -> TokenWait {
        await flight.token(within: deadline)
    }

    /// Row ER7's single-flight token call: at most ONE provider call in flight per proxy.
    ///
    /// A request that needs a token joins the call in flight or starts one when none is. A request
    /// whose own deadline passes leaves and answers its local 503; **the call keeps running**, so a
    /// provider that is held for minutes (the app's credential broker behind a sign-in) is asked
    /// once, not once per request, and leaves one waiter, not one per attempt. When the call
    /// returns, every request still waiting gets its value and the next request starts a fresh
    /// call: the token is never cached here, the provider decides freshness. The call is cancelled
    /// only by ``cancelAll()`` (the proxy's `stop()`) and when the flight is deallocated.
    ///
    /// Isolation: all bookkeeping (the call, its generation, the waiters) is under one lock held
    /// for a few statements and never across an await or a continuation resume; a waiter's own
    /// state sits under the waiter's lock, and the order is always the flight's lock first, never
    /// the other way. Nothing is logged here.
    final class TokenFlight: @unchecked Sendable {
        private let provider: ClaudeTokenProxy.TokenProvider
        private let lock = NSLock()
        private var call: Task<Void, Never>?
        /// Identifies the call in flight, so a call that was cancelled and later returns cannot
        /// settle the waiters of a newer one.
        private var generation = 0
        private var waiters: [ObjectIdentifier: Waiter] = [:]

        init(_ provider: @escaping ClaudeTokenProxy.TokenProvider) {
            self.provider = provider
        }

        deinit { call?.cancel() }

        /// How many requests are waiting on the shared call right now (tests wait on it).
        var waitingCount: Int { lock.withLock { waiters.count } }

        /// Joins (or starts) the shared call and waits for its answer, this request's deadline, its
        /// own cancellation or ``cancelAll()``, whichever comes first. Returns without waiting for
        /// a provider that ignores cancellation.
        func token(within deadline: Duration) async -> TokenWait {
            let waiter = Waiter()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<TokenWait, Never>) in
                    waiter.install(continuation)
                    self.enlist(waiter, deadline: deadline)
                }
            } onCancel: {
                // The waiter settles first, then leaves: a waiter that settles before it is
                // enlisted is never enlisted (see `enlist`).
                waiter.finish(.cancelled)
                self.leave(waiter)
            }
        }

        /// Settles every waiting request with `stopped` and cancels the shared call. The flight
        /// stays usable: a later request starts a fresh call.
        func cancelAll() {
            let (task, all) = lock.withLock { () -> (Task<Void, Never>?, [Waiter]) in
                let task = call
                let all = Array(waiters.values)
                call = nil
                waiters.removeAll()
                generation += 1
                return (task, all)
            }
            task?.cancel()
            for waiter in all { waiter.finish(.stopped) }
        }

        private func enlist(_ waiter: Waiter, deadline: Duration) {
            let admitted = lock.withLock { () -> Bool in
                if waiter.isSettled { return false }
                waiters[ObjectIdentifier(waiter)] = waiter
                if call == nil {
                    generation += 1
                    let mine = generation
                    let provider = self.provider
                    call = Task.detached { [weak self] in
                        let token = await provider()
                        self?.complete(generation: mine, token: token)
                    }
                }
                return true
            }
            guard admitted else { return }
            let timer = Task { [weak self] in
                do {
                    try await Task.sleep(for: deadline)
                } catch {
                    return  // Cancelled: the waiter settled some other way.
                }
                waiter.finish(.timedOut)
                self?.leave(waiter)
            }
            waiter.attach(timer: timer)
        }

        private func leave(_ waiter: Waiter) {
            lock.withLock { _ = waiters.removeValue(forKey: ObjectIdentifier(waiter)) }
        }

        private func complete(generation finished: Int, token: String?) {
            let all = lock.withLock { () -> [Waiter] in
                guard finished == generation, call != nil else { return [] }
                call = nil
                let all = Array(waiters.values)
                waiters.removeAll()
                return all
            }
            for waiter in all { waiter.finish(.answered(token)) }
        }
    }

    /// One waiting request: the hand-off between the shared call (or the request's own timer or
    /// cancellation) and the caller's continuation. Every method holds its lock for a few
    /// statements and never across an await or a resume.
    private final class Waiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<TokenWait, Never>?
        private var outcome: TokenWait?
        private var timer: Task<Void, Never>?

        var isSettled: Bool { lock.withLock { outcome != nil } }

        func install(_ continuation: CheckedContinuation<TokenWait, Never>) {
            let settled: TokenWait? = lock.withLock { () -> TokenWait? in
                if let outcome { return outcome }
                self.continuation = continuation
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }

        func attach(timer: Task<Void, Never>) {
            let alreadySettled = lock.withLock { () -> Bool in
                if outcome != nil { return true }
                self.timer = timer
                return false
            }
            if alreadySettled { timer.cancel() }
        }

        /// The first outcome wins; the timer is cancelled and never awaited.
        func finish(_ result: TokenWait) {
            let taken = lock.withLock {
                () -> (CheckedContinuation<TokenWait, Never>?, Task<Void, Never>?)? in
                guard outcome == nil else { return nil }
                outcome = result
                defer {
                    continuation = nil
                    timer = nil
                }
                return (continuation, timer)
            }
            guard let (continuation, timer) = taken else { return }
            continuation?.resume(returning: result)
            timer?.cancel()
        }
    }
}
