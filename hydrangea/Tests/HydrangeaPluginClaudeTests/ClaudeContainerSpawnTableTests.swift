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

@Suite(.serialized)
struct ClaudeContainerSpawnTableTests {
    init() { ClaudeModelProxy.onceNotices.reset() }

    // MARK: ES1

    // MARK: ES2

    // MARK: ES3

    // MARK: ES4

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

    // MARK: Translated models keep today's branch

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
