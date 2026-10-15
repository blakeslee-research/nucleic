import Foundation
import Testing

@testable import NucleicCore

/// Platform plan A2, slice P8: the credential port is authoritative for the Claude env merge that
/// `SessionController.preparedContainerSpec` used to build, serves the user's stored API keys through
/// `secret(_:)`, and the translated-session placeholder key never reaches a provider.
@Suite struct CredentialPortContractTests {
    private static let spec = ContainerSpec(
        name: "credential-contract", image: "image", mounts: [], workdir: "/w", env: [:],
        idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable")

    /// Counts broker preparations so a test can prove the broker was (not) consulted.
    private final class Preparations: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private static func port(
        prepared: ClaudeCredentialBroker.Preparation = .ready(accessToken: nil),
        token: String? = "access", hostKey: String? = nil,
        openAI: String? = nil, xAI: String? = nil, grok: String? = nil,
        counter: Preparations = Preparations()
    ) -> NucleicCredentialPort {
        NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { token },
                prepareClaudeContainer: { _ in
                    counter.bump()
                    return prepared
                },
                codexPlan: { "pro" }, hostAnthropicAPIKey: { hostKey },
                openAIAPIKey: { openAI }, xaiAPIKey: { xAI }, grokAccessToken: { grok }))
    }

    // MARK: secret(_:)

    @Test func secretServesTheStoredOpenAIAndXAIKeysOnly() async {
        let port = Self.port(openAI: "sk-openai", xAI: "xai-key", grok: "grok-access")
        #expect(await port.secret(.openAIAPIKey) == "sk-openai")
        #expect(await port.secret(.xaiAPIKey) == "xai-key")
        // No other kind has a static key here, and no login or refresh material is a secret.
        for kind in [
            CredentialKind.claudeOAuth, .anthropicAPIKey, .codexAuth, .grokAuth, .grokConfig,
            .githubToken, .gitCredentialBundle, CredentialKind(rawValue: "future-kind"),
        ] {
            #expect(await port.secret(kind) == nil, "\(kind.rawValue)")
        }
    }

    @Test func blankOrMissingKeysAreNil() async {
        let blank = Self.port(openAI: "  \n", xAI: "")
        #expect(await blank.secret(.openAIAPIKey) == nil)
        #expect(await blank.secret(.xaiAPIKey) == nil)
        let none = Self.port()
        #expect(await none.secret(.openAIAPIKey) == nil)
    }

    @Test func aPortThatDoesNotOverrideSecretAnswersNil() async {
        struct Bare: HydrangeaCredentialPort {
            func freshAccessToken(_ kind: CredentialKind) async -> String? { "t" }
            func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
                -> [String: String]
            { [:] }
            func subscriptionPlan(_ kind: CredentialKind) async -> String? { nil }
        }
        let port: any HydrangeaCredentialPort = Bare()
        #expect(await port.secret(.openAIAPIKey) == nil)
    }

    @Test func theGrokSubscriptionTokenIsABearerNotASecret() async {
        let port = Self.port(grok: "grok-access")
        #expect(await port.freshAccessToken(.grokAuth) == "grok-access")
        #expect(await Self.port(grok: " ").freshAccessToken(.grokAuth) == nil)
        // Codex keeps its login in a file its CLI reads: no bearer is handed out.
        #expect(await port.freshAccessToken(.codexAuth) == nil)
    }

    // MARK: agentEnvironment merge parity with the old preparedContainerSpec

    /// What `preparedContainerSpec` produced before the port owned the merge.
    private static func legacyContainerEnvironment(
        translated: Bool, prepared: ClaudeCredentialBroker.Preparation?
    ) -> [String: String] {
        if translated { return ["ANTHROPIC_API_KEY": "nucleic-translated"] }
        guard let prepared else { return [:] }
        switch prepared {
        case .ready(let token):
            guard let token else { return [:] }
            return ["CLAUDE_CODE_OAUTH_TOKEN": token]
        case .refreshed(let token): return ["CLAUDE_CODE_OAUTH_TOKEN": token]
        case .loginRequired, .unavailable: return [:]
        }
    }

    @Test func containerEnvironmentMatchesTheLegacyMerge() async throws {
        let cases: [ClaudeCredentialBroker.Preparation] = [
            .ready(accessToken: "ready"), .ready(accessToken: nil),
            .refreshed(accessToken: "fresh"), .loginRequired("sign in"), .unavailable("no home"),
        ]
        for prepared in cases {
            let env = try await Self.port(prepared: prepared).agentEnvironment(
                for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5")
            #expect(
                env == Self.legacyContainerEnvironment(translated: false, prepared: prepared),
                "\(prepared)")
        }
    }

    @Test func aTranslatedSkuGetsOnlyThePlaceholderAndNeverConsultsTheBroker() async throws {
        let counter = Preparations()
        let port = Self.port(prepared: .ready(accessToken: "must-not-appear"), counter: counter)
        for placement in [WorkspacePlacement.host, .container(Self.spec)] {
            for model in ["gpt-6.1-sol", "grok-build"] {
                let env = try await port.agentEnvironment(
                    for: .claudeCode, placement: placement, model: model)
                #expect(env == Self.legacyContainerEnvironment(translated: true, prepared: nil))
                #expect(env == ["ANTHROPIC_API_KEY": NucleicCredentialPort.translatedAPIKeyPlaceholder])
            }
        }
        #expect(counter.value == 0)
        #expect(NucleicCredentialPort.translatedAPIKeyPlaceholder == "nucleic-translated")
    }

    @Test func theModelFreeOverloadIsTheOldBehaviour() async throws {
        let port = Self.port(prepared: .ready(accessToken: "ready"))
        let viaProtocol = try await (port as any HydrangeaCredentialPort).agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec))
        #expect(viaProtocol == ["CLAUDE_CODE_OAUTH_TOKEN": "ready"])
        // Another backend's env is still the session controller's.
        for backend in [BackendID.codex, .codexExec, .grok, .acp] {
            let env = try await port.agentEnvironment(
                for: backend, placement: .container(Self.spec), model: "gpt-6.1-sol")
            #expect(env.isEmpty, "\(backend)")
        }
    }

    /// Only an access token and the placeholder ever leave the port in an env: a refresh token, an
    /// API key or an auth file path never does.
    @Test func noEnvironmentValueCarriesALoginSecret() async throws {
        let port = Self.port(
            prepared: .refreshed(accessToken: "access-only"), openAI: "sk-openai", xAI: "xai-key",
            grok: "grok-access")
        var seen: [[String: String]] = []
        for model in ["claude-sonnet-5-5", "gpt-6.1-sol", "grok-build"] {
            for placement in [WorkspacePlacement.host, .container(Self.spec)] {
                seen.append(
                    try await port.agentEnvironment(
                        for: .claudeCode, placement: placement, model: model))
            }
        }
        let allowedKeys: Set = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"]
        for env in seen {
            #expect(Set(env.keys).isSubset(of: allowedKeys))
            for value in env.values {
                #expect(!value.contains("sk-openai") && !value.contains("xai-key"))
                #expect(!value.contains("grok-access"))
            }
        }
    }

    // MARK: Proxy relay decision

    @Test func modelProxyRelayDecisionMatchesTheLegacyExpression() {
        let backends: [BackendID] = [
            .claudeCode, .codex, .codexExec, .grok, .opencode, .hermes, .cursorAgent, .openclaw, .acp,
        ]
        for backend in backends {
            for shared in [false, true] {
                for translated in [false, true] {
                    for enabled in [false, true] {
                        let legacy = (translated || enabled) && (backend == .claudeCode || shared)
                        #expect(
                            NucleicCredentialPort.requiresModelProxyRelay(
                                backend: backend, isSharedContainer: shared,
                                translated: translated, proxyEnabled: enabled) == legacy)
                    }
                }
            }
        }
    }

    // MARK: The placeholder never reaches an upstream

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ClaudeTokenProxy.UpstreamRequest] = []
        func append(_ request: ClaudeTokenProxy.UpstreamRequest) { lock.withLock { stored.append(request) } }
        var requests: [ClaudeTokenProxy.UpstreamRequest] { lock.withLock { stored } }
    }

    private func translated(
        sku: String, port: NucleicCredentialPort, calls: Calls
    ) async throws -> ClaudeTokenProxy.UpstreamResponse {
        let target = try #require(TranslationTarget.forSKU(sku, environment: { _ in nil }))
        let sources = TranslationCredentials.Sources.port(port, environment: { _ in nil })
        let upstream = TranslatingUpstream.make(
            target: target,
            credentials: { await TranslationCredentials.resolve(provider: $0, sources: sources) },
            upstream: { _, request in
                calls.append(request)
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 500, headers: [(name: "content-type", value: "application/json")],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(Data(#"{"error":{"message":"stub"}}"#.utf8))
                        continuation.finish()
                    })
            })
        let placeholder = NucleicCredentialPort.translatedAPIKeyPlaceholder
        let body = #"{"model":"\#(sku)","max_tokens":16,"messages":[{"role":"user","content":"hi"}],"stream":false}"#
        return try await upstream(
            ClaudeTokenProxy.UpstreamRequest(
                method: "POST", path: "/v1/messages?beta=true",
                headers: [
                    (name: "x-api-key", value: placeholder),
                    (name: "Authorization", value: "Bearer \(placeholder)"),
                    (name: "anthropic-version", value: "2023-06-01"),
                    (name: "content-type", value: "application/json"),
                ], body: Data(body.utf8)))
    }

    @Test(arguments: [("gpt-6.1-sol", "sk-openai"), ("grok-build", "xai-key")])
    func thePlaceholderIsReplacedByTheProvidersKeyOnEveryOutboundRequest(
        sku: String, key: String
    ) async throws {
        let calls = Calls()
        let port = Self.port(openAI: "sk-openai", xAI: "xai-key")
        let response = try await translated(sku: sku, port: port, calls: calls)
        response.cancelBody()
        let outbound = try #require(calls.requests.first)
        let placeholder = NucleicCredentialPort.translatedAPIKeyPlaceholder
        for header in outbound.headers {
            #expect(!header.value.contains(placeholder), "\(header.name) leaked the placeholder")
        }
        #expect(!outbound.headers.contains { $0.name.lowercased() == "x-api-key" })
        let auth = outbound.headers.filter { $0.name.lowercased() == "authorization" }
        #expect(auth.count == 1 && auth.first?.value == "Bearer \(key)")
        #expect(!String(decoding: outbound.body, as: UTF8.self).contains(placeholder))
    }

    @Test(arguments: ["gpt-6.1-sol", "grok-build"])
    func withNoProviderKeyTheRequestStopsAtTheProxyAndNothingIsSent(sku: String) async throws {
        let calls = Calls()
        let response = try await translated(sku: sku, port: Self.port(), calls: calls)
        #expect(response.status == 401)
        #expect(calls.requests.isEmpty)
    }
}
