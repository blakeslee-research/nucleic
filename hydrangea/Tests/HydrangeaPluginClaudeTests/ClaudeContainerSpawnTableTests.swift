import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

@testable import HydrangeaPluginClaude

// Table ES: what a genuine-Claude container spawn gets. One test per row (ES1 to ES7), L through
// the provider with nothing staged, and a sweep of every combination of the table's inputs against
// an independent statement of the table. The tokens are sentinels built at run time; an assertion
// that involves one is a plain Boolean, so a failure never echoes it.

/// The fake leasing of the lease-key suite: a lease issues a key from a ``ClaudeProxyLeaseKeys``,
/// and the listener either serves or does not.
private actor SpawnLeases: ClaudeContainerModelProxyLeasing {
    nonisolated let keys = ClaudeProxyLeaseKeys()
    private let listening: Bool
    private(set) var acquisitions = 0

    init(listening: Bool = true) { self.listening = listening }

    func acquire(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool {
        Issue.record("a keyed host is acquired through acquireKeyed")
        return false
    }

    func acquireKeyed(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> ClaudeContainerModelProxyGrant {
        acquisitions += 1
        guard listening else { return ClaudeContainerModelProxyGrant(listening: false) }
        return ClaudeContainerModelProxyGrant(
            listening: true, leaseKey: keys.issue(lessee: "genuine|\(session?.rawValue ?? "-")"))
    }

    func isActive(container: String, target: TranslationTarget?) async -> Bool { listening }

    func release(container: String, target: TranslationTarget?, session: SessionID?) async {}
}

private let baseURL = "http://127.0.0.1:9098"
private let nonessential = ClaudeProxiedLogin.nonessentialTrafficVariable
private let session = SessionID(rawValue: "session-spawn-table")

private func spec(relayed: Bool) -> ContainerSpec {
    ContainerSpec(
        name: "spawn-table-container", image: "image", mounts: [], workdir: "/work", env: [:],
        idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/home",
        relayedSockets: relayed
            ? [
                ContainerSpec.RelayedSocket(
                    name: WorkspaceGuestContract.proxySocketName,
                    hostPath: "/tmp/nuc-spawn-table.sock")
            ] : [])
}

private func makeProxy(
    enabled: Bool = true, provider: (@Sendable () async -> String?)?,
    leases: (any ClaudeContainerModelProxyLeasing)?, log: E1LogCapture,
    resolveTarget: @escaping TranslationTarget.Resolver = { _ in nil }
) -> ClaudeModelProxy {
    ClaudeModelProxy(
        host: ClaudeModelProxyHost(
            oauthTokenProvider: provider,
            tokenProxyEnabled: { enabled },
            resolveTarget: resolveTarget,
            translationCredentials: FakeCredentialPort(),
            translatedAPIKeyPlaceholder: "translated-placeholder",
            containerBaseURL: baseURL,
            containerLeases: leases,
            log: log))
}

private func spawn(
    _ proxy: ClaudeModelProxy, environment: [String: String], relayed: Bool = true,
    model: String? = nil
) async throws -> [String: String] {
    let container = spec(relayed: relayed)
    return try await proxy.containerSpawnEnvironment(
        environment, session: session, model: model, container: container.name, spec: container)
}

/// Whether any key or value of `environment` contains `needle`.
private func holds(_ environment: [String: String], _ needle: String) -> Bool {
    environment.contains { $0.key.contains(needle) || $0.value.contains(needle) }
}

/// The two lines the host logs once per process; the suite is serialized and resets them.
private let offLine =
    "Claude container login: token proxy is off by setting; containers receive the access token"
private let noProxyLine =
    "Claude container login: this host has no container credential proxy; "
    + "containers receive the access token"

@Suite(.serialized)
struct ClaudeContainerSpawnTableTests {
    init() { ClaudeModelProxy.onceNotices.reset() }

    // MARK: ES1

    @Test("ES1: the lever off leaves the environment as it is, and LE1-5 is logged once per process")
    func es1LeverOff() async throws {
        let token = e1Sentinel()
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let proxy = makeProxy(enabled: false, provider: { token }, leases: leases, log: log)
        let staged = ["CLAUDE_CODE_OAUTH_TOKEN": token, "KEEP_ME": "1"]
        let first = try await spawn(proxy, environment: staged)
        let second = try await spawn(proxy, environment: staged)
        // By design: the rollback lever keeps today's plaintext spawn.
        e1Check(first == staged && second == staged, "the staged token is kept, by design")
        #expect(first[nonessential] == nil)
        #expect(first["ANTHROPIC_BASE_URL"] == nil)
        #expect(await leases.acquisitions == 0)
        #expect(log.lines == [offLine])
        await proxy.shutdown()
    }

    // MARK: ES2

    @Test("ES2: an Anthropic API key leaves the environment as it is (the API-key lane is not proxied)")
    func es2APIKeyLane() async throws {
        let token = e1Sentinel()
        let apiKey = e1Sentinel()
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: leases, log: log)
        let staged = ["ANTHROPIC_API_KEY": apiKey, "KEEP_ME": "1"]
        let result = try await spawn(proxy, environment: staged)
        e1Check(result == staged, "the environment is unchanged")
        #expect(result[nonessential] == nil)
        #expect(await leases.acquisitions == 0)
        #expect(log.lines.isEmpty)
        await proxy.shutdown()
    }

    @Test("ES2: the API-key lane drops a staged OAuth login and keeps everything else")
    func es2DropsAStagedOAuthToken() async throws {
        let token = e1Sentinel()
        let apiKey = e1Sentinel()
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let calls = E1CallCounter()
        let proxy = makeProxy(
            provider: { calls.bump(); return token }, leases: leases, log: log)
        let staged = [
            "ANTHROPIC_API_KEY": apiKey, "CLAUDE_CODE_OAUTH_TOKEN": token, "KEEP_ME": "1",
        ]
        let result = try await spawn(proxy, environment: staged)
        e1Check(!holds(result, token), "no value or name of the result holds the OAuth token")
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == nil, "the OAuth variable is gone")
        e1Check(
            result == ["ANTHROPIC_API_KEY": apiKey, "KEEP_ME": "1"],
            "the key and the rest are kept")
        #expect(result[nonessential] == nil)
        #expect(calls.count == 0)
        #expect(await leases.acquisitions == 0)
        #expect(log.lines.isEmpty)
        await proxy.shutdown()
    }

    @Test("ES2: a blank API key is no key")
    func es2BlankKeyIsNoKey() async throws {
        let token = e1Sentinel()
        let proxy = makeProxy(provider: { token }, leases: SpawnLeases(), log: E1LogCapture())
        let result = try await spawn(
            proxy, environment: ["ANTHROPIC_API_KEY": "  ", "CLAUDE_CODE_OAUTH_TOKEN": token])
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn, "the stand-in is set")
        await proxy.shutdown()
    }

    // MARK: ES3

    @Test("ES3: with no login to protect the environment is unchanged and no lease is taken", arguments: [
        "no provider", "provider answers nothing", "provider answers blank", "blank staged and no provider",
    ])
    func es3NoLogin(variant: String) async throws {
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let provider: (@Sendable () async -> String?)?
        var staged: [String: String] = ["KEEP_ME": "1"]
        switch variant {
        case "provider answers nothing": provider = { nil }
        case "provider answers blank": provider = { "   " }
        case "blank staged and no provider":
            provider = nil
            staged["CLAUDE_CODE_OAUTH_TOKEN"] = "  "
        default: provider = nil
        }
        let proxy = makeProxy(provider: provider, leases: leases, log: log)
        let result = try await spawn(proxy, environment: staged)
        #expect(result == staged)
        #expect(result[nonessential] == nil)
        #expect(await leases.acquisitions == 0)
        #expect(log.lines.isEmpty)
        await proxy.shutdown()
    }

    // MARK: ES4

    @Test("ES1: with the lever off and nothing staged the environment holds no token at all")
    func es1NothingStagedHoldsNoToken() async throws {
        let token = e1Sentinel()
        let leases = SpawnLeases()
        let calls = E1CallCounter()
        let proxy = makeProxy(
            enabled: false, provider: { calls.bump(); return token }, leases: leases,
            log: E1LogCapture())
        let staged = ["KEEP_ME": "1"]
        let result = try await spawn(proxy, environment: staged)
        // The closed direction: the turn fails as not logged in; the login is never handed over.
        e1Check(result == staged, "unchanged")
        e1Check(!holds(result, token), "no token anywhere")
        #expect(result["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(calls.count == 0)
        #expect(await leases.acquisitions == 0)
        await proxy.shutdown()
    }

    @Test("ES4: with no container proxy and nothing staged the environment holds no token at all")
    func es4NothingStagedHoldsNoToken() async throws {
        let token = e1Sentinel()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: nil, log: log)
        let staged = ["KEEP_ME": "1"]
        let result = try await spawn(proxy, environment: staged)
        // The closed direction: the turn fails as not logged in; the login is never handed over.
        e1Check(result == staged, "unchanged")
        e1Check(!holds(result, token), "no token anywhere")
        #expect(result["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(result[nonessential] == nil)
        #expect(result["ANTHROPIC_BASE_URL"] == nil)
        #expect(log.lines == [noProxyLine])
        await proxy.shutdown()
    }

    @Test("ES4: a host with no container proxy keeps the staged token, and LE1-6 is logged once per process")
    func es4NoContainerProxy() async throws {
        let token = e1Sentinel()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: nil, log: log)
        let staged = ["CLAUDE_CODE_OAUTH_TOKEN": token]
        let first = try await spawn(proxy, environment: staged)
        let second = try await spawn(proxy, environment: staged)
        // By design: there is no proxy to hand the login to on this host.
        e1Check(first == staged && second == staged, "the staged token is kept, by design")
        #expect(first[nonessential] == nil)
        #expect(first["ANTHROPIC_BASE_URL"] == nil)
        #expect(log.lines == [noProxyLine])
        await proxy.shutdown()
    }

    @Test("ES4: with no container proxy and no relay the spawn still never becomes ES6")
    func es4WithoutRelayIsStillEs4() async throws {
        let token = e1Sentinel()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: nil, log: log)
        let staged = ["CLAUDE_CODE_OAUTH_TOKEN": token]
        let result = try await spawn(proxy, environment: staged, relayed: false)
        e1Check(result == staged, "unchanged, not a refusal")
        await proxy.shutdown()
    }

    // MARK: ES5

    @Test("ES5, LE1-4: a container created without the relay refuses the turn with the fixed text, every time")
    func es5NoRelay() async throws {
        let token = e1Sentinel()
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: leases, log: log)
        for _ in 0..<2 {
            do {
                _ = try await spawn(
                    proxy, environment: ["CLAUDE_CODE_OAUTH_TOKEN": token], relayed: false)
                Issue.record("ES5 must throw")
            } catch let error as BackendError {
                guard case .protocolViolation(let message) = error else {
                    Issue.record("ES5 throws protocolViolation")
                    continue
                }
                #expect(message == ClaudeProxiedLogin.noRelayMessage)
                e1Check(
                    !String(describing: error).contains(token)
                        && !String(reflecting: error).contains(token),
                    "the error holds no token")
            }
        }
        #expect(await leases.acquisitions == 0)
        #expect(log.lines == Array(repeating: "Claude container login: turn not started reason noRelay", count: 2))
        await proxy.shutdown()
    }

    // MARK: ES6

    @Test("ES6, LE1-4: a listener that is not serving refuses the turn with the fixed text, never the plain token")
    func es6NotListening() async throws {
        let token = e1Sentinel()
        let leases = SpawnLeases(listening: false)
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: leases, log: log)
        for _ in 0..<2 {
            do {
                let result = try await spawn(proxy, environment: ["CLAUDE_CODE_OAUTH_TOKEN": token])
                e1Check(false, "ES6 must throw, got \(result.count) variables")
            } catch let error as BackendError {
                guard case .protocolViolation(let message) = error else {
                    Issue.record("ES6 throws protocolViolation")
                    continue
                }
                #expect(message == ClaudeProxiedLogin.unavailableMessage)
                e1Check(
                    !String(describing: error).contains(token)
                        && !String(reflecting: error).contains(token),
                    "the error holds no token")
            }
        }
        #expect(await leases.acquisitions == 2)
        #expect(
            log.lines == Array(
                repeating: "Claude container login: turn not started reason notListening", count: 2))
        e1Check(e1LeakCount(in: log.lines, of: [token]) == 0, "no token in a line")
        await proxy.shutdown()
    }

    // MARK: ES7

    @Test("ES7: proxied: the stand-in, the nonessential-traffic variable, the base URL, the key only in the custom headers")
    func es7Proxied() async throws {
        let token = e1Sentinel()
        let refresh = e1Sentinel()
        let auth = e1Sentinel()
        let leases = SpawnLeases()
        let log = E1LogCapture()
        let proxy = makeProxy(provider: { token }, leases: leases, log: log)
        let staged = [
            "CLAUDE_CODE_OAUTH_TOKEN": token,
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN": refresh,
            "ANTHROPIC_AUTH_TOKEN": auth,
            "ANTHROPIC_CUSTOM_HEADERS": "X-Trace: one",
            nonessential: "0",
            "KEEP_ME": "kept",
        ]
        let result = try await spawn(proxy, environment: staged)

        e1Check(
            !holds(result, token) && !holds(result, refresh) && !holds(result, auth),
            "no value or name of the result holds a staged credential")
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn, "the stand-in is set")
        #expect(result[nonessential] == "1")
        #expect(result["ANTHROPIC_BASE_URL"] == baseURL)
        e1Check(result["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"] == nil, "the refresh token is removed")
        e1Check(result["ANTHROPIC_AUTH_TOKEN"] == nil, "the auth token is removed")
        #expect(result["KEEP_ME"] == "kept")

        let key = try #require(leases.keys.key(for: "genuine|\(session.rawValue)"))
        e1Check(
            result["ANTHROPIC_CUSTOM_HEADERS"]
                == "X-Trace: one\n\(ClaudeTokenProxy.leaseKeyHeader): \(key)",
            "the lease header is merged into the custom headers")
        // The lease key appears in exactly one variable.
        let carriers = result.filter { $0.value.contains(key) }.map(\.key)
        #expect(carriers == ["ANTHROPIC_CUSTOM_HEADERS"])
        #expect(log.lines.isEmpty)
        // The key is not the stand-in, and the stand-in is not key-shaped.
        e1Check(ClaudeProxiedLogin.standIn != key, "the stand-in is not the lease key")
        #expect(!ClaudeProxiedLogin.standIn.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))
        await proxy.shutdown()
    }

    @Test("ES7: the token comes from the provider when nothing is staged, asked once per spawn")
    func es7LoginThroughTheProvider() async throws {
        let token = e1Sentinel()
        let calls = E1CallCounter()
        let leases = SpawnLeases()
        let proxy = makeProxy(
            provider: { calls.bump(); return token }, leases: leases, log: E1LogCapture())
        let result = try await spawn(proxy, environment: ["KEEP_ME": "1"])
        e1Check(!holds(result, token), "no value of the result holds the token")
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn, "the stand-in is set")
        #expect(result[nonessential] == "1")
        #expect(calls.count == 1)
        // A second spawn asks once more, never twice.
        _ = try await spawn(proxy, environment: ["KEEP_ME": "1"])
        #expect(calls.count == 2)
        await proxy.shutdown()
    }

    @Test("ES7: a staged token is enough, and the provider is not asked in the spawn")
    func es7StagedTokenDoesNotAskTheProvider() async throws {
        let token = e1Sentinel()
        let calls = E1CallCounter()
        let proxy = makeProxy(
            provider: { calls.bump(); return token }, leases: SpawnLeases(), log: E1LogCapture())
        let result = try await spawn(proxy, environment: ["CLAUDE_CODE_OAUTH_TOKEN": token])
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn, "the stand-in is set")
        #expect(calls.count == 0)
        await proxy.shutdown()
    }

    @Test("ES7: a host that stages a token and has no provider is proxied too, never plaintext")
    func es7StagedTokenWithoutProvider() async throws {
        let token = e1Sentinel()
        let leases = SpawnLeases()
        let proxy = makeProxy(provider: nil, leases: leases, log: E1LogCapture())
        let result = try await spawn(proxy, environment: ["CLAUDE_CODE_OAUTH_TOKEN": token])
        e1Check(!holds(result, token), "no value of the result holds the token")
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn, "the stand-in is set")
        #expect(await leases.acquisitions == 1)
        await proxy.shutdown()
    }

    // MARK: Translated models keep today's branch

    @Test("ES: a translated model gets no stand-in and no nonessential-traffic variable")
    func translatedModelKeepsItsBranch() async throws {
        let token = e1Sentinel()
        let target = TranslationTarget(
            provider: .openAI, baseURL: URL(string: "https://api.openai.com/v1")!,
            requestedSKU: "gpt-spawn-table", upstreamModelID: "gpt-spawn-table",
            backgroundModelID: "gpt-spawn-table-mini")
        let proxy = makeProxy(
            provider: { token }, leases: SpawnLeases(), log: E1LogCapture(),
            resolveTarget: { $0 == target.requestedSKU ? target : nil })
        let result = try await spawn(
            proxy, environment: ["CLAUDE_CODE_OAUTH_TOKEN": token], model: target.requestedSKU)
        e1Check(result["CLAUDE_CODE_OAUTH_TOKEN"] == nil, "the translated spawn holds no login")
        #expect(result[nonessential] == nil)
        #expect(result["ANTHROPIC_API_KEY"] == "translated-placeholder")
        #expect(result["ANTHROPIC_BASE_URL"] == baseURL)
        await proxy.shutdown()
    }

    // MARK: Every combination of the table's inputs

    private enum Outcome: Equatable, CustomStringConvertible {
        case unchanged, apiKeyLane, noRelay, unavailable, proxied
        var description: String {
            switch self {
            case .unchanged: "unchanged"
            case .apiKeyLane: "ES2"
            case .noRelay: "ES5"
            case .unavailable: "ES6"
            case .proxied: "ES7"
            }
        }
    }

    /// The table, stated again independently: the first row whose conditions hold decides.
    private static func expectedOutcome(
        v: Bool, k: Bool, l: Bool, c: Bool, s: Bool, g: Bool
    ) -> Outcome {
        if !v { return .unchanged }  // ES1
        if k { return .apiKeyLane }  // ES2: unchanged but for a staged OAuth token, which goes
        if !l { return .unchanged }  // ES3
        if !c { return .unchanged }  // ES4
        if !s { return .noRelay }  // ES5
        if !g { return .unavailable }  // ES6
        return .proxied  // ES7
    }

    @Test("ES1 to ES7: every combination of V, K, L, C, S and G lands on its row, and only ES7 gets the stand-in")
    func everyCombination() async throws {
        let token = e1Sentinel()
        let apiKey = e1Sentinel()
        for bits in 0..<64 {
            let v = bits & 1 != 0, k = bits & 2 != 0, l = bits & 4 != 0
            let c = bits & 8 != 0, s = bits & 16 != 0, g = bits & 32 != 0
            let log = E1LogCapture()
            let proxy = makeProxy(
                enabled: v, provider: { token }, leases: c ? SpawnLeases(listening: g) : nil,
                log: log)
            var staged = ["KEEP_ME": "1"]
            if k { staged["ANTHROPIC_API_KEY"] = apiKey }
            // L: a staged token. Not L: no token staged and a provider that answers nothing is
            // a different proxy, so build that one.
            let loginless = makeProxy(
                enabled: v, provider: { nil }, leases: c ? SpawnLeases(listening: g) : nil,
                log: log)
            if l { staged["CLAUDE_CODE_OAUTH_TOKEN"] = token }
            let subject = l ? proxy : loginless
            let expected = Self.expectedOutcome(v: v, k: k, l: l, c: c, s: s, g: g)
            let combination = "V\(v) K\(k) L\(l) C\(c) S\(s) G\(g)"

            let result: [String: String]?
            var thrown: String?
            do {
                result = try await spawn(subject, environment: staged, relayed: s)
            } catch let error as BackendError {
                result = nil
                if case .protocolViolation(let message) = error { thrown = message }
            }
            switch expected {
            case .unchanged:
                e1Check(result == staged, "unchanged for \(combination)")
            case .apiKeyLane:
                var withoutLogin = staged
                withoutLogin.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
                e1Check(result == withoutLogin, "ES2 drops the staged OAuth token for \(combination)")
            case .noRelay:
                e1Check(thrown == ClaudeProxiedLogin.noRelayMessage, "ES5 for \(combination)")
            case .unavailable:
                e1Check(thrown == ClaudeProxiedLogin.unavailableMessage, "ES6 for \(combination)")
            case .proxied:
                e1Check(
                    result?["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn,
                    "ES7 for \(combination)")
            }
            // The nonessential-traffic variable is `1` exactly when the stand-in is set.
            let proxied = result?["CLAUDE_CODE_OAUTH_TOKEN"] == ClaudeProxiedLogin.standIn
            e1Check(
                (result?[nonessential] == "1") == proxied && (proxied == (expected == .proxied)),
                "the variable and the stand-in go together for \(combination)")
            if !(expected == .proxied) {
                e1Check(result?[nonessential] == nil, "no variable outside ES7 for \(combination)")
            }
            // No row hands a container the token while the lever is on, a login exists, a proxy
            // exists, and the request would be refused rather than proxied: it throws.
            if v, !k, l, c, let result {
                e1Check(!holds(result, token), "never plaintext for \(combination)")
            }
            await subject.shutdown()
            await proxy.shutdown()
            await loginless.shutdown()
        }
    }
}
