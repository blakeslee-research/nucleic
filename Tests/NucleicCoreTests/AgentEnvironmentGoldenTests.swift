import Foundation
import Testing

import HydrangeaPluginClaude
@testable import NucleicCore

/// Platform plan A2, P9 prerequisite: `SessionController.preparedContainerSpec` asks the credential
/// port for every backend's container credential env instead of writing the Codex, Grok, Control
/// and ambient keys itself. This pins the env an agent receives, for Claude, Codex and Grok, in a
/// container (per-session and shared) and on the host, over BOTH states of the predicate
/// `claudeContainerLoginProxied` (an input of the port's sources):
///
/// - **Predicate false** (the lever off, or a host with no container proxy): every row is
///   byte-identical to the code before the port existed. This is the rollback guarantee.
/// - **Predicate true** (companion item E1, the decided rule): a Claude container's environment has
///   no Claude subscription credential (`CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_AUTH_TOKEN`), shared
///   or per-session, and a per-session Claude container has no other provider's key either; every
///   other backend's row, the shared container's keys and the translated-session placeholder are
///   unchanged.
///
/// The oracle is a transcription of the pre-move code: `containerSpec`'s credential lines, then
/// `preparedContainerSpec`'s Claude-only port merge, with the proxied rule applied on top for the
/// true state. Both sides start from the same non-credential spec env, and the broker stub behaves
/// like the real one (a configured `ANTHROPIC_API_KEY` on the spec it is handed answers
/// `.ready(nil)`), so the env the broker sees is compared too.
@Suite struct AgentEnvironmentGoldenTests {
    /// The non-credential env `containerSpec` writes (unchanged by the move).
    private static let structuralEnv: [String: String] = [
        "CLAUDE_CONFIG_DIR": "/sessions/s1/claude-home", "HOME": "/sessions/s1/claude-home",
        "PATH": "/usr/local/bin:/usr/bin:/bin",
    ]

    private static func spec(env: [String: String]) -> ContainerSpec {
        ContainerSpec(
            name: "golden", image: "image", mounts: [], workdir: "/w", env: env,
            idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable")
    }

    private struct Inputs: CustomStringConvertible {
        var backend: BackendID
        var shared: Bool
        var model: String?
        var ambient: [String: String]
        var codexMode: String?
        var grokMode: String?
        var controlAnthropic: String?
        var preparation: ClaudeCredentialBroker.Preparation

        var description: String {
            "\(backend.rawValue) shared=\(shared) model=\(model ?? "nil") ambient=\(ambient.keys.sorted()) "
                + "codex=\(codexMode ?? "nil") grok=\(grokMode ?? "nil") "
                + "control=\(controlAnthropic ?? "nil") prep=\(preparation)"
        }
    }

    /// Records the env of every spec the broker stub is handed.
    private final class BrokerLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[String: String]] = []
        func append(_ env: [String: String]) { lock.withLock { stored.append(env) } }
        var envs: [[String: String]] { lock.withLock { stored } }
    }

    /// The real broker's precedence over a canned login outcome.
    private static func broker(
        _ preparation: ClaudeCredentialBroker.Preparation, log: BrokerLog
    ) -> @Sendable (ContainerSpec) async -> ClaudeCredentialBroker.Preparation {
        { spec in
            log.append(spec.env)
            guard spec.env["CLAUDE_CONFIG_DIR"]?.isEmpty == false else {
                return .unavailable("Claude container has no credential directory")
            }
            if let key = spec.env["ANTHROPIC_API_KEY"],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return .ready(accessToken: nil)
            }
            return preparation
        }
    }

    /// The variables that carry the Claude subscription login.
    private static let subscriptionVariables = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN"]

    // MARK: The pre-move code, transcribed

    /// `containerSpec`'s credential lines followed by `preparedContainerSpec`'s merge, as they were
    /// (`proxied` false), or with the decided rule applied on top (`proxied` true): a per-session
    /// Claude container gets no provider key, and no Claude container gets a subscription credential.
    private static func legacyContainerEnvironment(
        _ inputs: Inputs, log: BrokerLog, proxied: Bool = false
    ) async -> [String: String] {
        var env = structuralEnv
        let keysApply = !(proxied && inputs.backend == .claudeCode && !inputs.shared)
        if keysApply {
            for key in [
                "XAI_API_KEY", "GROK_CODE_XAI_API_KEY",
                "OPENCODE_API_KEY", "CURSOR_API_KEY", "HERMES_API_KEY", "NOUS_API_KEY",
            ] {
                if let value = inputs.ambient[key], !SessionController.isBlankAPIKey(value) {
                    env[key] = value
                }
            }
            if let codexAPIKey = inputs.codexMode {
                env["OPENAI_API_KEY"] = codexAPIKey
                env["CODEX_API_KEY"] = codexAPIKey
            }
            if let xaiAPIKey = inputs.grokMode {
                env["XAI_API_KEY"] = xaiAPIKey
                env["GROK_CODE_XAI_API_KEY"] = xaiAPIKey
            }
            if inputs.shared, let apiKey = inputs.controlAnthropic {
                env["ANTHROPIC_API_KEY"] = apiKey
            }
        }
        let spec = spec(env: env)
        guard inputs.backend == .claudeCode else { return spec.env }
        // The P8 Claude merge (itself pinned against the original in CredentialPortContractTests).
        var claude: [String: String] = [:]
        if TranslationTarget.forSKU(inputs.model) != nil {
            claude = ["ANTHROPIC_API_KEY": NucleicCredentialPort.translatedAPIKeyPlaceholder]
        } else {
            switch await broker(inputs.preparation, log: log)(spec) {
            case .ready(let token):
                if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    claude = ["CLAUDE_CODE_OAUTH_TOKEN": token]
                }
            case .refreshed(let token): claude = ["CLAUDE_CODE_OAUTH_TOKEN": token]
            case .loginRequired, .unavailable: break
            }
        }
        if proxied {
            for name in subscriptionVariables { claude.removeValue(forKey: name) }
        }
        guard !claude.isEmpty else { return spec.env }
        return spec.mergingEnvironment(claude).env
    }

    /// Today's path: the structural spec, then the port's env merged by `preparedContainerSpec`.
    private static func portContainerEnvironment(
        _ inputs: Inputs, log: BrokerLog, proxied: Bool = false
    ) async throws -> [String: String] {
        let spec = spec(env: structuralEnv)
        let environment = try await port(inputs, log: log, proxied: proxied).agentEnvironment(
            for: inputs.backend, placement: .container(spec), model: inputs.model,
            sharedContainer: inputs.shared)
        guard !environment.isEmpty else { return spec.env }
        return spec.mergingEnvironment(environment).env
    }

    private static func port(
        _ inputs: Inputs, log: BrokerLog, hostKey: String? = nil, proxied: Bool = false
    ) -> NucleicCredentialPort {
        let ambient = inputs.ambient
        let codexMode = inputs.codexMode
        let grokMode = inputs.grokMode
        let control = inputs.controlAnthropic
        return NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { "host-access" },
                prepareClaudeContainer: broker(inputs.preparation, log: log),
                codexPlan: { nil }, hostAnthropicAPIKey: { hostKey },
                openAIAPIKey: { "stored-openai-never-in-env" },
                xaiAPIKey: { "stored-xai-never-in-env" }, grokAccessToken: { "grok-access" },
                codexModeAPIKey: { codexMode }, grokModeAPIKey: { grokMode },
                controlAnthropicAPIKey: { control }, ambientEnvironment: { ambient[$0] },
                claudeContainerLoginProxied: { proxied }))
    }

    // MARK: The matrix

    private static let backends: [BackendID] = [.claudeCode, .codex, .grok]
    private static let models: [String?] = ["claude-sonnet-5-5", "gpt-6.1-sol", "grok-build", nil]
    private static let ambients: [[String: String]] = [
        [:],
        ["XAI_API_KEY": "ambient-xai", "GROK_CODE_XAI_API_KEY": "ambient-grok-code"],
        [
            "XAI_API_KEY": " ", "CURSOR_API_KEY": "cursor", "NOUS_API_KEY": "nous",
            "OPENCODE_API_KEY": "", "HERMES_API_KEY": "\thermes\n",
            // Never forwarded: Claude and Codex rank an API key above the mediated login.
            "OPENAI_API_KEY": "ambient-openai", "ANTHROPIC_API_KEY": "ambient-anthropic",
            "CODEX_API_KEY": "ambient-codex",
        ],
    ]
    private static let preparations: [ClaudeCredentialBroker.Preparation] = [
        .ready(accessToken: "ready-token"), .ready(accessToken: nil), .ready(accessToken: "  "),
        .refreshed(accessToken: "refreshed-token"), .loginRequired("sign in"),
        .unavailable("no broker"),
    ]

    private static func matrix() -> [Inputs] {
        var all: [Inputs] = []
        for backend in backends {
            for shared in [false, true] {
                for model in models {
                    for ambient in ambients {
                        for codexMode in [nil, "sk-codex-mode"] as [String?] {
                            for grokMode in [nil, "xai-mode"] as [String?] {
                                for control in [nil, "sk-ant-control"] as [String?] {
                                    for preparation in preparations {
                                        all.append(
                                            Inputs(
                                                backend: backend, shared: shared, model: model,
                                                ambient: ambient, codexMode: codexMode,
                                                grokMode: grokMode, controlAnthropic: control,
                                                preparation: preparation))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return all
    }

    /// With the predicate false, every row is byte-identical to the code before the port existed
    /// (the rollback guarantee), and the broker is consulted exactly as often over exactly the same
    /// spec env.
    @Test func predicateFalseIsByteIdenticalToTheLegacyCodeAcrossTheMatrix() async throws {
        let cases = Self.matrix()
        let expectedCount: Int = 3 * 2 * 4 * 3 * 2 * 2 * 2 * 6
        #expect(cases.count == expectedCount)
        var checked = 0
        for inputs in cases {
            let legacyLog = BrokerLog()
            let portLog = BrokerLog()
            let legacy = await Self.legacyContainerEnvironment(inputs, log: legacyLog)
            let current = try await Self.portContainerEnvironment(inputs, log: portLog, proxied: false)
            #expect(current == legacy, "\(inputs)")
            #expect(portLog.envs == legacyLog.envs, "\(inputs)")
            checked += 1
        }
        #expect(checked == cases.count)
    }

    /// With the predicate true, a Claude container's environment has no Claude subscription
    /// credential, and a per-session one no other provider's key; every other backend's row is the
    /// unchanged legacy row. The oracle is the legacy code with that rule applied on top, and the
    /// broker is still consulted (it refreshes, reports a needed sign-in and clears a login file).
    @Test func predicateTrueRemovesTheSubscriptionCredentialAndKeepsEveryOtherRowAcrossTheMatrix()
        async throws
    {
        let cases = Self.matrix()
        var checked = 0
        for inputs in cases {
            let oracleLog = BrokerLog()
            let portLog = BrokerLog()
            let oracle = await Self.legacyContainerEnvironment(inputs, log: oracleLog, proxied: true)
            let current = try await Self.portContainerEnvironment(inputs, log: portLog, proxied: true)
            #expect(current == oracle, "\(inputs)")
            #expect(portLog.envs == oracleLog.envs, "\(inputs)")

            if inputs.backend == .claudeCode {
                for name in Self.subscriptionVariables { #expect(current[name] == nil, "\(inputs)") }
                if !inputs.shared {
                    // No other provider's key: only the structural env, and the translated
                    // placeholder (a public stand-in) when the session is translated.
                    var expected = Self.structuralEnv
                    if TranslationTarget.forSKU(inputs.model) != nil {
                        expected["ANTHROPIC_API_KEY"] = NucleicCredentialPort.translatedAPIKeyPlaceholder
                    }
                    #expect(current == expected, "\(inputs)")
                }
            } else {
                // Every other backend: the unchanged legacy row.
                let legacy = await Self.legacyContainerEnvironment(inputs, log: BrokerLog())
                #expect(current == legacy, "\(inputs)")
            }
            checked += 1
        }
        #expect(checked == cases.count)
    }

    /// A host run has no container spec: the controller merges nothing, Codex and Grok inherit the
    /// app's environment, and Claude's port answer is the host launch's mediated-token rule. The
    /// predicate concerns containers only, so both states answer the same.
    @Test(arguments: [false, true])
    func hostEnvironmentIsUnchanged(proxied: Bool) async throws {
        for inputs in Self.matrix() where inputs.shared == false {
            for hostKey in [nil, "", "sk-host"] as [String?] {
                let log = BrokerLog()
                let env = try await Self.port(
                    inputs, log: log, hostKey: hostKey, proxied: proxied
                ).agentEnvironment(
                    for: inputs.backend, placement: .host, model: inputs.model,
                    sharedContainer: inputs.shared)
                let expected: [String: String]
                if inputs.backend != .claudeCode {
                    expected = [:]
                } else if TranslationTarget.forSKU(inputs.model) != nil {
                    expected = ["ANTHROPIC_API_KEY": NucleicCredentialPort.translatedAPIKeyPlaceholder]
                } else if hostKey?.isEmpty == false {
                    expected = [:]
                } else {
                    expected = ["CLAUDE_CODE_OAUTH_TOKEN": "host-access"]
                }
                #expect(env == expected, "\(inputs) hostKey=\(hostKey ?? "nil")")
                #expect(log.envs.isEmpty, "a host run never prepares a container")
            }
        }
    }

    // MARK: Literal goldens (independent of the transcription)

    @Test(arguments: [false, true])
    func literalGoldens(proxied: Bool) async throws {
        let ambient = [
            "XAI_API_KEY": "ambient-xai", "CURSOR_API_KEY": "cursor",
            "OPENAI_API_KEY": "ambient-openai",
        ]
        func env(_ backend: BackendID, shared: Bool, model: String?, codex: String?, grok: String?)
            async throws -> [String: String]
        {
            try await Self.portContainerEnvironment(
                Inputs(
                    backend: backend, shared: shared, model: model, ambient: ambient,
                    codexMode: codex, grokMode: grok, controlAnthropic: "sk-ant-control",
                    preparation: .refreshed(accessToken: "refreshed-token")),
                log: BrokerLog(), proxied: proxied)
        }
        var base = Self.structuralEnv
        base["XAI_API_KEY"] = "ambient-xai"
        base["CURSOR_API_KEY"] = "cursor"

        // Codex in its API-key mode, per-session container: unchanged in both states.
        var codex = base
        codex["OPENAI_API_KEY"] = "sk-codex-mode"
        codex["CODEX_API_KEY"] = "sk-codex-mode"
        #expect(
            try await env(.codex, shared: false, model: "gpt-6.1-sol", codex: "sk-codex-mode", grok: nil)
                == codex)

        // Grok in its API-key mode, shared container: the mode key beats the ambient one, and the
        // shared box carries Control's Anthropic key. Unchanged in both states.
        var grok = base
        grok["XAI_API_KEY"] = "xai-mode"
        grok["GROK_CODE_XAI_API_KEY"] = "xai-mode"
        grok["ANTHROPIC_API_KEY"] = "sk-ant-control"
        #expect(try await env(.grok, shared: true, model: "grok-build", codex: nil, grok: "xai-mode") == grok)

        // Claude per-session on the subscription. Predicate false: the token and the forwarded keys,
        // as before. Predicate true: neither the token nor any provider key.
        var claude = base
        claude["CLAUDE_CODE_OAUTH_TOKEN"] = "refreshed-token"
        let claudePerSession = try await env(
            .claudeCode, shared: false, model: "claude-sonnet-5-5", codex: nil, grok: nil)
        #expect(claudePerSession == (proxied ? Self.structuralEnv : claude))

        // Claude shared, where Control's key outranks the subscription (no token in either state).
        var claudeShared = base
        claudeShared["ANTHROPIC_API_KEY"] = "sk-ant-control"
        #expect(try await env(.claudeCode, shared: true, model: "claude-sonnet-5-5", codex: nil, grok: nil) == claudeShared)

        // The same on a shared container with no Control key: the token is staged only unproxied.
        let subscriptionShared = try await Self.portContainerEnvironment(
            Inputs(
                backend: .claudeCode, shared: true, model: "claude-sonnet-5-5", ambient: ambient,
                codexMode: nil, grokMode: nil, controlAnthropic: nil,
                preparation: .refreshed(accessToken: "refreshed-token")),
            log: BrokerLog(), proxied: proxied)
        #expect(subscriptionShared == (proxied ? base : claude))

        // A translated Claude session ends on the placeholder, whatever else is configured: a
        // shared container keeps the keys in both states, a per-session one only unproxied.
        var translated = base
        translated["OPENAI_API_KEY"] = "sk-codex-mode"
        translated["CODEX_API_KEY"] = "sk-codex-mode"
        translated["ANTHROPIC_API_KEY"] = "nucleic-translated"
        #expect(
            try await env(.claudeCode, shared: true, model: "gpt-6.1-sol", codex: "sk-codex-mode", grok: nil)
                == translated)
        var translatedPerSession = Self.structuralEnv
        translatedPerSession["ANTHROPIC_API_KEY"] = "nucleic-translated"
        if !proxied {
            translatedPerSession = translated
        }
        #expect(
            try await env(.claudeCode, shared: false, model: "gpt-6.1-sol", codex: "sk-codex-mode", grok: nil)
                == translatedPerSession)
    }
}
