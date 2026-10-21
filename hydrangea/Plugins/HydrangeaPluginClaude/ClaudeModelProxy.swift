import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// What the Claude model proxy needs from its host (A2 P8): the host's credentials and settings, its
/// spellings (translation override keys, the upload pump's queue label, the translated placeholder
/// key, the container's in-guest base URL), its auth log, the credential-served observer (C3 A6) and
/// the container proxy's shared listener. A host builds one and hands ``ClaudeModelProxy`` to the
/// backend through ``ClaudeHostData/modelProxy``.
public struct ClaudeModelProxyHost: Sendable {
    /// The host's mediated Claude subscription access token, refreshed on demand; nil (or a nil
    /// result) leaves the CLI on its own auth.
    public var oauthTokenProvider: (@Sendable () async -> String?)?
    /// Whether a genuine Claude run is re-bearered through the proxy (the host's rollback lever).
    /// Read per spawn.
    public var tokenProxyEnabled: @Sendable () -> Bool
    /// Resolves a model to its translation lane under the host's override keys.
    public var resolveTarget: TranslationTarget.Resolver
    /// Where a host listener's translated lanes read provider keys.
    public var translationCredentials: any HydrangeaCredentialPort
    /// The `ANTHROPIC_API_KEY` a translated spawn stages (the CLI needs one; the proxy ignores it).
    public var translatedAPIKeyPlaceholder: String
    /// The `ANTHROPIC_BASE_URL` a container spawn reaches its relayed proxy socket at, in the guest.
    public var containerBaseURL: String
    /// The container's shared proxy listener, or nil for a host that relays none.
    public var containerLeases: (any ClaudeContainerModelProxyLeasing)?
    /// The observer a session's host listener reports each served credential through (C3 A6).
    public var credentialServedObserver:
        @Sendable (SessionID) -> ClaudeTokenProxy.CredentialServedObserver?
    /// The label of the queue confining a host listener's upload pump.
    public var uploadPumpQueueLabel: String
    /// Where the proxy's start failures and the listeners' diagnostics go.
    public var log: any HydrangeaLogSink

    public init(
        oauthTokenProvider: (@Sendable () async -> String?)?,
        tokenProxyEnabled: @escaping @Sendable () -> Bool,
        resolveTarget: @escaping TranslationTarget.Resolver,
        translationCredentials: any HydrangeaCredentialPort,
        translatedAPIKeyPlaceholder: String,
        containerBaseURL: String,
        containerLeases: (any ClaudeContainerModelProxyLeasing)?,
        credentialServedObserver: @escaping @Sendable (SessionID)
            -> ClaudeTokenProxy.CredentialServedObserver? = { _ in nil },
        uploadPumpQueueLabel: String = ClaudeTokenProxy.defaultUploadPumpQueueLabel,
        log: any HydrangeaLogSink
    ) {
        self.oauthTokenProvider = oauthTokenProvider
        self.tokenProxyEnabled = tokenProxyEnabled
        self.resolveTarget = resolveTarget
        self.translationCredentials = translationCredentials
        self.translatedAPIKeyPlaceholder = translatedAPIKeyPlaceholder
        self.containerBaseURL = containerBaseURL
        self.containerLeases = containerLeases
        self.credentialServedObserver = credentialServedObserver
        self.uploadPumpQueueLabel = uploadPumpQueueLabel
        self.log = log
    }
}

/// The host's shared container listener: one physical proxy per container on its relayed socket,
/// leased per (container, translation lane, session). The host owns the listener because every
/// session in a shared container reaches the same socket, and it attributes what the listener serves
/// to each session leasing it (C3 A6, per lessee).
public protocol ClaudeContainerModelProxyLeasing: Sendable {
    /// Lease the listener on `socketPath`, starting it on the first lease. Returns whether it is
    /// listening.
    func acquire(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool
    /// Whether the listener for `container` still serves `target`'s lane.
    func isActive(container: String, target: TranslationTarget?) async -> Bool
    /// Release one lease; the last release stops the listener.
    func release(container: String, target: TranslationTarget?, session: SessionID?) async
}

/// The Claude backend's model proxy over ``ClaudeTokenProxy``: one per backend, holding the session's
/// host listeners and its container lease. A translated SKU reaches its translating lane (a host
/// listener per target, or the container's shared dispatching listener); a genuine Claude run is
/// re-bearered with a host-fresh token on every request when the host enables the proxy.
public actor ClaudeModelProxy: AgentModelProxy {
    private let host: ClaudeModelProxyHost

    /// A host run's per-session loopback token proxy. Container runs instead lease one proxy from
    /// the host's ``ClaudeContainerModelProxyLeasing`` because every session in a shared container
    /// reaches the same relayed Unix socket.
    private var hostTokenProxy: ClaudeTokenProxy?
    /// Memoized host-run base URL, so repeated turns reuse the one loopback listener.
    private var hostTokenProxyBaseURL: String?
    /// Translated host listeners are target-specific so genuine Claude runs retain the exact
    /// existing OAuth proxy path while mid-session GPT/Grok model changes select the right lane.
    private var hostTranslationTokenProxies: [TranslationTarget: ClaudeTokenProxy] = [:]
    private var hostTranslationTokenProxyBaseURLs: [TranslationTarget: String] = [:]
    private struct ContainerTokenProxyLease: Sendable, Equatable {
        let containerName: String
        let target: TranslationTarget?
        let session: SessionID?
    }
    /// The container + translation lane this backend leased. The host shares one physical
    /// model-dispatching listener while accounting logical leases by this pair.
    private var containerTokenProxyLease: ContainerTokenProxyLease?

    public init(host: ClaudeModelProxyHost) {
        self.host = host
    }

    public func hostSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?
    ) async throws -> [String: String] {
        var hostEnv = environment
        if let target = host.resolveTarget(model) {
            guard let base = await ensureHostTranslationProxyBaseURL(target: target) else {
                throw BackendError.protocolViolation(
                    "Translated Claude session could not start its host proxy")
            }
            applyTranslationEnvironment(target: target, to: &hostEnv)
            hostEnv["ANTHROPIC_BASE_URL"] = base
        } else {
            // Host-run `claude` reads its OWN credential store, not the host's mediated login,
            // so a stale external login fails auth. This genuine-Claude branch deliberately
            // retains the existing API-key gate and mediated OAuth path byte-for-byte.
            let configuredAPIKey =
                hostEnv["ANTHROPIC_API_KEY"]
                ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            let usesAPIKey = configuredAPIKey.map {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? false
            if !usesAPIKey, let oauthTokenProvider = host.oauthTokenProvider,
               let token = await oauthTokenProvider(),
               !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hostEnv["CLAUDE_CODE_OAUTH_TOKEN"] = token
                // A static `CLAUDE_CODE_OAUTH_TOKEN` can't rotate for the
                // life of the process, so a turn outliving the token 401s mid-turn. We
                // also point `claude` at the loopback proxy, which overwrites the bearer
                // with a host-fresh token on every request — the static token above still
                // lets `claude` start and is simply superseded per request.
                if host.tokenProxyEnabled(),
                   let base = await ensureHostTokenProxyBaseURL(
                       session: session, tokenProvider: oauthTokenProvider) {
                    hostEnv["ANTHROPIC_BASE_URL"] = base
                }
            }
        }
        return hostEnv
    }

    public func containerSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?,
        container name: String, spec cspec: ContainerSpec
    ) async throws -> [String: String] {
        var env = environment
        if let target = host.resolveTarget(model) {
            guard let proxySocket = cspec.relayedModelProxySocketPath else {
                throw BackendError.protocolViolation(
                    "Translated Claude session has no container proxy socket")
            }
            let provider = host.oauthTokenProvider ?? { nil }
            guard await startContainerTokenProxy(
                containerName: name, socketPath: proxySocket, target: target, session: session,
                tokenProvider: provider)
            else {
                throw BackendError.protocolViolation(
                    "Translated Claude session could not start its container proxy")
            }
            applyTranslationEnvironment(target: target, to: &env)
            env["ANTHROPIC_BASE_URL"] = host.containerBaseURL
        } else {
            // Claude token proxy: start the host end of the relayed proxy socket and
            // point the guest `claude` at it via `ANTHROPIC_BASE_URL`, so every request is
            // re-bearered with a host-fresh token — fixing mid-turn expiry while the
            // refresh token stays with the host. The genuine-Claude path is unchanged.
            if host.tokenProxyEnabled(),
               let proxySocket = cspec.relayedModelProxySocketPath,
               let stagedOAuthToken = env["CLAUDE_CODE_OAUTH_TOKEN"],
               !stagedOAuthToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let oauthTokenProvider = host.oauthTokenProvider,
               await startContainerTokenProxy(
                   containerName: name, socketPath: proxySocket, target: nil, session: session,
                   tokenProvider: oauthTokenProvider) {
                env["ANTHROPIC_BASE_URL"] = host.containerBaseURL
            }
        }
        return env
    }

    public func shutdown() async {
        // Tear down the token proxy (its loopback TCP listener, or the relayed unix socket) if this
        // session started one.
        #if canImport(Network) || os(Linux)
        await hostTokenProxy?.stop()
        hostTokenProxy = nil
        hostTokenProxyBaseURL = nil
        for proxy in hostTranslationTokenProxies.values { await proxy.stop() }
        hostTranslationTokenProxies.removeAll()
        hostTranslationTokenProxyBaseURLs.removeAll()
        #endif
        if let containerTokenProxyLease {
            await host.containerLeases?.release(
                container: containerTokenProxyLease.containerName,
                target: containerTokenProxyLease.target,
                session: containerTokenProxyLease.session)
            self.containerTokenProxyLease = nil
        }
    }

    /// Start (once) the session's host token proxy and return its `ANTHROPIC_BASE_URL`. Reused across
    /// this session's turns. Returns nil if the platform has no loopback listener or the bind fails —
    /// the caller then leaves `claude` on the static token alone (no regression, just no mid-turn
    /// rotation).
    private func ensureHostTokenProxyBaseURL(
        session: SessionID?, tokenProvider: @escaping @Sendable () async -> String?
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTokenProxyBaseURL { return base }
        let proxy = ClaudeTokenProxy(
            tokenProvider: tokenProvider, log: host.log,
            uploadPumpQueueLabel: host.uploadPumpQueueLabel)
        // This proxy serves only this backend's session, so its serves are that session's
        // credential reads (C3 A6): the label and consumer reach the trace, never the token.
        if let session {
            await proxy.setCredentialServedObserver(host.credentialServedObserver(session))
        }
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTokenProxy = proxy
            hostTokenProxyBaseURL = base
            return base
        } catch {
            host.log.error("Claude token proxy failed to start: \(String(describing: error))")
            return nil
        }
        #else
        _ = session
        return nil
        #endif
    }

    /// Start (once per target) a host translating proxy. Keeping these separate from
    /// ``hostTokenProxy`` guarantees a genuine Claude SKU stays on its unchanged OAuth path.
    private func ensureHostTranslationProxyBaseURL(
        target: TranslationTarget
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTranslationTokenProxyBaseURLs[target] { return base }
        let proxy = ClaudeTokenProxy(
            tokenProvider: { nil },
            upstream: TranslatingUpstream.make(
                target: target, credentialPort: host.translationCredentials,
                resolveTarget: host.resolveTarget),
            log: host.log, uploadPumpQueueLabel: host.uploadPumpQueueLabel)
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTranslationTokenProxies[target] = proxy
            hostTranslationTokenProxyBaseURLs[target] = base
            return base
        } catch {
            host.log.error(
                "Claude translation proxy failed to start: \(String(describing: error))")
            return nil
        }
        #else
        _ = target
        return nil
        #endif
    }

    private func applyTranslationEnvironment(
        target: TranslationTarget, to environment: inout [String: String]
    ) {
        environment["ANTHROPIC_API_KEY"] = host.translatedAPIKeyPlaceholder
        environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
        environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = target.backgroundModelID
        environment["ANTHROPIC_DEFAULT_OPUS_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_SONNET_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_FABLE_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_SMALL_FAST_MODEL"] = target.backgroundModelID
        environment["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"] = "1"
    }

    /// Start (once) the session's token proxy on the relayed unix socket for a container run. Returns
    /// whether it's listening — the caller sets `ANTHROPIC_BASE_URL` only then, so a bind failure
    /// leaves `claude` on the static token rather than pointing it at a dead endpoint. The shared
    /// listener attributes what it serves to every session leasing it (C3 A6, per lessee).
    private func startContainerTokenProxy(
        containerName: String,
        socketPath: String,
        target: TranslationTarget?,
        session: SessionID?,
        tokenProvider: @escaping @Sendable () async -> String?
    ) async -> Bool {
        guard let leases = host.containerLeases else { return false }
        let requestedLease = ContainerTokenProxyLease(
            containerName: containerName, target: target, session: session)
        if containerTokenProxyLease == requestedLease {
            if await leases.isActive(container: containerName, target: target) { return true }
            containerTokenProxyLease = nil
        }
        if let previous = containerTokenProxyLease {
            await leases.release(
                container: previous.containerName, target: previous.target,
                session: previous.session)
            containerTokenProxyLease = nil
        }
        let acquired = await leases.acquire(
            container: containerName, socketPath: socketPath, target: target, session: session,
            tokenProvider: tokenProvider)
        if acquired { containerTokenProxyLease = requestedLease }
        return acquired
    }
}
