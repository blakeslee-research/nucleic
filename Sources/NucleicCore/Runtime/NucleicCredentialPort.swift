import Foundation

/// Nucleic's provider credentials behind the SDK's credential port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.2). It reads what the app's credential machinery already holds: the Claude subscription login
/// through ``ClaudeCredentialBroker`` (which owns the rotating refresh-token lineage, so the port
/// never sees a refresh token), and the Codex plan from the host login file. The mesh side of the
/// same material, `HydrangeaCredentialDelegate`, lands and seals credentials by `CredentialKind`; this
/// port is the consuming half over the same kinds, so a headless host backs both with one store.
/// Login flows are not on the port.
///
/// The env it builds is exactly what `SessionController.preparedContainerSpec` and the Claude host
/// launch merge today (`CLAUDE_CODE_OAUTH_TOKEN`); everything else a backend's env needs (API keys,
/// the Codex and Grok homes) still comes from `SessionController` until A2 moves that merge here.
public struct NucleicCredentialPort: HydrangeaCredentialPort {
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
            }
        ) {
            self.claudeAccessToken = claudeAccessToken
            self.prepareClaudeContainer = prepareClaudeContainer
            self.codexPlan = codexPlan
            self.hostAnthropicAPIKey = hostAnthropicAPIKey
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
    }

    private let sources: Sources

    public init(sources: Sources) { self.sources = sources }

    public func freshAccessToken(_ kind: CredentialKind) async -> String? {
        switch kind {
        case .claudeOAuth:
            return Self.nonBlank(await sources.claudeAccessToken())
        default:
            // The other providers keep their login in a file their CLI reads (no bearer to hand
            // out) or in a static API key.
            return nil
        }
    }

    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        guard backend == .claudeCode else { return [:] }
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
