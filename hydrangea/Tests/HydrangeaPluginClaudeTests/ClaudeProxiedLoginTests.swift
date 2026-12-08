import Foundation
import Testing

@testable import HydrangeaPluginClaude

// The pure rules of a proxied login: the stand-in (ER4's value), the request-target rule (ER2), the
// path allowlist (table EP), what a log line may carry (LE1-1, LE1-2), the upstream URL rule (ER9)
// and the token wait (ER7). Every credential here is a sentinel built at run time.

struct ClaudeProxiedLoginTests {
    // MARK: - The stand-in and the fixed texts

    // MARK: - Row ER4

    // MARK: - Row ER2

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

    // MARK: - Row ER9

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

    // MARK: - LE1-2's limiter
}
