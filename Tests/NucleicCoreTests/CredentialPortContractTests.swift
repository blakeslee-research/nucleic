import Foundation
import Testing

import HydrangeaPluginClaude
@testable import NucleicCore

/// Platform plan A2, slice P8 and the P9 prerequisites: the credential port is authoritative for the
/// container credential env `SessionController.preparedContainerSpec` merges (every backend's; the
/// byte-identity proof is `AgentEnvironmentGoldenTests`), serves the user's stored API keys through
/// `secret(_:)`, the translated-session placeholder key never reaches a provider, and a container's
/// translated lanes read through the leasing host's port.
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
        codexMode: String? = nil, grokMode: String? = nil, controlAnthropic: String? = nil,
        ambient: [String: String] = [:],
        counter: Preparations = Preparations(),
        // The contracts below are the port's behaviour before E1, which is what it still does
        // with the predicate false (the lever off): they run with it false, whatever platform
        // runs them. The proxied behaviour is `CredentialPortE1Tests`.
        loginProxied: Bool = false
    ) -> NucleicCredentialPort {
        NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { token },
                prepareClaudeContainer: { _ in
                    counter.bump()
                    return prepared
                },
                codexPlan: { "pro" }, hostAnthropicAPIKey: { hostKey },
                openAIAPIKey: { openAI }, xaiAPIKey: { xAI }, grokAccessToken: { grok },
                codexModeAPIKey: { codexMode }, grokModeAPIKey: { grokMode },
                controlAnthropicAPIKey: { controlAnthropic },
                ambientEnvironment: { ambient[$0] },
                claudeContainerLoginProxied: { loginProxied }))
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
        // With no configured or forwarded key, another backend's container env is empty, and a
        // host run of it gets nothing whatever is configured (it inherits the app's environment).
        let configured = Self.port(
            prepared: .ready(accessToken: "ready"), codexMode: "sk-codex", grokMode: "xai-mode",
            controlAnthropic: "sk-ant", ambient: ["CURSOR_API_KEY": "cursor"])
        for backend in [BackendID.codex, .codexExec, .grok, .acp] {
            let env = try await port.agentEnvironment(
                for: backend, placement: .container(Self.spec), model: "gpt-6.1-sol")
            #expect(env.isEmpty, "\(backend)")
            let host = try await configured.agentEnvironment(
                for: backend, placement: .host, model: nil, sharedContainer: true)
            #expect(host.isEmpty, "\(backend)")
        }
    }

    // MARK: The container credential env (every backend)

    @Test func everyContainerCarriesTheConfiguredAndForwardedKeys() async throws {
        let port = Self.port(
            prepared: .ready(accessToken: "ready"), codexMode: "sk-codex", grokMode: "xai-mode",
            controlAnthropic: "sk-ant",
            ambient: [
                "XAI_API_KEY": "ambient-xai", "OPENCODE_API_KEY": "opencode",
                "CURSOR_API_KEY": "  ", "OPENAI_API_KEY": "ambient-openai",
                "ANTHROPIC_API_KEY": "ambient-anthropic", "HERMES_API_KEY": "hermes",
                "GEMINI_API_KEY": "gemini",
            ])
        let expected: [String: String] = [
            // Grok's mode key overrides the forwarded ambient one, and sets the per-model variable.
            "XAI_API_KEY": "xai-mode", "GROK_CODE_XAI_API_KEY": "xai-mode",
            "OPENAI_API_KEY": "sk-codex", "CODEX_API_KEY": "sk-codex",
            // Forwarded only when set and not blank; an ambient OpenAI/Anthropic key never is.
            "OPENCODE_API_KEY": "opencode", "HERMES_API_KEY": "hermes", "GEMINI_API_KEY": "gemini",
        ]
        #expect(port.containerCredentialEnvironment(sharedContainer: false) == expected)
        var shared = expected
        shared["ANTHROPIC_API_KEY"] = "sk-ant"
        #expect(port.containerCredentialEnvironment(sharedContainer: true) == shared)
        for backend in [BackendID.codex, .codexExec, .grok, .opencode] {
            #expect(
                try await port.agentEnvironment(
                    for: backend, placement: .container(Self.spec), model: nil,
                    sharedContainer: true) == shared, "\(backend)")
        }
    }

    @Test func aConfiguredControlAnthropicKeyReachesTheBrokerAndOutranksTheSubscription() async throws {
        // The real broker answers `.ready(nil)` when the spec it is handed carries a configured key.
        let seen = SeenSpecs()
        let port = NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { "access" },
                prepareClaudeContainer: { spec in
                    seen.append(spec.env)
                    let key = spec.env["ANTHROPIC_API_KEY"] ?? ""
                    return key.isEmpty ? .refreshed(accessToken: "oauth") : .ready(accessToken: nil)
                },
                codexModeAPIKey: { nil }, grokModeAPIKey: { nil },
                controlAnthropicAPIKey: { "sk-ant" }, ambientEnvironment: { _ in nil },
                claudeContainerLoginProxied: { false }))
        let shared = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: true)
        #expect(shared == ["ANTHROPIC_API_KEY": "sk-ant"])
        let perSession = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: false)
        #expect(perSession == ["CLAUDE_CODE_OAUTH_TOKEN": "oauth"])
        #expect(seen.envs.map { $0["ANTHROPIC_API_KEY"] } == ["sk-ant", nil])
        // A translated SKU still ends on the placeholder, over the configured key.
        let translated = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "gpt-6.1-sol",
            sharedContainer: true)
        #expect(translated == ["ANTHROPIC_API_KEY": NucleicCredentialPort.translatedAPIKeyPlaceholder])
        #expect(seen.envs.count == 2)
    }

    private final class SeenSpecs: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[String: String]] = []
        func append(_ env: [String: String]) { lock.withLock { stored.append(env) } }
        var envs: [[String: String]] { lock.withLock { stored } }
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
            .antigravity,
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

    // MARK: The proxy's log seam

    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append("\(level.rawValue): \(message)") }
        }
    }

    private struct Unreachable: Error, CustomStringConvertible {
        // A real `URLError` carries the failing URL, query included: the description does too.
        var description: String { "upstream unreachable https://upstream.invalid/v1/messages?key=sentinel" }
    }

    @Test func theTokenProxyLogsThroughTheInjectedSink() async throws {
        let log = LogRecorder()
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" }, upstream: { _ in throw Unreachable() }, log: log)
        let port = try await proxy.start()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        await proxy.stop()
        #expect((response as? HTTPURLResponse)?.statusCode == 502)
        // The app's "claudeauth" category still gets the line, now ending with the error's type,
        // domain and code only: no token, no URL, no query.
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.hasPrefix("error: Claude token proxy upstream failed:") == true)
        let joined = log.lines.joined()
        #expect(!joined.contains("fresh"))
        #expect(!joined.contains("://"))
        #expect(!joined.contains("upstream.invalid"))
        #expect(!joined.contains("?"))
        #expect(!joined.contains("sentinel"))
    }

    @Test func theAppsProxiesLogToTheClaudeAuthCategory() {
        // The host overloads pass `NucleicLogSink.claudeAuth`; it accepts every level.
        let sink: any HydrangeaLogSink = NucleicLogSink.claudeAuth
        for level in HydrangeaLogLevel.allCases { sink.log(level, "credential-port contract probe") }
        _ = ClaudeTokenProxy(tokenProvider: { nil })
    }

    // MARK: The container proxy reads through the leasing host's port

    /// A host port with no provider credentials that records every read.
    private final class CountingPort: HydrangeaCredentialPort, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var reads: [String] { lock.withLock { stored } }
        func freshAccessToken(_ kind: CredentialKind) async -> String? {
            lock.withLock { stored.append("token:\(kind.rawValue)") }
            return nil
        }
        func secret(_ kind: CredentialKind) async -> String? {
            lock.withLock { stored.append("secret:\(kind.rawValue)") }
            return nil
        }
        func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
            -> [String: String]
        { [:] }
        func subscriptionPlan(_ kind: CredentialKind) async -> String? { nil }
    }

    #if canImport(Network)
    @Test func theContainerProxysTranslatedLaneReadsTheLeasingHostsCredentials() async throws {
        let path = "/tmp/nuc-credport-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let registry = ApprovalServerRegistry()
        let host = CountingPort()
        let xAI = try #require(TranslationTarget.forSKU("grok-build", environment: { _ in nil }))
        #expect(
            await registry.acquireTokenProxy(
                for: "credential-port", socketPath: path, target: xAI, credentialPort: host,
                tokenProvider: { "anthropic-oauth" }))
        let body = #"{"model":"grok-build","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}"#
        let status = try await Self.unixPost(socketPath: path, route: "/v1/messages", body: body)
        await registry.releaseTokenProxy(for: "credential-port", target: xAI)
        // No provider key anywhere: the lane stops at the proxy, having asked the host's port.
        #expect(status == 401)
        #expect(host.reads.contains("token:\(CredentialKind.grokAuth.rawValue)"))
        #expect(host.reads.contains("secret:\(CredentialKind.xaiAPIKey.rawValue)"))
    }

    /// One HTTP/1.1 POST over an `AF_UNIX` socket with `Connection: close`; returns the status.
    private static func unixPost(socketPath: String, route: String, body: String) async throws -> Int {
        var payload = "POST \(route) HTTP/1.1\r\nHost: proxy\r\nContent-Type: application/json\r\n"
        payload += "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        let request = Data(payload.utf8)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { return continuation.resume(throwing: POSIXError(.EIO)) }
                defer { close(fd) }
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(socketPath.utf8)
                let capacity = MemoryLayout.size(ofValue: addr.sun_path)
                withUnsafeMutablePointer(to: &addr.sun_path) { raw in
                    raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                        for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                        dst[pathBytes.count] = 0
                    }
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0 else {
                    return continuation.resume(
                        throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                }
                request.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let n = write(fd, base + offset, raw.count - offset)
                        if n > 0 { offset += n } else { break }
                    }
                }
                var received = Data()
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                while true {
                    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 1 << 16) }
                    if n > 0 { received.append(contentsOf: buffer[0..<n]) } else { break }
                }
                let statusLine = String(decoding: received.prefix(64), as: UTF8.self)
                    .components(separatedBy: "\r\n").first ?? ""
                let status = statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) }
                continuation.resume(returning: status ?? -1)
            }
        }
    }
    #endif
}

// MARK: - Companion item E1: other providers' keys stay out of a per-session Claude container

/// The decided rule (it replaces E1-D17), over both states of the predicate
/// `claudeContainerLoginProxied` (an input of the port's sources): while it is true a Claude
/// container's environment carries no Claude subscription credential at all, shared or
/// per-session, and a per-session Claude container carries no other provider's key (E1-Q2 (a)); a
/// shared container and every other backend's container carry the keys as before. While it is false
/// (the lever off, or a host with no container proxy) the port stages exactly what it did before
/// E1. `credentialVariableNames` is exactly what the Windows create call and the monitor and probe
/// execs strip. Every credential is a sentinel built at run time and no assertion prints one.
@Suite struct CredentialPortE1Tests {
    private static let spec = ContainerSpec(
        name: "credential-e1", image: "image", mounts: [], workdir: "/w", env: [:],
        idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable")

    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    private static func port(
        token: String?, codexMode: String? = nil, grokMode: String? = nil,
        controlAnthropic: String? = nil, ambient: [String: String] = [:],
        loginProxied: Bool = true
    ) -> NucleicCredentialPort {
        NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { token },
                prepareClaudeContainer: { _ in
                    token.map { ClaudeCredentialBroker.Preparation.ready(accessToken: $0) }
                        ?? .unavailable("no token")
                },
                codexPlan: { nil }, hostAnthropicAPIKey: { nil },
                openAIAPIKey: { nil }, xaiAPIKey: { nil }, grokAccessToken: { nil },
                codexModeAPIKey: { codexMode }, grokModeAPIKey: { grokMode },
                controlAnthropicAPIKey: { controlAnthropic },
                ambientEnvironment: { ambient[$0] },
                claudeContainerLoginProxied: { loginProxied }))
    }

    /// A port with every key source configured, each a distinct sentinel.
    private struct Configured {
        let token = CredentialPortE1Tests.sentinel("token")
        let codex = CredentialPortE1Tests.sentinel("codex")
        let grok = CredentialPortE1Tests.sentinel("grok")
        let controlAnthropic = CredentialPortE1Tests.sentinel("anthropic")
        let ambient: [String: String] = [
            "XAI_API_KEY": CredentialPortE1Tests.sentinel("ambient-xai"),
            "GROK_CODE_XAI_API_KEY": CredentialPortE1Tests.sentinel("ambient-grok"),
            "OPENCODE_API_KEY": CredentialPortE1Tests.sentinel("opencode"),
            "CURSOR_API_KEY": CredentialPortE1Tests.sentinel("cursor"),
            "HERMES_API_KEY": CredentialPortE1Tests.sentinel("hermes"),
            "NOUS_API_KEY": CredentialPortE1Tests.sentinel("nous"),
            "GEMINI_API_KEY": CredentialPortE1Tests.sentinel("gemini"),
        ]
        func port(loginProxied: Bool = true) -> NucleicCredentialPort {
            CredentialPortE1Tests.port(
                token: token, codexMode: codex, grokMode: grok, controlAnthropic: controlAnthropic,
                ambient: ambient, loginProxied: loginProxied)
        }
        /// Whether `env` holds `value` under any name (a `Bool`, so no failure message prints it).
        static func holds(_ env: [String: String], _ value: String) -> Bool {
            env.values.contains(value)
        }
    }

    @Test("Proxied: a per-session Claude container carries no Claude subscription credential and no other provider's key: its environment is empty")
    func aProxiedPerSessionClaudeContainerCarriesNothing() async throws {
        let configured = Configured()
        let env = try await configured.port().agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: false)

        #expect(env.isEmpty)
        #expect(!Configured.holds(env, configured.token))
        for name in NucleicCredentialPort.claudeSubscriptionVariableNames {
            #expect(env[name] == nil)
        }
    }

    @Test("Proxied: a shared control container's Claude session gets no subscription credential either, and keeps the keys it always had")
    func aProxiedSharedClaudeContainerCarriesNoSubscriptionCredential() async throws {
        let configured = Configured()
        let env = try await configured.port().agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: true)

        #expect(!Configured.holds(env, configured.token))
        for name in NucleicCredentialPort.claudeSubscriptionVariableNames {
            #expect(env[name] == nil)
        }
        // Control's Anthropic key is a configured key (it outranks the subscription), not a
        // subscription credential: the shared container keeps it with the rest.
        let expected = configured.port().containerCredentialEnvironment(sharedContainer: true)
        #expect(env == expected)
    }

    @Test("Lever off: the port stages the real token, and a per-session Claude container carries the other providers' keys too, exactly as before E1")
    func anUnproxiedClaudeContainerIsAsBeforeE1() async throws {
        let configured = Configured()
        let env = try await configured.port(loginProxied: false).agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: false)

        var expected = configured.port(loginProxied: false)
            .containerCredentialEnvironment(sharedContainer: false)
        expected["CLAUDE_CODE_OAUTH_TOKEN"] = configured.token
        #expect(env == expected)
        let stagesTheRealToken = env["CLAUDE_CODE_OAUTH_TOKEN"] == configured.token
        #expect(stagesTheRealToken)
        #expect(Configured.holds(env, configured.codex))

        let shared = try await configured.port(loginProxied: false).agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: true)
        var expectedShared = configured.port(loginProxied: false)
            .containerCredentialEnvironment(sharedContainer: true)
        expectedShared["CLAUDE_CODE_OAUTH_TOKEN"] = configured.token
        #expect(shared == expectedShared)
    }

    @Test("The predicate is read per call: the same port answers each state as it stands")
    func thePredicateIsReadPerCall() async throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var stored = true
            var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
        }
        let flag = Flag()
        let token = Self.sentinel("token")
        let port = NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { token },
                prepareClaudeContainer: { _ in .ready(accessToken: token) },
                codexPlan: { nil }, hostAnthropicAPIKey: { nil },
                codexModeAPIKey: { nil }, grokModeAPIKey: { nil },
                controlAnthropicAPIKey: { nil }, ambientEnvironment: { _ in nil },
                claudeContainerLoginProxied: { flag.value }))
        let proxied = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: nil, sharedContainer: false)
        flag.value = false
        let off = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: nil, sharedContainer: false)
        #expect(proxied.isEmpty)
        #expect(off["CLAUDE_CODE_OAUTH_TOKEN"] == token)
    }

    @Test("A translated per-session Claude container still gets only the placeholder key, in both states",
          arguments: [true, false])
    func aTranslatedPerSessionClaudeContainerIsUnchanged(loginProxied: Bool) async throws {
        let env = try await Configured().port(loginProxied: loginProxied).agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "gpt-6.1-sol",
            sharedContainer: false)
        // The placeholder is public, not a credential; with the lever off the other providers' keys
        // also still ride along (before E1 they did).
        #expect(env["ANTHROPIC_API_KEY"] == NucleicCredentialPort.translatedAPIKeyPlaceholder)
        if loginProxied {
            #expect(env == ["ANTHROPIC_API_KEY": NucleicCredentialPort.translatedAPIKeyPlaceholder])
        }
    }

    @Test("A shared control container gets the configured and forwarded keys and Control's Anthropic key, as before")
    func aSharedContainerKeepsTheKeys() async throws {
        let configured = Configured()
        let env = try await configured.port().agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "gpt-6.1-sol",
            sharedContainer: true)
        // A translated SKU in the shared container still ends on the placeholder over the key (the
        // existing contract); the keys themselves are what `containerCredentialEnvironment` holds.
        #expect(env["ANTHROPIC_API_KEY"] == NucleicCredentialPort.translatedAPIKeyPlaceholder)

        let base = configured.port().containerCredentialEnvironment(sharedContainer: true)
        let keysArePresent = base["OPENAI_API_KEY"] == configured.codex
            && base["CODEX_API_KEY"] == configured.codex
            && base["XAI_API_KEY"] == configured.grok
            && base["GROK_CODE_XAI_API_KEY"] == configured.grok
            && base["ANTHROPIC_API_KEY"] == configured.controlAnthropic
            && base["OPENCODE_API_KEY"] == configured.ambient["OPENCODE_API_KEY"]
        #expect(keysArePresent)

        // And a genuine Claude session in the shared container is given them too, plus nothing of
        // the token (a configured Control key outranks the subscription in the real broker; this
        // stub broker answers a token, which proves only that the base is not emptied).
        let genuine = try await configured.port().agentEnvironment(
            for: .claudeCode, placement: .container(Self.spec), model: "claude-sonnet-5-5",
            sharedContainer: true)
        let sharedKeepsBase = genuine["OPENAI_API_KEY"] == configured.codex
            && genuine["OPENCODE_API_KEY"] == configured.ambient["OPENCODE_API_KEY"]
        #expect(sharedKeepsBase)
    }

    @Test("E1-Q2 (a): Codex, Grok and the other backends' per-session containers get the keys as before",
          arguments: [BackendID.codex, .codexExec, .grok, .opencode])
    func otherBackendsKeepTheKeys(backend: BackendID) async throws {
        let configured = Configured()
        let expected = configured.port().containerCredentialEnvironment(sharedContainer: false)
        let env = try await configured.port().agentEnvironment(
            for: backend, placement: .container(Self.spec), model: nil, sharedContainer: false)
        #expect(env == expected)
        #expect(!env.isEmpty)
    }

    @Test("E1-D16: every variable the port can put in a container is in credentialVariableNames, and the ambient keys are too")
    func credentialVariableNamesCoverEverythingThePortProduces() async throws {
        let configured = Configured()
        var produced = Set<String>()
        for loginProxied in [true, false] {
            let port = configured.port(loginProxied: loginProxied)
            for backend in [BackendID.claudeCode, .codex, .codexExec, .grok, .opencode] {
                for shared in [false, true] {
                    for model in ["claude-sonnet-5-5", "gpt-6.1-sol", "grok-build"] {
                        let env = try await port.agentEnvironment(
                            for: backend, placement: .container(Self.spec), model: model,
                            sharedContainer: shared)
                        produced.formUnion(env.keys)
                    }
                }
            }
        }
        #expect(!produced.isEmpty)
        #expect(produced.isSubset(of: NucleicCredentialPort.credentialVariableNames))
        #expect(Set(NucleicCredentialPort.forwardedAmbientKeys)
            .isSubset(of: NucleicCredentialPort.credentialVariableNames))
        #expect(NucleicCredentialPort.credentialVariableNames == Set(NucleicCredentialPort.forwardedAmbientKeys).union([
            "OPENAI_API_KEY", "CODEX_API_KEY", "XAI_API_KEY", "GROK_CODE_XAI_API_KEY",
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
        ]))
    }

    @Test("E1-D16: withoutCredentialVariables removes exactly credentialVariableNames and keeps the control bridge's variables, GH_TOKEN and the rest")
    func withoutCredentialVariablesRemovesExactlyTheSet() {
        var env: [String: String] = [:]
        for name in NucleicCredentialPort.credentialVariableNames { env[name] = Self.sentinel("c") }
        let kept: [String: String] = [
            "NUCLEIC_CONTROL_HOST": "10.0.0.1", "NUCLEIC_CONTROL_PORT": "7000",
            "HYDRANGEAOS_BRIDGE": "1", "GH_TOKEN": "kept-until-e3", "PATH": "/usr/bin",
            "CLAUDE_CONFIG_DIR": "/home/claude", "OPENAI_API_KEY_FILE": "/not/a/credential",
        ]
        env.merge(kept) { _, new in new }

        let stripped = NucleicCredentialPort.withoutCredentialVariables(env)

        #expect(stripped == kept)
        #expect(Set(env.keys).subtracting(stripped.keys) == NucleicCredentialPort.credentialVariableNames)
        #expect(NucleicCredentialPort.withoutCredentialVariables([:]).isEmpty)
        // GH_TOKEN and the Managed Git variables are not credential variables of this set (E3).
        #expect(!NucleicCredentialPort.credentialVariableNames.contains("GH_TOKEN"))
    }
}
