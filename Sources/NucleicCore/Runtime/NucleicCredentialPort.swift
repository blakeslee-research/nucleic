import Foundation

/// Nucleic's provider credentials behind the SDK's credential port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.2). It reads what the app's credential machinery already holds: the Claude subscription login
/// through ``ClaudeCredentialBroker`` (which owns the rotating refresh-token lineage, so the port
/// never sees a refresh token), the Codex plan from the host login file, the user's stored OpenAI and
/// xAI API keys, and the Grok subscription's access token. The mesh side of the same material,
/// `HydrangeaCredentialDelegate`, lands and seals credentials by `CredentialKind`; this port is the
/// consuming half over the same kinds, so a headless host backs both with one store. Login flows are
/// not on the port.
///
/// `agentEnvironment(for:placement:model:)` is authoritative for the Claude env merge that
/// `SessionController.preparedContainerSpec` used to build: the subscription access token, or for a
/// translated (GPT/Grok) SKU the placeholder key (``translatedAPIKeyPlaceholder``) and nothing else.
/// The other backends' env (API keys, the Codex and Grok homes) still comes from `SessionController`
/// until A2's workspace slice moves it here.
public struct NucleicCredentialPort: HydrangeaCredentialPort {
    /// The `ANTHROPIC_API_KEY` a translated Claude session carries. It only satisfies the Claude CLI's
    /// startup precondition: the translating proxy drops every inbound credential header and
    /// authenticates to the provider with the provider's own key, so this value is never sent to any
    /// upstream (pinned by `CredentialPortContractTests`).
    public static let translatedAPIKeyPlaceholder = "nucleic-translated"

    /// Whether a container needs the relayed model-proxy socket (the Claude token proxy and the
    /// translating lanes ride it). A shared control container must carry it even when a non-Claude
    /// session creates it first, because sockets cannot be added to a running VM; a per-session
    /// container needs it only for Claude. This is the host's answer to the plugin's future
    /// `WorkspaceRequirements.relayedSockets = ["model-proxy"]`.
    public static func requiresModelProxyRelay(
        backend: BackendID, isSharedContainer: Bool, translated: Bool, proxyEnabled: Bool
    ) -> Bool {
        (translated || proxyEnabled) && (backend == .claudeCode || isSharedContainer)
    }

    /// Where the port reads from. Closures, so a test (or a host without a broker) supplies its own.
    public struct Sources: Sendable {
        /// The current Claude subscription access token, refreshed when near expiry; nil = signed
        /// out or API-key mode.
        public var claudeAccessToken: @Sendable () async -> String?
        /// Prepare one container home for a Claude turn (exports the login, refreshes if due).
        public var prepareClaudeContainer:
            @Sendable (ContainerSpec) async -> ClaudeCredentialBroker.Preparation
        /// The host Codex login's ChatGPT plan (`"pro"`, …); nil when unknown.
        public var codexPlan: @Sendable () -> String?
        /// Whether an `ANTHROPIC_API_KEY` is set for host runs, which outranks the subscription
        /// login exactly as in the Claude host launch.
        public var hostAnthropicAPIKey: @Sendable () -> String?
        /// The user's stored OpenAI API key (Settings ▸ Control); nil = none.
        public var openAIAPIKey: @Sendable () -> String?
        /// The user's stored xAI API key (Settings ▸ Control); nil = none.
        public var xaiAPIKey: @Sendable () -> String?
        /// The Grok subscription's access token from the host login file (never its refresh
        /// token); nil = signed out or login sync disabled.
        public var grokAccessToken: @Sendable () -> String?

        public init(
            claudeAccessToken: @escaping @Sendable () async -> String? = { nil },
            prepareClaudeContainer: @escaping @Sendable (ContainerSpec) async
                -> ClaudeCredentialBroker.Preparation = { _ in
                    .unavailable("no Claude credential broker")
                },
            codexPlan: @escaping @Sendable () -> String? = {
                CodexAuthFile.currentSubscriptionPlanType()
            },
            hostAnthropicAPIKey: @escaping @Sendable () -> String? = {
                ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            },
            openAIAPIKey: @escaping @Sendable () -> String? = { CodexControlAPIKeyStore.load() },
            xaiAPIKey: @escaping @Sendable () -> String? = { XAIControlAPIKeyStore.load() },
            grokAccessToken: @escaping @Sendable () -> String? = Self.liveGrokAccessToken
        ) {
            self.claudeAccessToken = claudeAccessToken
            self.prepareClaudeContainer = prepareClaudeContainer
            self.codexPlan = codexPlan
            self.hostAnthropicAPIKey = hostAnthropicAPIKey
            self.openAIAPIKey = openAIAPIKey
            self.xaiAPIKey = xaiAPIKey
            self.grokAccessToken = grokAccessToken
        }

        /// The app's sources: the shared Claude broker (when this build has one) and the host
        /// Codex login.
        public init(
            claude broker: ClaudeCredentialBroker?,
            codexPlan: @escaping @Sendable () -> String? = {
                CodexAuthFile.currentSubscriptionPlanType()
            }
        ) {
            self.init(
                claudeAccessToken: { await broker?.freshAccessToken() },
                prepareClaudeContainer: { spec in
                    guard let broker else { return .unavailable("no Claude credential broker") }
                    return await broker.prepare(container: spec)
                },
                codexPlan: codexPlan)
        }

        /// The Grok subscription's access token. LOGIN SYNC's kill switch also forbids this read.
        /// `GrokAuthFile` performs a read-only snapshot of the CLI-owned file; writers publish
        /// atomically under the CLI's auth.json.lock, so readers never join the write flock.
        @Sendable public static func liveGrokAccessToken() -> String? {
            guard !GrokAuthFile.disabled,
                let json = GrokAuthFile.hostLoginJSON(),
                let entry = GrokCredentialFormat.reconciledEntry(json)
            else { return nil }
            return (entry["key"] as? String) ?? (entry["access_token"] as? String)
        }
    }

    /// A port over the app's own stores and no Claude broker: what the translating proxy reads when
    /// no host is threaded to it.
    public static let live = NucleicCredentialPort(sources: Sources())

    private let sources: Sources

    public init(sources: Sources) { self.sources = sources }

    public func freshAccessToken(_ kind: CredentialKind) async -> String? {
        switch kind {
        case .claudeOAuth:
            return Self.nonBlank(await sources.claudeAccessToken())
        case .grokAuth:
            return Self.nonBlank(sources.grokAccessToken())
        default:
            // Codex keeps its login in a file its CLI reads (no bearer to hand out).
            return nil
        }
    }

    /// The API keys the user stored under Settings ▸ Control. Anything else has no static key here.
    public func secret(_ kind: CredentialKind) async -> String? {
        switch kind {
        case .openAIAPIKey: return Self.nonBlank(sources.openAIAPIKey())
        case .xaiAPIKey: return Self.nonBlank(sources.xaiAPIKey())
        default: return nil
        }
    }

    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        try await agentEnvironment(for: backend, placement: placement, model: nil)
    }

    /// The env for `backend` at `placement` running `model`. A Claude session on a translated SKU
    /// never touches Anthropic OAuth, so the broker is not consulted: only the placeholder key goes
    /// in, which the proxy replaces with the provider credential on every request.
    public func agentEnvironment(
        for backend: BackendID, placement: WorkspacePlacement, model: String?
    ) async throws -> [String: String] {
        guard backend == .claudeCode else { return [:] }
        if TranslationTarget.forSKU(model) != nil {
            return ["ANTHROPIC_API_KEY": Self.translatedAPIKeyPlaceholder]
        }
        switch placement {
        case .container(let spec):
            // A configured API key outranks the subscription and needs no token; the broker
            // reports that as `.ready(accessToken: nil)`.
            switch await sources.prepareClaudeContainer(spec) {
            case .ready(let token):
                guard let token = Self.nonBlank(token) else { return [:] }
                return ["CLAUDE_CODE_OAUTH_TOKEN": token]
            case .refreshed(let token):
                return ["CLAUDE_CODE_OAUTH_TOKEN": token]
            case .loginRequired, .unavailable:
                // Let the CLI emit its own authentication diagnostic.
                return [:]
            }
        case .host:
            if Self.nonBlank(sources.hostAnthropicAPIKey()) != nil { return [:] }
            guard let token = Self.nonBlank(await sources.claudeAccessToken()) else { return [:] }
            return ["CLAUDE_CODE_OAUTH_TOKEN": token]
        }
    }

    public func subscriptionPlan(_ kind: CredentialKind) async -> String? {
        kind == .codexAuth ? sources.codexPlan() : nil
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }
}
