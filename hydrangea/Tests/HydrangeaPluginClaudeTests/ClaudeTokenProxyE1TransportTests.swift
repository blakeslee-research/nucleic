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

final class E1Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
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

    @Test("LE1-1: the refused-target line is rate limited, with a count of the rest")
    func refusedTargetLineIsRateLimited() async {
        let log = E1LogCapture()
        let label = e1Label()
        let proxy = e1MakeProxy(
            label: label, provider: { nil }, upstream: E1UpstreamRecorder().upstream(), log: log)
        for _ in 0..<4 {
            await proxy.serve(
                reader: E1ScriptedReader([e1RawRequest("CONNECT evil.example:443 HTTP/1.1")]),
                writer: E1CollectingWriter())
        }
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.hasSuffix("(+0 more)") == true)
    }

    @Test("ER1, ER2: the health route is answered before the target rule")
    func healthRouteStillAnswers() async {
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil }, upstream: upstream.upstream(),
            log: E1LogCapture())
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest("GET \(ClaudeTokenProxy.healthPath) HTTP/1.1", headers: [("Host", "x")])
            ]),
            writer: writer)
        #expect(writer.text.hasPrefix("HTTP/1.1 200 OK"))
        #expect(upstream.count == 0)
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

    @Test("ER3: a lease key presented as the bearer is stripped and replaced by the provider's token")
    func leaseKeyBearerIsReplaced() async throws {
        let token = e1Sentinel()
        let leaseKey = ClaudeProxyLeaseKeys.keyPrefix + e1Sentinel()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { token }, upstream: upstream.upstream(),
            log: E1LogCapture())
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages HTTP/1.1",
                    headers: [("Authorization", "Bearer \(leaseKey)"), ("Content-Length", "0")])
            ]),
            writer: E1CollectingWriter())
        let seen = try #require(upstream.requests.first)
        e1Check(seen.values(of: "authorization") == ["Bearer \(token)"], "the provider's bearer only")
        e1Check(e1LeakCount(in: seen.allText, of: [leaseKey]) == 0, "no lease key upstream")
    }

    @Test("ER4: the stand-in is never forwarded, whatever the provider answers", arguments: [
        "token", "none", "blank",
    ])
    func standInIsNeverForwarded(answer: String) async throws {
        let token = e1Sentinel()
        let provider: ClaudeTokenProxy.TokenProvider
        switch answer {
        case "token": provider = { token }
        case "none": provider = { nil }
        default: provider = { "   " }
        }
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: provider, upstream: upstream.upstream(),
            log: E1LogCapture())
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages HTTP/1.1",
                    headers: [
                        ("Authorization", "bearer   \(ClaudeProxiedLogin.standIn)"),
                        ("Content-Length", "0"),
                    ])
            ]),
            writer: E1CollectingWriter())
        let seen = try #require(upstream.requests.first)
        e1Check(
            e1LeakCount(in: seen.allText, of: [ClaudeProxiedLogin.standIn]) == 0,
            "the stand-in is absent from every header")
        if answer == "token" {
            e1Check(seen.values(of: "authorization") == ["Bearer \(token)"], "the provider's bearer")
        } else {
            // ER6: in a proxied container nothing remains, so the upstream answers 401.
            #expect(seen.values(of: "authorization").isEmpty)
        }
    }

    @Test("ER6: with no token the remaining headers go as the client sent them", arguments: [
        "none", "blank",
    ])
    func noTokenForwardsTheClientsHeaders(answer: String) async throws {
        let clientKey = e1Sentinel()
        let apiKey = e1Sentinel()
        let upstream = E1UpstreamRecorder()
        let provider: ClaudeTokenProxy.TokenProvider
        if answer == "none" {
            provider = { nil }
        } else {
            provider = { "" }
        }
        let proxy = e1MakeProxy(
            label: e1Label(), provider: provider, upstream: upstream.upstream(),
            log: E1LogCapture())
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages HTTP/1.1",
                    headers: [
                        ("Authorization", "Bearer \(clientKey)"), ("x-api-key", apiKey),
                        ("Content-Length", "0"),
                    ])
            ]),
            writer: E1CollectingWriter())
        let seen = try #require(upstream.requests.first)
        e1Check(seen.values(of: "authorization") == ["Bearer \(clientKey)"], "the client's own header")
        e1Check(seen.values(of: "x-api-key") == [apiKey], "x-api-key untouched")
    }

    @Test("ER6: a stand-in and nothing else leaves no Authorization at all")
    func standInAloneLeavesNoAuthorization() async throws {
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil }, upstream: upstream.upstream(),
            log: E1LogCapture())
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages HTTP/1.1",
                    headers: [
                        ("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)"),
                        ("Content-Length", "0"),
                    ])
            ]),
            writer: E1CollectingWriter())
        let seen = try #require(upstream.requests.first)
        #expect(seen.values(of: "authorization").isEmpty)
    }

    // MARK: ER7

    @Test("ER7, LE1-3: a provider that never answers gets a local 503 with Retry-After within a bounded wait, and keeps running", .timeLimit(.minutes(1)))
    func stuckProviderGets503() async throws {
        let log = E1LogCapture()
        let upstream = E1UpstreamRecorder()
        let stuck = E1StuckProvider()
        let label = e1Label()
        let proxy = e1MakeProxy(
            label: label, provider: stuck.provider, upstream: upstream.upstream(), log: log,
            deadline: .milliseconds(200))
        let writer = E1CollectingWriter()
        let finished = E1Flag()
        let serving = Task {
            await proxy.serve(
                reader: E1ScriptedReader([
                    e1RawRequest(
                        "POST /v1/messages HTTP/1.1",
                        headers: [("Host", "x"), ("Content-Length", "2")], body: "{}")
                ]),
                writer: writer)
            finished.raise()
        }
        try await e1WaitUntil("the proxy answers a stuck provider") { finished.isRaised }
        await serving.value

        let text = writer.text
        #expect(text.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))
        #expect(text.contains("Retry-After: 2\r\n"))
        #expect(text.contains("api_error"))
        #expect(!text.contains("overloaded_error"))
        #expect(text.contains("The local credential proxy could not obtain a token."))
        #expect(upstream.count == 0)
        // The 503 is the listener's own refusal and is marked as such.
        #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) != nil)
        // The request's deadline passed; the shared provider call was left running.
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        #expect(!stuck.wasCancelled)
        #expect(
            log.lines == [
                "[token-wait] \(label) answered 503 locally: token provider did not answer "
                    + "within 0.2 s (+0 more)"
            ])
        // Opening the gate later finishes the shared call and does nothing else: nobody is waiting.
        stuck.release(with: e1Sentinel())
        #expect(upstream.count == 0)
    }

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

    @Test(
        "ER7: concurrent requests on a stuck provider call it once and each gets its 503 within its deadline",
        .timeLimit(.minutes(1)))
    func concurrentRequestsShareOneProviderCall() async throws {
        let log = E1LogCapture()
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { calls.bump(); return await stuck.provider() },
            upstream: E1UpstreamRecorder().upstream(), log: log, deadline: .milliseconds(150))
        let answers = await withTaskGroup(of: String.self) { group in
            for _ in 0..<6 { group.addTask { await Self.serveMessages(proxy) } }
            var all: [String] = []
            for await answer in group { all.append(answer) }
            return all
        }
        #expect(answers.count == 6)
        #expect(answers.allSatisfy { $0.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n") })
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        #expect(calls.count == 1)
        #expect(!stuck.wasCancelled)

        // Requests that arrive while the same call is still in flight do not start another.
        for _ in 0..<2 {
            let later = await Self.serveMessages(proxy)
            #expect(later.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))
        }
        #expect(calls.count == 1)
        #expect(!stuck.wasCancelled)
        stuck.release(with: nil)
    }

    @Test(
        "ER7: when the stuck call is released a waiting request and the next new request are served with the token, in two calls",
        .timeLimit(.minutes(1)))
    func releasedCallServesTheWaitingAndTheNextRequest() async throws {
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let token = e1Sentinel()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { calls.bump(); return await stuck.provider() },
            upstream: upstream.upstream(), log: E1LogCapture(), deadline: .seconds(30))
        let first = Task { await Self.serveMessages(proxy) }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        stuck.release(with: token)
        let firstAnswer = await first.value
        #expect(firstAnswer.hasPrefix("HTTP/1.1 200 OK"))
        let second = await Self.serveMessages(proxy)
        #expect(second.hasPrefix("HTTP/1.1 200 OK"))
        #expect(calls.count == 2)
        #expect(upstream.count == 2)
        for seen in upstream.requests {
            e1Check(seen.values(of: "authorization") == ["Bearer \(token)"], "each got the token")
        }
    }

    @Test(
        "ER7: a request cancelled by its client leaves the shared call running and logs no token-wait line",
        .timeLimit(.minutes(1)))
    func cancelledRequestLeavesTheCallRunningAndLogsNothing() async throws {
        let log = E1LogCapture()
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let label = e1Label()
        let proxy = e1MakeProxy(
            label: label, provider: { calls.bump(); return await stuck.provider() },
            upstream: E1UpstreamRecorder().upstream(), log: log, deadline: .seconds(30))
        let writer = E1CollectingWriter()
        let serving = Task {
            await proxy.serve(
                reader: E1ScriptedReader([
                    e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
                ]),
                writer: writer)
        }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        serving.cancel()
        await serving.value
        #expect(writer.text.isEmpty)
        #expect(log.lines.isEmpty)
        #expect(!stuck.wasCancelled)
        #expect(stuck.isWaiting)
        #expect(calls.count == 1)
        #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
        stuck.release(with: nil)
    }

    @Test(
        "ER7: stopping the proxy answers a waiting request with the local 503 and cancels the shared call",
        .timeLimit(.minutes(1)))
    func stopReleasesWaitersAndCancelsTheCall() async throws {
        let log = E1LogCapture()
        let stuck = E1StuckProvider()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: stuck.provider, upstream: upstream.upstream(), log: log,
            deadline: .seconds(30))
        let serving = Task { await Self.serveMessages(proxy) }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        await proxy.stop()
        let answer = await serving.value
        #expect(answer.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))
        #expect(answer.contains("api_error"))
        try await e1WaitUntil("the shared call observes cancellation") { stuck.wasCancelled }
        #expect(upstream.count == 0)
        // The proxy stopping is not a token-wait time-out.
        #expect(log.lines(containing: "[token-wait]").isEmpty)
        stuck.release(with: nil)
    }

    // MARK: Forwarded headers

    @Test("ER3: X-HTTP-Method-Override and its variants never go upstream, whatever the case")
    func methodOverrideHeadersAreDropped() async throws {
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { "tok-" + e1Sentinel() }, upstream: upstream.upstream(),
            log: E1LogCapture())
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest(
                    "POST /v1/messages HTTP/1.1",
                    headers: [
                        ("X-HTTP-Method-Override", "DELETE"), ("x-http-method", "PUT"),
                        ("X-METHOD-OVERRIDE", "PATCH"), ("anthropic-version", "2023-06-01"),
                        ("Content-Length", "0"),
                    ])
            ]),
            writer: writer)
        let seen = try #require(upstream.requests.first)
        for name in ["x-http-method-override", "x-http-method", "x-method-override"] {
            e1Check(seen.values(of: name).isEmpty, "\(name) is dropped")
        }
        #expect(seen.values(of: "anthropic-version") == ["2023-06-01"])
    }

    // MARK: The upstream-failure line

    @Test("ER9: the upstream-failure line names the error's type, domain and code, never its URL or query")
    func upstreamFailureLineCarriesNoQuery() async throws {
        let sentinel = e1Sentinel()
        let url = try #require(URL(string: "http://127.0.0.1:9/v1/messages?key=\(sentinel)"))
        let failure = URLError(
            .cannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
                NSLocalizedDescriptionKey: "could not connect to \(url.absoluteString)",
            ])
        let log = E1LogCapture()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil }, upstream: { _ in throw failure }, log: log)
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
            ]),
            writer: writer)
        #expect(writer.text.hasPrefix("HTTP/1.1 502 "))
        let lines = log.lines(containing: "upstream failed")
        #expect(lines.count == 1)
        e1Check(
            e1LeakCount(in: log.lines, of: [sentinel, "key=", "127.0.0.1:9"]) == 0,
            "no failing URL and no query in any line")
        e1Check(
            lines.first?.contains("domain \(NSURLErrorDomain), code \(URLError.cannotConnectToHost.rawValue)")
                == true,
            "the line names the domain and the code")
    }

    @Test("ER9: the early-end line names the error's type, domain and code, never its URL or query")
    func earlyEndLineCarriesNoQuery() async throws {
        let sentinel = e1Sentinel()
        let url = try #require(URL(string: "http://127.0.0.1:9/v1/messages?key=\(sentinel)"))
        let failure = URLError(
            .networkConnectionLost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
                NSLocalizedDescriptionKey: "lost the connection to \(url.absoluteString)",
            ])
        let log = E1LogCapture()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil },
            upstream: { _ in
                ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [],
                    body: AsyncThrowingStream<Data, Error> { continuation in
                        continuation.yield(Data("partial".utf8))
                        continuation.finish(throwing: failure)
                    })
            },
            log: log)
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
            ]),
            writer: writer)
        let lines = log.lines(containing: "ended early")
        #expect(lines.count == 1)
        e1Check(
            e1LeakCount(in: log.lines + [writer.text], of: [sentinel, "key=", "127.0.0.1:9"]) == 0,
            "no failing URL and no query in any line")
        e1Check(
            lines.first?.contains("domain \(NSURLErrorDomain), code \(URLError.networkConnectionLost.rawValue)")
                == true,
            "the line names the domain and the code")
    }

    @Test("ER7: a provider that answers in time is served normally", .timeLimit(.minutes(1)))
    func promptProviderIsServed() async throws {
        let upstream = E1UpstreamRecorder()
        let token = e1Sentinel()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { token }, upstream: upstream.upstream(),
            log: E1LogCapture(), deadline: .milliseconds(200))
        let writer = E1CollectingWriter()
        await proxy.serve(
            reader: E1ScriptedReader([
                e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
            ]),
            writer: writer)
        #expect(writer.text.hasPrefix("HTTP/1.1 200 OK"))
        #expect(upstream.count == 1)
    }

    @Test("LE1-3: the token-wait line is rate limited")
    func tokenWaitLineIsRateLimited() async throws {
        let log = E1LogCapture()
        let stuck = E1StuckProvider()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: stuck.provider, upstream: E1UpstreamRecorder().upstream(),
            log: log, deadline: .milliseconds(50))
        for _ in 0..<3 {
            await proxy.serve(
                reader: E1ScriptedReader([
                    e1RawRequest("POST /v1/messages HTTP/1.1", headers: [("Content-Length", "0")])
                ]),
                writer: E1CollectingWriter())
        }
        #expect(log.lines.count == 1)
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        stuck.release(with: nil)
    }

    // MARK: Table EP: guardedUpstream

    private static func request(
        _ method: String, _ path: String, headers: [(name: String, value: String)] = []
    ) -> ClaudeTokenProxy.UpstreamRequest {
        ClaudeTokenProxy.UpstreamRequest(
            method: method, path: path, headers: headers, body: Data("{}".utf8))
    }

    @Test("EP1: POST /v1/messages is forwarded in both policies", arguments: [
        ClaudeTokenProxy.UpstreamPathPolicy.enforce, .observe,
    ])
    func guardForwardsMessages(policy: ClaudeTokenProxy.UpstreamPathPolicy) async throws {
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let guarded = ClaudeTokenProxy.guardedUpstream(recorder.upstream(), policy: policy, log: log)
        let response = try await guarded(Self.request("POST", "/v1/messages?beta=true"))
        #expect(response.status == 200)
        let body = String(decoding: try await e1Collect(response), as: UTF8.self)
        #expect(body == "forwarded")
        #expect(recorder.requests.map(\.path) == ["/v1/messages?beta=true"])
        #expect(log.lines.isEmpty)
    }

    @Test("EP2: HEAD /api/hello is answered locally with 200 and an empty body in both policies", arguments: [
        ClaudeTokenProxy.UpstreamPathPolicy.enforce, .observe,
    ])
    func guardAnswersHello(policy: ClaudeTokenProxy.UpstreamPathPolicy) async throws {
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let guarded = ClaudeTokenProxy.guardedUpstream(recorder.upstream(), policy: policy, log: log)
        let response = try await guarded(Self.request("HEAD", "/api/hello"))
        #expect(response.status == 200)
        let body = try await e1Collect(response)
        #expect(body.isEmpty)
        #expect(recorder.count == 0)
        #expect(log.lines.isEmpty)
    }

    private static let refusedRows: [(method: String, target: String)] = [
        ("POST", "/v1/messages/count_tokens"),
        ("GET", "/v1/models"),
        ("POST", "/v1/messages/"),
        ("POST", "/v1//messages"),
        ("GET", "/api/claude_cli/bootstrap"),
        ("POST", "/api/event_logging/v2/batch?x=1"),
        ("GET", "/v1/messages"),
        ("HEAD", "/api/hello/"),
        ("PUT", "/v1/messages"),
    ]

    @Test("EP3: anything else is refused locally with 403 under enforce, and logged")
    func guardRefusesUnderEnforce() async throws {
        for row in Self.refusedRows {
            let log = E1LogCapture()
            let recorder = E1UpstreamRecorder()
            let label = e1Label()
            let guarded = ClaudeTokenProxy.guardedUpstream(
                recorder.upstream(), policy: .enforce, log: log, label: label,
                notices: ClaudeProxiedLogin.PathNoticeLimiter(interval: .zero))
            let response = try await guarded(Self.request(row.method, row.target))
            #expect(response.status == 403)
            let body = String(decoding: try await e1Collect(response), as: UTF8.self)
            #expect(body.contains("permission_error"))
            #expect(body.contains("path not allowed by the local credential proxy"))
            #expect(recorder.count == 0)
            let path = String(row.target.split(separator: "?", maxSplits: 1).first ?? "")
            #expect(log.lines == ["[path-refused] \(label) \(row.method) \(path) enforced (+0 more)"])
        }
    }

    @Test("EP3: under observe the same requests are forwarded, and logged as observed")
    func guardForwardsUnderObserve() async throws {
        for row in Self.refusedRows {
            let log = E1LogCapture()
            let recorder = E1UpstreamRecorder()
            let label = e1Label()
            let guarded = ClaudeTokenProxy.guardedUpstream(
                recorder.upstream(), policy: .observe, log: log, label: label,
                notices: ClaudeProxiedLogin.PathNoticeLimiter(interval: .zero))
            let response = try await guarded(Self.request(row.method, row.target))
            #expect(response.status == 200)
            let body = String(decoding: try await e1Collect(response), as: UTF8.self)
            #expect(body == "forwarded")
            #expect(recorder.requests.map(\.path) == [row.target])
            let path = String(row.target.split(separator: "?", maxSplits: 1).first ?? "")
            #expect(log.lines == ["[path-refused] \(label) \(row.method) \(path) observed (+0 more)"])
        }
    }

    @Test("LE1-2: a repeated method and path is logged once within the minute, and counted")
    func guardLineIsRateLimited() async throws {
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let label = e1Label()
        let guarded = ClaudeTokenProxy.guardedUpstream(
            recorder.upstream(), policy: .enforce, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
        for _ in 0..<5 {
            _ = try await guarded(Self.request("GET", "/v1/models"))
        }
        #expect(log.lines == ["[path-refused] \(label) GET /v1/models enforced (+0 more)"])
        #expect(recorder.count == 0)
    }

    @Test("LE1-2: three distinct paths give three lines at once, in order, each with its own path")
    func distinctPathsAreEachLoggedAtOnce() async throws {
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let label = e1Label()
        let guarded = ClaudeTokenProxy.guardedUpstream(
            recorder.upstream(), policy: .enforce, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
        for target in ["/v1/models", "/api/claude_cli/bootstrap", "/v1/messages/count_tokens"] {
            _ = try await guarded(Self.request("GET", target))
        }
        _ = try await guarded(Self.request("GET", "/v1/models?again=1"))
        #expect(
            log.lines == [
                "[path-refused] \(label) GET /v1/models enforced (+0 more)",
                "[path-refused] \(label) GET /api/claude_cli/bootstrap enforced (+0 more)",
                "[path-refused] \(label) GET /v1/messages/count_tokens enforced (+0 more)",
            ])
        #expect(recorder.count == 0)
    }

    @Test("LE1-2: the 65th distinct pair is rate limited (it falls back to one line a minute)")
    func sixtyFifthDistinctPairIsRateLimited() async throws {
        let log = E1LogCapture()
        let recorder = E1UpstreamRecorder()
        let label = e1Label()
        let guarded = ClaudeTokenProxy.guardedUpstream(
            recorder.upstream(), policy: .enforce, log: log, label: label,
            notices: ClaudeProxiedLogin.PathNoticeLimiter())
        for index in 0..<65 {
            _ = try await guarded(Self.request("GET", "/distinct/\(index)"))
        }
        #expect(log.lines.count == ClaudeProxiedLogin.PathNoticeLimiter.distinctPairLimit)
        #expect(log.lines.last == "[path-refused] \(label) GET /distinct/63 enforced (+0 more)")
        e1Check(
            e1LeakCount(in: log.lines, of: ["/distinct/64"]) == 0, "the 65th pair has no line yet")
        #expect(recorder.count == 0)
    }

    @Test("EP3, ER7: a refused path leaves no local-rejection mark under enforce or observe (only the token-wait 503 marks)")
    func guardLeavesNoLocalRejectionMark() async throws {
        let enforcedLabel = e1Label()
        let observedLabel = e1Label()
        let enforcing = ClaudeTokenProxy.guardedUpstream(
            E1UpstreamRecorder().upstream(), policy: .enforce, log: E1LogCapture(),
            label: enforcedLabel, notices: ClaudeProxiedLogin.PathNoticeLimiter())
        let observing = ClaudeTokenProxy.guardedUpstream(
            E1UpstreamRecorder().upstream(), policy: .observe, log: E1LogCapture(),
            label: observedLabel, notices: ClaudeProxiedLogin.PathNoticeLimiter())
        let refused = try await enforcing(Self.request("GET", "/v1/models"))
        _ = try await observing(Self.request("GET", "/v1/models"))
        #expect(refused.status == 403)
        #expect(ControlSocketLocalRejections.shared.lastRejection(label: enforcedLabel) == nil)
        #expect(ControlSocketLocalRejections.shared.lastRejection(label: observedLabel) == nil)
    }

    @Test("LE1-2: the limiter carries the count of what it suppressed into the next line")
    func limiterCarriesTheCount() {
        let limiter = ClaudeTokenProxy.LegacyAdmissionCounter()
        let start = ContinuousClock.now
        #expect(limiter.note(now: start) == 0)
        #expect(limiter.note(now: start + .seconds(1)) == nil)
        #expect(limiter.note(now: start + .seconds(30)) == nil)
        #expect(limiter.note(now: start + .seconds(61)) == 2)
        #expect(limiter.note(now: start + .seconds(62)) == nil)
        #expect(
            ClaudeTokenProxy.pathRefusedLine(
                label: "model-proxy", method: "GET", target: "/v1/models", enforced: false, more: 2)
                == "[path-refused] model-proxy GET /v1/models observed (+2 more)")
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

    @Test(
        "ER2: raw non-origin request lines over the Unix listener are never forwarded",
        arguments: e1NonOriginRequestLines + ["CONNECT 127.0.0.1:9 HTTP/1.1"])
    func liveRefusesNonOriginTargets(requestLine: String) async throws {
        let upstream = E1UpstreamRecorder()
        let calls = E1CallCounter()
        let sentinel = e1Sentinel()
        let log = E1LogCapture()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { calls.bump(); return sentinel },
            upstream: upstream.upstream(), log: log)
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send(
                requestLine, headers: [("Host", "evil.example"), ("Authorization", "Bearer \(sentinel)")])
        }
        // What the framing layer hands the proxy decides between a local 400 and a parse error
        // (a closed connection); a forward is never an answer.
        if let response { #expect((400...499).contains(response.status)) }
        #expect(upstream.count == 0)
        #expect(calls.count == 0)
        e1Check(
            e1LeakCount(in: log.lines, of: [sentinel, "evil.example"]) == 0,
            "no sentinel and no target text in a line")
    }

    // MARK: ER3 to ER6 on the live transport

    @Test("ER4, ER5, ER3: over the Unix listener the upstream gets the provider's bearer and never the stand-in or a lease key")
    func liveHeadersAreRewritten() async throws {
        let token = e1Sentinel()
        let leaseKey = ClaudeProxyLeaseKeys.keyPrefix + e1Sentinel()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { token }, upstream: upstream.upstream(),
            log: E1LogCapture())
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send(
                "POST /v1/messages?beta=true HTTP/1.1",
                headers: [
                    ("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)"),
                    (ClaudeTokenProxy.leaseKeyHeader, leaseKey),
                    ("Content-Type", "application/json"),
                ], body: "{}")
        }
        #expect(response?.status == 200)
        let seen = try #require(upstream.requests.first)
        #expect(seen.path == "/v1/messages?beta=true")
        e1Check(seen.values(of: "authorization") == ["Bearer \(token)"], "exactly the provider's bearer")
        e1Check(
            e1LeakCount(
                in: seen.allText,
                of: [ClaudeProxiedLogin.standIn, leaseKey, ClaudeProxyLeaseKeys.keyPrefix]) == 0,
            "neither the stand-in nor a lease key goes upstream")
        #expect(seen.values(of: ClaudeTokenProxy.leaseKeyHeader).isEmpty)
    }

    @Test("ER6: over the Unix listener a missing token leaves no Authorization")
    func liveNoTokenLeavesNoAuthorization() async throws {
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil }, upstream: upstream.upstream(),
            log: E1LogCapture())
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")], body: "{}")
        }
        #expect(response?.status == 200)
        let seen = try #require(upstream.requests.first)
        #expect(seen.values(of: "authorization").isEmpty)
    }

    // MARK: ER7 on the live transport

    @Test("ER7, LE1-3: over the Unix listener a stuck provider gets 503 with Retry-After within a bounded wait, and its call is left running", .timeLimit(.minutes(1)))
    func liveStuckProviderGets503() async throws {
        let log = E1LogCapture()
        let upstream = E1UpstreamRecorder()
        let stuck = E1StuckProvider()
        let calls = E1CallCounter()
        let label = e1Label()
        let proxy = e1MakeProxy(
            label: label, provider: { calls.bump(); return await stuck.provider() },
            upstream: upstream.upstream(), log: log, deadline: .milliseconds(200))
        let (response, cancelledWhileProxyRuns) = try await e1WithUnixProxy(proxy) { client in
            let response = try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")], body: "{}")
            // A second request while the same call is still in flight starts no other.
            let second = try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [("Authorization", "Bearer \(ClaudeProxiedLogin.standIn)")], body: "{}")
            #expect(second?.status == 503)
            return (response, stuck.wasCancelled)
        }
        let answer = try #require(response)
        #expect(answer.status == 503)
        #expect(answer.header("Retry-After") == "2")
        #expect(answer.text.contains("api_error"))
        #expect(!answer.text.contains("overloaded_error"))
        #expect(answer.text.contains("The local credential proxy could not obtain a token."))
        #expect(upstream.count == 0)
        #expect(calls.count == 1)
        // Nothing a request did cancelled the shared call; only the proxy's stop does.
        #expect(!cancelledWhileProxyRuns)
        #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) != nil)
        try await e1WaitUntil("stopping the proxy cancels the shared call") { stuck.wasCancelled }
        #expect(log.lines(containing: "[token-wait]").count == 1)
        #expect(log.lines.first?.hasPrefix("[token-wait] \(label) answered 503 locally") == true)
        stuck.release(with: nil)
    }

    @Test("ER3: over the Unix listener the method-override headers never go upstream", .timeLimit(.minutes(1)))
    func liveMethodOverrideHeadersAreDropped() async throws {
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { "tok-" + e1Sentinel() }, upstream: upstream.upstream(),
            log: E1LogCapture())
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send(
                "POST /v1/messages HTTP/1.1",
                headers: [
                    ("X-HTTP-Method-Override", "DELETE"), ("X-HTTP-Method", "PUT"),
                    ("x-method-override", "PATCH"), ("anthropic-version", "2023-06-01"),
                ], body: "{}")
        }
        #expect(response?.status == 200)
        let seen = try #require(upstream.requests.first)
        for name in ["x-http-method-override", "x-http-method", "x-method-override"] {
            e1Check(seen.values(of: name).isEmpty, "\(name) is dropped")
        }
        #expect(seen.values(of: "anthropic-version") == ["2023-06-01"])
    }

    @Test("ER9: over the Unix listener the upstream-failure line carries no failing URL or query", .timeLimit(.minutes(1)))
    func liveUpstreamFailureLineCarriesNoQuery() async throws {
        let sentinel = e1Sentinel()
        let url = try #require(URL(string: "http://127.0.0.1:9/v1/messages?key=\(sentinel)"))
        let failure = URLError(
            .cannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
            ])
        let log = E1LogCapture()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: { nil }, upstream: { _ in throw failure }, log: log)
        let response = try await e1WithUnixProxy(proxy) { client in
            try await client.send("POST /v1/messages HTTP/1.1", body: "{}")
        }
        #expect(response?.status == 502)
        #expect(log.lines(containing: "upstream failed").count == 1)
        e1Check(
            e1LeakCount(in: log.lines, of: [sentinel, "key=", "127.0.0.1:9"]) == 0,
            "no failing URL and no query in any line")
    }

    @Test("ER7: stopping the proxy while a request waits on a stuck provider ends the wait and cancels the shared call", .timeLimit(.minutes(1)))
    func liveStopEndsAWaitingRequest() async throws {
        let stuck = E1StuckProvider()
        let upstream = E1UpstreamRecorder()
        let proxy = e1MakeProxy(
            label: e1Label(), provider: stuck.provider, upstream: upstream.upstream(),
            log: E1LogCapture(), deadline: .seconds(30))
        let path = "/tmp/nuc-e1-\(UUID().uuidString.prefix(8)).sock"
        _ = try await proxy.start(unixSocketPath: path)
        let client = E1UnixClient(socketPath: path)
        let sending = Task {
            try await client.send("POST /v1/messages HTTP/1.1", body: "{}")
        }
        try await e1WaitUntil("the provider is parked") { stuck.isWaiting }
        await proxy.stopAndWait()
        // The wait ends (a 503 if the answer got out before the close, else a closed connection).
        let answer = try await sending.value
        if let answer { #expect(answer.status == 503) }
        try await e1WaitUntil("the shared call observes cancellation") { stuck.wasCancelled }
        #expect(upstream.count == 0)
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
        stuck.release(with: nil)
    }
}

#endif
