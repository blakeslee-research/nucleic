import Foundation
import HydrangeaPluginClaude

/// Nucleic's provider credentials behind the SDK's credential port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.2). It reads what the app's credential machinery already holds: the Claude subscription login
/// through ``ClaudeCredentialBroker`` (which owns the rotating refresh-token lineage, so the port
/// never sees a refresh token), the Codex plan from the host login file, the user's stored OpenAI and
/// xAI API keys, and the Grok subscription's access token. The mesh side of the same material,
/// `HydrangeaCredentialDelegate`, lands and seals credentials by `CredentialKind`; this port is the
/// consuming half over the same kinds, so a headless host backs both with one store. Login flows are
/// not on the port.
///
/// `agentEnvironment(for:placement:model:sharedContainer:)` is authoritative for every credential
/// variable a sandboxed agent receives, whichever backend it runs; `SessionController` asks it for
/// every container and merges the answer. A container gets the provider keys the user configured in
/// Nucleic (Codex's and Grok's API-key modes, Control's Anthropic key in a shared container) and the
/// ambient keys Nucleic forwards; a Claude session also gets the subscription access token (unless
/// the container's login is proxied, when the plugin takes it from the host's provider and none is
/// staged), or for a translated (GPT/Grok) SKU the placeholder key (``translatedAPIKeyPlaceholder``). The Codex and
/// Grok homes are not env: they are seeded as files under the session's `$HOME`.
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

    /// Ambient provider keys forwarded from the app's environment into every container when set and
    /// not blank. Grok's ambient keys stay forwarded in its OAuth mode because grok ranks the seeded
    /// session token above `XAI_API_KEY`, so a stray host key cannot shadow the mediated login; the
    /// ACP wrapper agents authenticate only through their own env keys. Claude's and Codex's ambient
    /// keys are deliberately not forwarded: they rank an API key above OAuth, so a stray host key
    /// would silently override the login Nucleic mediates (and could not be reproduced on the
    /// machines the mesh transfers credentials to).
    public static let forwardedAmbientKeys = [
        "XAI_API_KEY", "GROK_CODE_XAI_API_KEY",
        "OPENCODE_API_KEY", "CURSOR_API_KEY", "HERMES_API_KEY", "NOUS_API_KEY", "GEMINI_API_KEY",
    ]

    /// Every variable the port can put in a container's environment that carries a provider credential
    /// (companion item E1, E1-D16): the forwarded ambient keys, Codex's and Grok's API-key-mode keys,
    /// and Claude's key, auth token and OAuth token. `GH_TOKEN` and the Managed Git variables are not
    /// here: they stay until E3. The control bridge's variables are not here either.
    public static let credentialVariableNames: Set<String> = Set(forwardedAmbientKeys).union([
        "OPENAI_API_KEY", "CODEX_API_KEY", "XAI_API_KEY", "GROK_CODE_XAI_API_KEY",
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
    ])

    /// `env` without ``credentialVariableNames``: what a container is *created* with where the
    /// create call's configuration outlives the turn (Windows: PID 1's environment and WSL's
    /// container record). The variables still reach each exec through the exec's own environment.
    ///
    /// Also what every host-side exec that takes a session's `ContainerSpec.env` other than the
    /// agent spawn passes (the monitor tool, the MCP preflight probe): such a process runs as the
    /// agent's user and can print its own environment, so it never receives a credential variable
    /// whatever the predicate says (defence in depth beside the port's own rule above). It removes
    /// exactly ``credentialVariableNames``.
    public static func withoutCredentialVariables(_ env: [String: String]) -> [String: String] {
        env.filter { !credentialVariableNames.contains($0.key) }
    }

    /// Where the port reads from. Closures, so a test (or a host without a broker) supplies its own.
    public struct Sources: Sendable {
        /// The current Claude subscription access token, refreshed when near expiry; nil = signed
        /// out or API-key mode.
        public var claudeAccessToken: @Sendable () async -> String?
        /// Prepare one container home for a Claude turn (exports the login, refreshes if due).
        public var prepareClaudeContainer:
            @Sendable (ContainerSpec) async -> ClaudeCredentialBroker.Preparation
        /// Reports a container preparation's login state: the `.loginRequired` message, or nil
        /// when a preparation handed out a login. The app's wiring forwards it to the broker.
        public var claudeLoginState: @Sendable (_ message: String?) async -> Void
        /// ``prepareClaudeContainer`` that also names the credential generation the outcome was
        /// evaluated against; preferred over it when set (the app's wiring sets it).
        public var prepareClaudeContainerEvaluated:
            (@Sendable (ContainerSpec) async -> ClaudeCredentialBroker.EvaluatedPreparation)?
        /// ``claudeLoginState`` for a message (or a clear, `nil`) tied to the generation its
        /// preparation evaluated, so a stale failure cannot be stamped onto a replacement and a
        /// stale success cannot erase a newer failure; preferred over it when set.
        public var claudeLoginStateEvaluated:
            (@Sendable (_ message: String?, _ generation: ClaudeCredentialBroker.EvaluatedGeneration)
                async -> Void)?
        /// Why the broker's login is unusable because its refresh token was rejected and the access
        /// token has expired too (the latch), else nil. Host placement asks it when it got no token.
        public var claudeLatchedLoginMessage: @Sendable () async -> String?
        /// ``claudeLatchedLoginMessage`` together with the generation it was decided for; preferred
        /// over it when set (the app's wiring sets it), reported through
        /// ``claudeLoginStateEvaluated``.
        public var claudeLatchedLoginEvaluated:
            (@Sendable () async -> ClaudeCredentialBroker.EvaluatedLoginMessage?)?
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
        /// Codex's stored OpenAI key when Control's Codex auth is in API-key mode with a key saved;
        /// nil = OAuth mode. Distinct from ``openAIAPIKey``, which is the key whatever the mode.
        public var codexModeAPIKey: @Sendable () -> String?
        /// Grok's stored xAI key when Control's Grok auth is in API-key mode with a key saved;
        /// nil = OAuth mode.
        public var grokModeAPIKey: @Sendable () -> String?
        /// Control's stored Anthropic key when its Claude auth is in API-key mode; nil = OAuth.
        /// Only a shared control container carries it.
        public var controlAnthropicAPIKey: @Sendable () -> String?
        /// The app's environment, read for ``NucleicCredentialPort/forwardedAmbientKeys``.
        public var ambientEnvironment: @Sendable (_ name: String) -> String?
        /// Tenancy T5's predicate (``ContainerServiceSettings/claudeContainerLoginProxied``): a
        /// Claude container started on this host now is proxied or refused, never given the
        /// subscription access token. The production default reads the setting; a test sets it.
        /// While true, ``NucleicCredentialPort/agentEnvironment(for:placement:model:sharedContainer:)``
        /// stages no Claude subscription credential in a Claude container's environment (the plugin
        /// takes the login through the host's provider) and a per-session Claude container carries no
        /// other provider's key; while false the port stages exactly what it did before E1.
        public var claudeContainerLoginProxied: @Sendable () -> Bool

        public init(
            claudeAccessToken: @escaping @Sendable () async -> String? = { nil },
            prepareClaudeContainer: @escaping @Sendable (ContainerSpec) async
                -> ClaudeCredentialBroker.Preparation = { _ in
                    .unavailable("no Claude credential broker")
                },
            claudeLoginState: @escaping @Sendable (_ message: String?) async -> Void = { _ in },
            claudeLatchedLoginMessage: @escaping @Sendable () async -> String? = { nil },
            codexPlan: @escaping @Sendable () -> String? = {
                CodexAuthFile.currentSubscriptionPlanType()
            },
            hostAnthropicAPIKey: @escaping @Sendable () -> String? = {
                ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            },
            openAIAPIKey: @escaping @Sendable () -> String? = { CodexControlAPIKeyStore.load() },
            xaiAPIKey: @escaping @Sendable () -> String? = { XAIControlAPIKeyStore.load() },
            grokAccessToken: @escaping @Sendable () -> String? = Self.liveGrokAccessToken,
            codexModeAPIKey: @escaping @Sendable () -> String? = Self.liveCodexModeAPIKey,
            grokModeAPIKey: @escaping @Sendable () -> String? = Self.liveGrokModeAPIKey,
            controlAnthropicAPIKey: @escaping @Sendable () -> String? =
                Self.liveControlAnthropicAPIKey,
            ambientEnvironment: @escaping @Sendable (_ name: String) -> String? = {
                ProcessInfo.processInfo.environment[$0]
            },
            claudeContainerLoginProxied: @escaping @Sendable () -> Bool = {
                ContainerServiceSettings.claudeContainerLoginProxied
            }
        ) {
            self.claudeAccessToken = claudeAccessToken
            self.prepareClaudeContainer = prepareClaudeContainer
            self.claudeLoginState = claudeLoginState
            self.claudeLatchedLoginMessage = claudeLatchedLoginMessage
            self.codexPlan = codexPlan
            self.hostAnthropicAPIKey = hostAnthropicAPIKey
            self.openAIAPIKey = openAIAPIKey
            self.xaiAPIKey = xaiAPIKey
            self.grokAccessToken = grokAccessToken
            self.codexModeAPIKey = codexModeAPIKey
            self.grokModeAPIKey = grokModeAPIKey
            self.controlAnthropicAPIKey = controlAnthropicAPIKey
            self.ambientEnvironment = ambientEnvironment
            self.claudeContainerLoginProxied = claudeContainerLoginProxied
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
                claudeLoginState: { message in await broker?.noteLoginState(message) },
                claudeLatchedLoginMessage: { await broker?.latchedLoginMessage() },
                codexPlan: codexPlan)
            self.prepareClaudeContainerEvaluated = { spec in
                guard let broker else {
                    return .init(
                        preparation: .unavailable("no Claude credential broker"),
                        generation: .init(nil))
                }
                return await broker.prepareEvaluated(container: spec)
            }
            self.claudeLoginStateEvaluated = { message, generation in
                await broker?.noteLoginState(message, evaluatedGeneration: generation)
            }
            self.claudeLatchedLoginEvaluated = { await broker?.latchedLoginMessageEvaluated() }
        }

        /// Codex's stored key when `SessionController.codexControlUsesAPIKey` (mode on, key saved).
        /// Functions rather than default-argument closures, which may not read internal statics.
        @Sendable public static func liveCodexModeAPIKey() -> String? {
            SessionController.codexControlUsesAPIKey ? CodexControlAPIKeyStore.load() : nil
        }

        /// Grok's stored key when `SessionController.grokControlUsesAPIKey` (mode on, key saved).
        @Sendable public static func liveGrokModeAPIKey() -> String? {
            SessionController.grokControlUsesAPIKey ? XAIControlAPIKeyStore.load() : nil
        }

        /// Control's stored Anthropic key when its Claude auth is in API-key mode.
        @Sendable public static func liveControlAnthropicAPIKey() -> String? {
            ContainerServiceSettings.controlAuthMode == .apiKey ? ControlAPIKeyStore.load() : nil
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

    /// The env for `backend` at `placement` running `model`. In a container every backend gets
    /// ``containerCredentialEnvironment(sharedContainer:)``; a Claude session then adds its own
    /// login over it. A Claude session on a translated SKU never touches Anthropic OAuth, so the
    /// broker is not consulted: only the placeholder key goes in, which the proxy replaces with the
    /// provider credential on every request. A host run inherits the app's environment, so only
    /// Claude's mediated token is added there.
    public func agentEnvironment(
        for backend: BackendID, placement: WorkspacePlacement, model: String?,
        sharedContainer: Bool = false
    ) async throws -> [String: String] {
        guard case .container(let spec) = placement else {
            guard backend == .claudeCode else { return [:] }
            return await claudeEnvironment(placement: placement, model: model)
        }
        // Companion item E1, decided rule (it replaces E1-D17): while the predicate
        // `claudeContainerLoginProxied` is true, a Claude container's environment carries no Claude
        // subscription credential at all, shared or per-session. The container's CLI authenticates
        // through the host's token proxy and the plugin takes the real login from the host's
        // provider, so the access token is never in a `ContainerSpec.env`, which more than the
        // agent spawn reads (the monitor tool and the MCP preflight probe exec with it, as the
        // agent's user). A per-session Claude container also carries no other provider's key
        // (E1-Q2 (a)), so a hostile process in it finds nothing else to take; a shared control
        // container keeps the keys it always had. While the predicate is false (the lever off, or
        // a host with no container proxy) the port stages exactly what it did before E1: the token,
        // and in a per-session container the other providers' keys too.
        let proxied = backend == .claudeCode && sources.claudeContainerLoginProxied()
        let base: [String: String] = proxied && !sharedContainer
            ? [:] : containerCredentialEnvironment(sharedContainer: sharedContainer)
        guard backend == .claudeCode else { return base }
        // The broker reads a configured `ANTHROPIC_API_KEY` off the spec (it outranks the
        // subscription), so it sees the spec with this env in it, as when the controller built it in.
        // It is consulted either way: it refreshes a due login, reports a needed sign-in and removes
        // a login file left in the home; only what it hands back is kept out of the environment.
        var claude = await claudeEnvironment(
            placement: .container(base.isEmpty ? spec : spec.mergingEnvironment(base)),
            model: model)
        if proxied {
            for name in Self.claudeSubscriptionVariableNames { claude.removeValue(forKey: name) }
        }
        return base.merging(claude) { _, new in new }
    }

    /// The variables that carry the Claude *subscription* login (as opposed to an API key or the
    /// public translated-session stand-in): never staged in a Claude container's environment while
    /// the login is proxied.
    public static let claudeSubscriptionVariableNames: Set<String> = [
        "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN",
    ]

    /// The provider keys every container carries, whatever its backend: the forwarded ambient keys,
    /// then Codex's and Grok's API-key modes (each overrides what forwarding found; `CODEX_API_KEY`
    /// covers `codex exec`, and Grok's per-model variable outranks `XAI_API_KEY`, so both are set),
    /// then Control's Anthropic key in a shared control container. The order and the values are
    /// exactly what `SessionController.containerSpec` used to write.
    public func containerCredentialEnvironment(sharedContainer: Bool) -> [String: String] {
        var env: [String: String] = [:]
        for key in Self.forwardedAmbientKeys {
            if let value = Self.nonBlank(sources.ambientEnvironment(key)) { env[key] = value }
        }
        if let codexKey = sources.codexModeAPIKey() {
            env["OPENAI_API_KEY"] = codexKey
            env["CODEX_API_KEY"] = codexKey
        }
        if let xaiKey = sources.grokModeAPIKey() {
            env["XAI_API_KEY"] = xaiKey
            env["GROK_CODE_XAI_API_KEY"] = xaiKey
        }
        if sharedContainer, let anthropicKey = sources.controlAnthropicAPIKey() {
            env["ANTHROPIC_API_KEY"] = anthropicKey
        }
        return env
    }

    /// What a Claude session's own login contributes at a placement: the environment to merge, or
    /// the reason it has no login to give (a container whose preparation needs a sign-in).
    public enum ClaudeEnvironmentOutcome: Sendable, Equatable {
        case environment([String: String])
        /// The login is unusable and the user must sign in; the associated text says why (for a
        /// rejected refresh token, the latch detail). The environment is empty, so the CLI still
        /// emits its own authentication diagnostic, but the caller can name the cause.
        case loginRequired(String)

        /// The env this outcome contributes — empty when a login is required.
        public var environment: [String: String] {
            if case .environment(let env) = self { return env }
            return [:]
        }
    }

    /// Claude's own login env at `placement`, with an explicit needs-login outcome instead of a
    /// bare empty environment. A container whose login is unusable also tells the broker
    /// (`noteLoginState`), which the store publishes as its Claude login-needed state; a later
    /// ready preparation clears it again.
    public func claudeEnvironmentOutcome(
        placement: WorkspacePlacement, model: String? = nil
    ) async -> ClaudeEnvironmentOutcome {
        if TranslationTarget.forSKU(model) != nil {
            return .environment(["ANTHROPIC_API_KEY": Self.translatedAPIKeyPlaceholder])
        }
        switch placement {
        case .container(let spec):
            // A configured API key outranks the subscription and needs no token; the broker
            // reports that as `.ready(accessToken: nil)`.
            var evaluated: ClaudeCredentialBroker.EvaluatedPreparation?
            if let prepare = sources.prepareClaudeContainerEvaluated {
                evaluated = await prepare(spec)
            }
            let preparation: ClaudeCredentialBroker.Preparation
            if let evaluated {
                preparation = evaluated.preparation
            } else {
                preparation = await sources.prepareClaudeContainer(spec)
            }
            switch preparation {
            case .ready(let token):
                let usable = Self.nonBlank(token)
                // An API-key turn (no token, no generation evaluated) says nothing about the
                // subscription login, so it must not clear a report an ordinary session made.
                if usable != nil || evaluated?.generation.value != nil {
                    await clearClaudeLoginState(evaluated)
                }
                guard let token = usable else { return .environment([:]) }
                return .environment(["CLAUDE_CODE_OAUTH_TOKEN": token])
            case .refreshed(let token):
                await clearClaudeLoginState(evaluated)
                return .environment(["CLAUDE_CODE_OAUTH_TOKEN": token])
            case .loginRequired(let message):
                if let evaluated, let report = sources.claudeLoginStateEvaluated {
                    await report(message, evaluated.generation)
                } else {
                    await sources.claudeLoginState(message)
                }
                return .loginRequired(message)
            case .unavailable:
                // Let the CLI emit its own authentication diagnostic.
                return .environment([:])
            }
        case .host:
            if Self.nonBlank(sources.hostAnthropicAPIKey()) != nil { return .environment([:]) }
            guard let token = Self.nonBlank(await sources.claudeAccessToken()) else {
                // No token. When the broker's latch is the known cause (rejected refresh token,
                // access token expired too) say so and publish it, as container placement does;
                // otherwise the CLI may still use its own login, so leave the environment empty.
                // The message is obtained together with the generation it was decided for and
                // reported against it: a replacement landing before the report is not stamped
                // with the old failure.
                if let latched = sources.claudeLatchedLoginEvaluated,
                   let report = sources.claudeLoginStateEvaluated {
                    guard let evaluated = await latched() else { return .environment([:]) }
                    await report(evaluated.message, evaluated.generation)
                    return .loginRequired(evaluated.message)
                }
                if let message = await sources.claudeLatchedLoginMessage() {
                    await sources.claudeLoginState(message)
                    return .loginRequired(message)
                }
                return .environment([:])
            }
            return .environment(["CLAUDE_CODE_OAUTH_TOKEN": token])
        case .vm:
            // No host credential is handed to a guest that has no token proxy.
            return .environment([:])
        }
    }

    /// A ready or refreshed preparation clears the reported login state, generation-checked when
    /// the preparation named the generation it evaluated: it clears only a report for that
    /// generation, never a newer failure.
    private func clearClaudeLoginState(
        _ evaluated: ClaudeCredentialBroker.EvaluatedPreparation?
    ) async {
        if let evaluated, let report = sources.claudeLoginStateEvaluated {
            await report(nil, evaluated.generation)
        } else {
            await sources.claudeLoginState(nil)
        }
    }

    /// Claude's own login env at `placement` (the P8 merge, unchanged).
    private func claudeEnvironment(placement: WorkspacePlacement, model: String?) async
        -> [String: String]
    {
        await claudeEnvironmentOutcome(placement: placement, model: model).environment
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

// The translation engine's host defaults, declared here beside the app's port: the engine lives in
// the Claude plugin (A2 P8) and names no app type.

extension TranslationCredentials.Sources {
    /// The app's stores, through the app's own credential port.
    public static let live = port(NucleicCredentialPort.live)
}

extension TranslatingUpstream {
    /// A translating upstream over the app's own stores, for a backend built without a host.
    public static func make(target: TranslationTarget) -> ClaudeTokenProxy.Upstream {
        make(target: target, credentialPort: NucleicCredentialPort.live)
    }
}
