import Foundation
import Testing

@testable import HydrangeaPluginClaude

// The pure rules of a proxied login: the stand-in (ER4's value), the request-target rule (ER2), the
// path allowlist (table EP), what a log line may carry (LE1-1, LE1-2), the upstream URL rule (ER9)
// and the token wait (ER7). Every credential here is a sentinel built at run time.

struct ClaudeProxiedLoginTests {
    // MARK: - The stand-in and the fixed texts

    @Test("ER4: the stand-in is ASCII, public and never key-shaped")
    func standInIsAsciiAndNotKeyShaped() {
        let standIn = ClaudeProxiedLogin.standIn
        #expect(!standIn.isEmpty)
        #expect(standIn.utf8.allSatisfy { $0 >= 0x21 && $0 < 0x7F })
        #expect(!standIn.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))
        #expect(!standIn.contains("hpl1_"))
        #expect(!standIn.contains("sk-ant-"))
    }

    @Test("ES5, ES6, ER7, ER9: the frozen constants and texts")
    func frozenConstantsAndTexts() {
        #expect(ClaudeProxiedLogin.tokenProviderDeadline == .seconds(30))
        #expect(ClaudeProxiedLogin.retryAfterSeconds == 2)
        #expect(ClaudeProxiedLogin.loggedPathLimit == 64)
        #expect(ClaudeProxiedLogin.refusedTargetText == "request target refused")
        #expect(
            ClaudeProxiedLogin.nonessentialTrafficVariable
                == "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")
        #expect(
            ClaudeProxiedLogin.removedFromProxiedSpawn
                == ["CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "ANTHROPIC_AUTH_TOKEN"])
        #expect(
            ClaudeProxiedLogin.noRelayMessage
                == "Claude's credential proxy is not available in this container; "
                + "restart the container to start the turn")
        #expect(
            ClaudeProxiedLogin.unavailableMessage
                == "Claude could not reach its credential proxy, so the turn was not started")
        for text in [
            ClaudeProxiedLogin.noRelayMessage, ClaudeProxiedLogin.unavailableMessage,
            ClaudeProxiedLogin.refusedTargetText,
            String(decoding: ClaudeProxiedLogin.tokenWaitBody, as: UTF8.self),
            String(decoding: ClaudeProxiedLogin.pathNotAllowedBody, as: UTF8.self),
        ] {
            #expect(!text.contains(ClaudeProxiedLogin.standIn))
            #expect(!text.contains("hpl1_"))
        }
    }

    @Test("ER7, EP3: the local bodies are Anthropic-shaped JSON")
    func localBodiesAreAnthropicShaped() throws {
        for (body, type, message) in [
            (
                ClaudeProxiedLogin.tokenWaitBody, "api_error",
                "The local credential proxy could not obtain a token."
            ),
            (
                ClaudeProxiedLogin.pathNotAllowedBody, "permission_error",
                "path not allowed by the local credential proxy"
            ),
        ] {
            let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(object["type"] as? String == "error")
            let error = try #require(object["error"] as? [String: Any])
            #expect(error["type"] as? String == type)
            #expect(error["message"] as? String == message)
        }
    }

    // MARK: - Row ER4

    @Test(
        "ER4: isStandInAuthorization over scheme case, blanks and other values",
        arguments: [
            ("Authorization", "Bearer proxied-login-stand-in", true),
            ("authorization", "bearer proxied-login-stand-in", true),
            ("AUTHORIZATION", "BEARER proxied-login-stand-in", true),
            ("Authorization", "Bearer    proxied-login-stand-in", true),
            ("Authorization", "  Bearer proxied-login-stand-in  ", true),
            ("Authorization", "Bearer\tproxied-login-stand-in", true),
            ("Authorization", "Bearer proxied-login-stand-in-2", false),
            ("Authorization", "Bearer something-else", false),
            ("Authorization", "Bearer ", false),
            ("Authorization", "Bearerproxied-login-stand-in", false),
            ("Authorization", "Basic proxied-login-stand-in", false),
            ("Authorization", "proxied-login-stand-in", false),
            ("X-Api-Key", "Bearer proxied-login-stand-in", false),
            ("Proxy-Authorization", "Bearer proxied-login-stand-in", false),
        ])
    func standInAuthorization(name: String, value: String, expected: Bool) {
        #expect(ClaudeProxiedLogin.isStandInAuthorization(name: name, value: value) == expected)
    }

    @Test("ER4: a runtime sentinel bearer is not the stand-in")
    func sentinelBearerIsNotTheStandIn() {
        let sentinel = "SENT-" + UUID().uuidString
        #expect(
            !ClaudeProxiedLogin.isStandInAuthorization(
                name: "Authorization", value: "Bearer \(sentinel)"))
    }

    // MARK: - Row ER2

    @Test(
        "ER2: targetVerdict accepts a single-slash origin form",
        arguments: [
            ("POST", "/v1/messages"),
            ("POST", "/v1/messages?beta=true"),
            ("GET", "/"),
            ("HEAD", "/api/hello"),
            ("GET", "/v1/models?limit=2&after=x"),
            ("POST", "/v1/messages?next=http://evil.example/x"),
            ("POST", "/v1/messages%2F..%2F"),
            ("POST", "/@evil.example/v1/messages"),
        ])
    func originFormTargetsAreAccepted(method: String, target: String) {
        #expect(ClaudeProxiedLogin.targetVerdict(method: method, target: target) == .originForm)
    }

    @Test(
        "ER2: targetVerdict refuses everything that is not a single-slash origin form",
        arguments: [
            ("GET", ""),
            ("GET", "*"),
            ("OPTIONS", "*"),
            ("POST", "//evil.example/x"),
            ("POST", "///v1/messages"),
            ("GET", "@evil.example/v1/messages"),
            ("GET", "http://evil.example/v1/messages"),
            ("GET", "https://evil.example/"),
            ("CONNECT", "evil.example:443"),
            ("GET", "evil.example:443"),
            ("GET", "v1/messages"),
            ("CONNECT", "/v1/messages"),
            ("connect", "/v1/messages"),
            ("POST", "/v1\\messages"),
            ("POST", "/v1/messages#x"),
            ("POST", "/v1/mes sages"),
            ("POST", "/v1/messages "),
            ("POST", "/v1/mes\tsages"),
            ("POST", "/v1/mes\nsages"),
            ("POST", "/v1/mes\u{7F}sages"),
            ("POST", "/v1/mes\u{01}sages"),
            ("POST", "/v1/messäges"),
            ("POST", "/v1/messages\u{2028}"),
        ])
    func nonOriginFormTargetsAreRefused(method: String, target: String) {
        #expect(ClaudeProxiedLogin.targetVerdict(method: method, target: target) == .refused)
    }

    // MARK: - Table EP

    @Test(
        "EP1, EP2, EP3: pathVerdict over every row and the near misses",
        arguments: [
            // EP1
            ("POST", "/v1/messages", ClaudeProxiedLogin.PathVerdict.forward),
            ("POST", "/v1/messages?beta=true", .forward),
            ("POST", "/v1/messages?", .forward),
            ("POST", "/v1/messages?x=/v1/models", .forward),
            // EP2
            ("HEAD", "/api/hello", .answerLocally),
            ("HEAD", "/api/hello?x=1", .answerLocally),
            // EP3: other paths
            ("POST", "/v1/messages/count_tokens", .notAllowed),
            ("POST", "/v1/messages/", .notAllowed),
            ("POST", "/v1//messages", .notAllowed),
            ("POST", "/v1/messages%2F", .notAllowed),
            ("POST", "/v1/%6Dessages", .notAllowed),
            ("POST", "/V1/messages", .notAllowed),
            ("POST", "/v1/Messages", .notAllowed),
            ("POST", "/v1/messages;x", .notAllowed),
            ("POST", "/./v1/messages", .notAllowed),
            ("POST", "/v1/../v1/messages", .notAllowed),
            ("POST", "/", .notAllowed),
            ("GET", "/v1/models", .notAllowed),
            ("GET", "/v1/models?limit=1", .notAllowed),
            ("POST", "/api/event_logging/v2/batch", .notAllowed),
            ("GET", "/api/claude_cli/bootstrap", .notAllowed),
            ("POST", "/api/eval/anything", .notAllowed),
            ("HEAD", "/api/hello/", .notAllowed),
            ("HEAD", "/api/hello%2F", .notAllowed),
            // EP3: other methods on the allowed paths
            ("GET", "/v1/messages", .notAllowed),
            ("PUT", "/v1/messages", .notAllowed),
            ("DELETE", "/v1/messages", .notAllowed),
            ("OPTIONS", "/v1/messages", .notAllowed),
            ("post", "/v1/messages", .notAllowed),
            ("Post", "/v1/messages", .notAllowed),
            ("GET", "/api/hello", .notAllowed),
            ("POST", "/api/hello", .notAllowed),
            ("head", "/api/hello", .notAllowed),
            ("HEAD", "/v1/messages", .notAllowed),
        ] as [(String, String, ClaudeProxiedLogin.PathVerdict)])
    func pathVerdicts(method: String, target: String, expected: ClaudeProxiedLogin.PathVerdict) {
        #expect(ClaudeProxiedLogin.pathVerdict(method: method, target: target) == expected)
    }

    // MARK: - LE1-1 and LE1-2

    @Test(
        "LE1-1, LE1-2: loggableMethod is a closed set",
        arguments: [
            ("GET", "GET"), ("HEAD", "HEAD"), ("POST", "POST"), ("PUT", "PUT"),
            ("PATCH", "PATCH"), ("DELETE", "DELETE"), ("OPTIONS", "OPTIONS"),
            ("CONNECT", "CONNECT"), ("TRACE", "TRACE"), ("post", "OTHER"),
            ("PROPFIND", "OTHER"), ("", "OTHER"), ("GET\r\n[forged]", "OTHER"),
        ])
    func loggableMethods(method: String, expected: String) {
        #expect(ClaudeProxiedLogin.loggableMethod(method) == expected)
    }

    @Test("LE1-2: loggablePath drops the query, cleans to printable ASCII and cuts at 64")
    func loggablePathCleansAndCuts() {
        #expect(ClaudeProxiedLogin.loggablePath("/v1/messages") == "/v1/messages")
        // The query never reaches a line, even a sentinel placed in it.
        let sentinel = "SENT-" + UUID().uuidString
        let withQuery = ClaudeProxiedLogin.loggablePath("/v1/models?key=\(sentinel)")
        #expect(withQuery == "/v1/models")
        #expect(!withQuery.contains(sentinel))
        // Control characters, blanks and non-ASCII become `?`, so a path cannot forge a line.
        #expect(ClaudeProxiedLogin.loggablePath("/a\nb") == "/a?b")
        #expect(ClaudeProxiedLogin.loggablePath("/a\r\n[forged] x") == "/a??[forged]?x")
        #expect(ClaudeProxiedLogin.loggablePath("/a\u{7F}b\u{01}c") == "/a?b?c")
        #expect(ClaudeProxiedLogin.loggablePath("/caf\u{E9}") == "/caf?")
        #expect(ClaudeProxiedLogin.loggablePath("/a b") == "/a?b")
        // Exactly 64 characters are kept; the 65th cuts and is marked.
        let sixtyFour = "/" + String(repeating: "a", count: 63)
        #expect(ClaudeProxiedLogin.loggablePath(sixtyFour) == sixtyFour)
        let sixtyFive = "/" + String(repeating: "a", count: 64)
        #expect(ClaudeProxiedLogin.loggablePath(sixtyFive) == sixtyFour + "…")
        let long = "/" + String(repeating: "b", count: 500)
        #expect(ClaudeProxiedLogin.loggablePath(long) == "/" + String(repeating: "b", count: 63) + "…")
        // A query after a very long path changes nothing.
        #expect(ClaudeProxiedLogin.loggablePath(sixtyFour + "?x=1") == sixtyFour)
    }

    // MARK: - Row ER9

    @Test("ER9: upstreamURL keeps the base's scheme, host and port and the target's path and query")
    func upstreamURLKeepsTheBase() throws {
        let anthropic = try #require(URL(string: "https://api.anthropic.com"))
        let loopback = try #require(URL(string: "http://127.0.0.1:\(Int.random(in: 20_000...30_000))"))
        for base in [anthropic, loopback] {
            let url = try #require(
                ClaudeProxiedLogin.upstreamURL(base: base, target: "/v1/messages?beta=true"))
            #expect(url.scheme == base.scheme)
            #expect(url.host == base.host)
            #expect(url.port == base.port)
            #expect(url.absoluteString == base.absoluteString + "/v1/messages?beta=true")

            let plain = try #require(ClaudeProxiedLogin.upstreamURL(base: base, target: "/v1/messages"))
            #expect(plain.absoluteString == base.absoluteString + "/v1/messages")
        }
    }

    @Test("ER9: %2F, .. and a query stay where the client put them")
    func upstreamURLKeepsEncodingsAndDotSegments() throws {
        let base = try #require(URL(string: "https://api.anthropic.com"))
        let targets = [
            "/v1/..%2F..%2Fx", "/v1/../x", "/v1/%2e%2e/x", "/v1/messages?next=%2F%2Fevil.example",
            "/v1/messages?a=b?c=d", "/v1/models?limit=2&after=x/y",
        ]
        for target in targets {
            let url = try #require(ClaudeProxiedLogin.upstreamURL(base: base, target: target))
            #expect(url.absoluteString == "https://api.anthropic.com" + target)
            #expect(url.host == "api.anthropic.com")
            #expect(url.port == nil)
            #expect(url.scheme == "https")
        }
    }

    @Test("ER9: a base's own path is kept as a prefix (a provider base such as /v1)")
    func upstreamURLKeepsTheBasePathPrefix() throws {
        let withPath = try #require(URL(string: "https://provider.example/v1"))
        let withSlash = try #require(URL(string: "https://provider.example/v1/"))
        for base in [withPath, withSlash] {
            let url = try #require(ClaudeProxiedLogin.upstreamURL(base: base, target: "/responses?x=1"))
            #expect(url.absoluteString == "https://provider.example/v1/responses?x=1")
            #expect(url.host == "provider.example")
        }
    }

    @Test(
        "ER9: upstreamURL is nil for a target that could name another host or is not a URL",
        arguments: [
            "", "*", "//evil.example/x", "@evil.example/v1/messages",
            "http://evil.example/v1/messages", "evil.example:443", "v1/messages",
            "/v1\\messages", "/v1/messages#x", "/v1/mes sages", "/v1/mes\u{7F}sages",
            "/v1/messäges", "/v1/%zz", "/v1/%2", "/v1/%", "/v1/a|b", "/v1/a[b]", "/v1/a\"b",
            "/v1/a{b}", "/v1/messages?x=a b", "/v1/messages?x=\u{7F}", "/v1/messages?x=%G0",
        ])
    func upstreamURLRefusesHostileTargets(target: String) throws {
        for baseText in ["https://api.anthropic.com", "http://127.0.0.1:12345"] {
            let base = try #require(URL(string: baseText))
            #expect(ClaudeProxiedLogin.upstreamURL(base: base, target: target) == nil)
        }
    }

    @Test("ER9: a target that begins with / can never move the host or the port")
    func upstreamURLNeverMovesHostOrPort() throws {
        let hostile = [
            "/@evil.example/x", "/:80/x", "/evil.example:443", "/x?@evil.example",
            "/x?//evil.example", "/%40evil.example/x", "/x@evil.example:1/y", "/:@evil.example/",
        ]
        for baseText in ["https://api.anthropic.com", "http://127.0.0.1:12345"] {
            let base = try #require(URL(string: baseText))
            for target in hostile {
                guard let url = ClaudeProxiedLogin.upstreamURL(base: base, target: target) else {
                    continue
                }
                #expect(url.scheme == base.scheme)
                #expect(url.host == base.host)
                #expect(url.port == base.port)
            }
        }
    }

    // MARK: - Row ER7

    /// A flight over a provider that counts its calls and parks on `stuck` until released.
    private func stuckFlight(
        _ stuck: E1StuckProvider, calls: E1CallCounter
    ) -> ClaudeProxiedLogin.TokenFlight {
        ClaudeProxiedLogin.TokenFlight({
            calls.bump()
            return await stuck.provider()
        })
    }

    @Test("ER7: awaitToken returns the provider's answer, nil and blank included")
    func awaitTokenReturnsTheAnswer() async {
        let sentinel = "SENT-" + UUID().uuidString
        let answered = await ClaudeProxiedLogin.awaitToken(
            ClaudeProxiedLogin.TokenFlight({ sentinel }), within: .seconds(10))
        #expect(answered == .answered(sentinel))
        let none = await ClaudeProxiedLogin.awaitToken(
            ClaudeProxiedLogin.TokenFlight({ nil }), within: .seconds(10))
        #expect(none == .answered(nil))
        let blank = await ClaudeProxiedLogin.awaitToken(
            ClaudeProxiedLogin.TokenFlight({ "  " }), within: .seconds(10))
        #expect(blank == .answered("  "))
    }

    @Test("ER7: an answer that beats the deadline cancels the timer and wins")
    func awaitTokenAnswerBeatsTheDeadline() async {
        let outcome = await ClaudeProxiedLogin.awaitToken(
            ClaudeProxiedLogin.TokenFlight({ "fast" }), within: .seconds(60))
        #expect(outcome == .answered("fast"))
    }

    @Test(
        "ER7: N concurrent requests on a stuck provider call it once and each times out at its own deadline",
        .timeLimit(.minutes(1)))
    func stuckProviderIsCalledOnce() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let flight = stuckFlight(stuck, calls: calls)
        let outcomes = await withTaskGroup(of: ClaudeProxiedLogin.TokenWait.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await ClaudeProxiedLogin.awaitToken(flight, within: .milliseconds(150))
                }
            }
            var all: [ClaudeProxiedLogin.TokenWait] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.count == 8)
        #expect(outcomes.allSatisfy { $0 == .timedOut })
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        #expect(calls.count == 1)
        // No request cancelled the shared call.
        #expect(!stuck.wasCancelled)

        // A later request while the same call is still in flight joins it: no second call.
        let later = await ClaudeProxiedLogin.awaitToken(flight, within: .milliseconds(100))
        #expect(later == .timedOut)
        #expect(calls.count == 1)
        #expect(!stuck.wasCancelled)
        stuck.release(with: nil)
    }

    @Test(
        "ER7: when the stuck call is released a waiting request and the next new request get the token, in two calls",
        .timeLimit(.minutes(1)))
    func releasedCallServesTheWaiterAndTheNextRequest() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let flight = stuckFlight(stuck, calls: calls)
        let token = "SENT-" + UUID().uuidString
        // A request with a long deadline waits on the shared call.
        let waiting = Task { await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(600)) }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        // Another request times out meanwhile and leaves the call running.
        let early = await ClaudeProxiedLogin.awaitToken(flight, within: .milliseconds(100))
        #expect(early == .timedOut)
        #expect(calls.count == 1)

        stuck.release(with: token)
        let served = await waiting.value
        e1Check(served == .answered(token), "the waiting request got the token")
        // The next request starts a fresh call (no caching in the proxy); the provider, already
        // released, answers at once.
        let next = await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(10))
        e1Check(next == .answered(token), "the next request got the token")
        #expect(calls.count == 2)
    }

    @Test(
        "ER7: a request cancelled by its client leaves the shared call running",
        .timeLimit(.minutes(1)))
    func cancelledRequestLeavesTheCallRunning() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let flight = stuckFlight(stuck, calls: calls)
        let waiter = Task { await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(600)) }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        waiter.cancel()
        let outcome = await waiter.value
        #expect(outcome == .cancelled)
        try await e1WaitUntil("the cancelled request has left") { flight.waitingCount == 0 }
        #expect(!stuck.wasCancelled)
        #expect(calls.count == 1)

        // The call is still the one in flight: the next request joins it and is served by it.
        let token = "SENT-" + UUID().uuidString
        let joined = Task { await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(600)) }
        try await e1WaitUntil("the next request waits on the shared call") {
            flight.waitingCount == 1
        }
        stuck.release(with: token)
        let answered = await joined.value
        e1Check(answered == .answered(token), "the next request got the token")
        // It joined the call that was still in flight: the provider was called exactly once.
        #expect(calls.count == 1)
    }

    @Test(
        "ER7: a caller whose task is already cancelled is released at once",
        .timeLimit(.minutes(1)))
    func alreadyCancelledCallerIsReleased() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let flight = stuckFlight(stuck, calls: calls)
        let gate = E1Flag()
        let waiter = Task {
            while !gate.isRaised { await Task.yield() }
            return await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(600))
        }
        waiter.cancel()
        gate.raise()
        let outcome = await waiter.value
        #expect(outcome == .cancelled)
        stuck.release(with: nil)
    }

    @Test(
        "ER7: cancelAll releases every waiter as stopped and cancels the shared call; the flight stays usable",
        .timeLimit(.minutes(1)))
    func cancelAllReleasesWaitersAndCancelsTheCall() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let flight = stuckFlight(stuck, calls: calls)
        let waiters = (0..<3).map { _ in
            Task { await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(600)) }
        }
        try await e1WaitUntil("all three requests wait on the shared call") {
            flight.waitingCount == 3
        }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        flight.cancelAll()
        for waiter in waiters {
            let outcome = await waiter.value
            #expect(outcome == .stopped)
        }
        try await e1WaitUntil("the shared call observes cancellation") { stuck.wasCancelled }
        #expect(calls.count == 1)
        // Let the cancelled call finish; its late return must settle nobody.
        stuck.release(with: nil)
        // A later request starts a fresh call.
        let again = await ClaudeProxiedLogin.awaitToken(flight, within: .seconds(10))
        #expect(again == .answered(nil))
        #expect(calls.count == 2)
    }

    // MARK: - LE1-2's limiter

    @Test("LE1-2: every distinct method and path is due at once, a repeat within the interval is not")
    func pathLimiterLogsEachDistinctPairOnce() {
        let limiter = ClaudeProxiedLogin.PathNoticeLimiter()
        let start = ContinuousClock.now
        #expect(limiter.note(method: "GET", target: "/a", now: start) == 0)
        #expect(limiter.note(method: "GET", target: "/b?x=1", now: start) == 0)
        #expect(limiter.note(method: "POST", target: "/a", now: start) == 0)
        // The same pair, query aside, is a repeat: counted, not logged.
        #expect(limiter.note(method: "GET", target: "/a?other=1", now: start + .seconds(5)) == nil)
        #expect(limiter.note(method: "GET", target: "/b", now: start + .seconds(6)) == nil)
        // Past the interval a repeat is logged again with the count of what was held back.
        #expect(limiter.note(method: "GET", target: "/a", now: start + .seconds(61)) == 2)
    }

    @Test("LE1-2: at most 64 distinct pairs are remembered, and the 65th falls back to one a minute")
    func pathLimiterFallsBackBeyondSixtyFourPairs() {
        let limiter = ClaudeProxiedLogin.PathNoticeLimiter()
        let start = ContinuousClock.now
        for index in 0..<ClaudeProxiedLogin.PathNoticeLimiter.distinctPairLimit {
            #expect(limiter.note(method: "GET", target: "/p\(index)", now: start) == 0)
        }
        // The 65th and 66th distinct pairs are within the minute of the last line: held back.
        #expect(limiter.note(method: "GET", target: "/overflow-a", now: start + .seconds(1)) == nil)
        #expect(limiter.note(method: "GET", target: "/overflow-b", now: start + .seconds(2)) == nil)
        // A pair that was remembered is a repeat, not an overflow: held back within its interval.
        #expect(limiter.note(method: "GET", target: "/p0", now: start + .seconds(3)) == nil)
        // A minute later the next overflow is due, with the count of the three held back; it is
        // still not remembered, so the table stays at 64 and the following one is held back again.
        #expect(limiter.note(method: "GET", target: "/overflow-c", now: start + .seconds(61)) == 3)
        #expect(limiter.note(method: "GET", target: "/overflow-c", now: start + .seconds(62)) == nil)
        // A remembered pair is due again once its own interval has passed.
        #expect(limiter.note(method: "GET", target: "/p0", now: start + .seconds(122)) != nil)
    }

    @Test("LE1-2: the method comes from the closed list, so a made-up one is one pair, OTHER")
    func pathLimiterKeysOnTheLoggableMethod() {
        let limiter = ClaudeProxiedLogin.PathNoticeLimiter()
        let start = ContinuousClock.now
        #expect(limiter.note(method: "BREW", target: "/a", now: start) == 0)
        #expect(limiter.note(method: "WHEN", target: "/a", now: start) == nil)
    }

    @Test("X-HTTP-Method-Override and its variants are recognised, whatever the case")
    func methodOverrideHeaders() {
        for name in [
            "X-HTTP-Method-Override", "x-http-method-override", "X-HTTP-METHOD", "x-method-override",
            "X-Method-Override",
        ] {
            #expect(ClaudeProxiedLogin.isMethodOverrideHeader(name))
        }
        for name in ["X-Method", "Authorization", "Content-Type", "x-http-method-overrides"] {
            #expect(!ClaudeProxiedLogin.isMethodOverrideHeader(name))
        }
    }
}
