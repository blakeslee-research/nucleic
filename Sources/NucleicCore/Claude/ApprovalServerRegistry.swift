import Foundation
import HydrangeaToolServer
import HydrangeaPluginClaude

/// Lease and listener lifecycle for the shared token proxies, at notice level and public in the
/// unified log (WS7 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md): a line per lease change and per
/// listener open, reject and close, each carrying the listener's generation.
private let approvalProxyLog: LifecycleLog = {
    LifecycleLog.subsystem = "com.nucleic"
    return LifecycleLog(category: "approval-proxy")
}()

/// Vends one shared ``MCPApprovalServer`` per **control container**.
///
/// Nucleic Control runs every session as an `exec` inside a single shared container (the primary
/// `nucleic-control`, or the per-family split-outs). Those sessions must therefore share **one**
/// approval server — a container has exactly one relayed control socket, and the server already
/// multiplexes sessions by their per-session bearer token ("one server can serve all sessions"). A
/// per-backend server can't satisfy that: two sessions in the same box would both try to own the
/// container's single socket.
///
/// The server is intentionally long-lived (keyed by the stable *logical* container name): it
/// outlives container restarts — e.g. a memory-balloon stop+recreate — because the relay re-attaches
/// to the same stable host socket path on recreate, and the still-listening server is right there.
///
/// Host (non-containerized) runs and per-session sandbox containers do **not** use this; they keep a
/// per-backend server (loopback for host, the per-session container gateway otherwise).
public actor ApprovalServerRegistry {
    private var servers: [String: MCPApprovalServer] = [:]
    #if canImport(Network)
    private enum TokenProxyRoute: Hashable {
        case anthropic
        case translated(TranslationTarget)
    }

    /// A container has one physical relayed token-proxy socket. Logical leases are target-keyed,
    /// while the listener dispatches each body by model so Anthropic, OpenAI, and xAI sessions can
    /// safely coexist behind that one fixed guest relay.
    private struct TokenProxyEntry {
        let proxy: ClaudeTokenProxy
        var leases: [TokenProxyRoute: Int]
        /// The sessions leasing the listener, whose traces each credential it serves reaches.
        let lessees: TokenProxyLessees
        /// Which listener this is, for the lifecycle log lines: a lease line and the open or close
        /// line of the listener it belongs to carry the same number.
        let generation: UInt64
    }
    private var tokenProxies: [String: TokenProxyEntry] = [:]
    private var tokenProxyGeneration: UInt64 = 0

    private static func describe(_ route: TokenProxyRoute) -> String {
        switch route {
        case .anthropic: "anthropic"
        case .translated(let target): "translated(\(String(describing: target)))"
        }
    }
    #endif

    public init() {}

    /// Register app tools with the generic MCP dispatcher. Their schemas and policies stay here.
    static func registerHostTools(
        on core: inout MCPServerCore, token: String,
        tools: @escaping @Sendable () async -> [JSONValue],
        call: @escaping @Sendable (JSONValue, String?, JSONValue?) async -> MCPServerCore.Response
    ) {
        core.registerHost(token: token, surface: .init(tools: tools, call: call))
    }

    /// The shared server for `containerName`, created on first use. The caller starts it
    /// (idempotently) and registers its per-session token; teardown only unregisters that token, so
    /// the server keeps serving the other sessions in the container.
    public func server(for containerName: String) -> MCPApprovalServer {
        if let existing = servers[containerName] { return existing }
        let server = MCPApprovalServer()
        servers[containerName] = server
        return server
    }

    /// Lease the one token proxy attached to `containerName`'s relayed socket. Idempotence belongs
    /// to the backend: it calls this once, then keeps the lease across that session's turns.
    /// `credentialPort` is where the physical proxy's translated lanes read provider keys (the
    /// leasing backend's host credentials; nil = the app's own stores). The first lease builds the
    /// listener, so later leases share its port, which is the same host's in practice.
    ///
    /// `session` is the lessee (C3 A6): every credential the shared listener serves is reported to
    /// each session leasing it at that moment, because the listener cannot tell which lessee's
    /// request a token went to. A lease without a session is never attributed.
    public func acquireTokenProxy(
        for containerName: String,
        socketPath: String,
        target: TranslationTarget? = nil,
        credentialPort: (any HydrangeaCredentialPort)? = nil,
        session: SessionID? = nil,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool {
        #if canImport(Network)
        let route = target.map(TokenProxyRoute.translated) ?? .anthropic
        if var existing = tokenProxies[containerName] {
            // Swift closures have no comparable identity, so the incoming tokenProvider cannot be
            // asserted equal to the provider captured by the physical proxy. Log every re-lease at
            // debug level instead; today all production callers use the same process-wide broker.
            claudeAuthLog.debug(
                "Claude token proxy (container) re-leased; tokenProvider identity is not comparable for \(containerName, privacy: .public)")
            existing.leases[route, default: 0] += 1
            existing.lessees.add(session)
            tokenProxies[containerName] = existing
            approvalProxyLog.notice(
                site: "lease-acquired",
                "token proxy lease acquired (re-lease) for \(containerName) route \(Self.describe(route)): "
                    + "listener generation \(existing.generation), \(existing.leases.values.reduce(0, +)) leases")
            return true
        }
        // Always construct the physical proxy with the OAuth provider. A translated session may
        // create the shared listener first, then a genuine Anthropic session can lease it later.
        let credentialSources = credentialPort.map { TranslationCredentials.Sources.port($0) }
            ?? .live
        let proxy = ClaudeTokenProxy(
            tokenProvider: tokenProvider,
            upstream: TranslatingUpstream.makeDispatching(
                activeTranslationTargets: { [weak self] in
                    guard let self else { return [] }
                    return await self.activeTranslationTargets(for: containerName)
                },
                credentials: {
                    await TranslationCredentials.resolve(provider: $0, sources: credentialSources)
                }))
        // The listener is shared, so its serves are attributed by lease, not by its first lessee.
        let lessees = TokenProxyLessees()
        lessees.add(session)
        await proxy.setCredentialServedObserver(lessees.observer())
        do {
            try await proxy.start(unixSocketPath: socketPath)
            tokenProxyGeneration &+= 1
            tokenProxies[containerName] = TokenProxyEntry(
                proxy: proxy, leases: [route: 1], lessees: lessees, generation: tokenProxyGeneration)
            approvalProxyLog.notice(
                site: "listener-open",
                "token proxy listener open for \(containerName) at \(socketPath): generation "
                    + "\(tokenProxyGeneration), first lease route \(Self.describe(route))")
            return true
        } catch {
            claudeAuthLog.error(
                "Claude token proxy (container) failed to start: \(String(describing: error), privacy: .public)")
            approvalProxyLog.notice(
                site: "listener-reject",
                "token proxy listener rejected for \(containerName) at \(socketPath): lease refused, "
                    + "\(String(describing: error))")
            return false
        }
        #else
        _ = (containerName, socketPath, target, session, tokenProvider)
        return false
        #endif
    }

    /// Release one backend's proxy lease (its `session`'s, when it leased with one). The listener
    /// remains until the final session using that container releases it, so ending chat A can never
    /// interrupt chat B.
    public func releaseTokenProxy(
        for containerName: String, target: TranslationTarget? = nil, session: SessionID? = nil
    ) async {
        #if canImport(Network)
        let route = target.map(TokenProxyRoute.translated) ?? .anthropic
        guard var existing = tokenProxies[containerName] else {
            approvalProxyLog.notice(
                site: "release-unmatched",
                "token proxy lease release for \(containerName) route \(Self.describe(route)) found no listener")
            return
        }
        guard let references = existing.leases[route] else {
            approvalProxyLog.notice(
                site: "release-unmatched",
                "token proxy lease release for \(containerName) route \(Self.describe(route)) found no lease: "
                    + "listener generation \(existing.generation)")
            return
        }
        if references > 1 {
            existing.leases[route] = references - 1
        } else {
            existing.leases.removeValue(forKey: route)
        }
        existing.lessees.remove(session)
        guard existing.leases.isEmpty else {
            tokenProxies[containerName] = existing
            approvalProxyLog.notice(
                site: "lease-released",
                "token proxy lease released for \(containerName) route \(Self.describe(route)): "
                    + "listener generation \(existing.generation), \(existing.leases.values.reduce(0, +)) leases left")
            return
        }
        tokenProxies.removeValue(forKey: containerName)
        approvalProxyLog.notice(
            site: "listener-close",
            "token proxy listener closing for \(containerName): generation \(existing.generation), "
                + "last lease (route \(Self.describe(route))) released")
        await existing.proxy.stop()
        #else
        _ = (containerName, target, session)
        #endif
    }

    /// The sessions a credential served by `containerName`'s shared listener is attributed to now.
    func tokenProxyLessees(for containerName: String) -> Set<SessionID> {
        #if canImport(Network)
        return tokenProxies[containerName]?.lessees.sessions ?? []
        #else
        _ = containerName
        return []
        #endif
    }

    /// Whether this container still owns a live proxy entry. A backend keeps its lease across turns,
    /// but a container deletion tears registry services down; checking before reuse lets the next
    /// turn reacquire the listener instead of trusting stale backend-local lease state.
    public func tokenProxyIsActive(
        for containerName: String, target: TranslationTarget? = nil
    ) -> Bool {
        #if canImport(Network)
        let route = target.map(TokenProxyRoute.translated) ?? .anthropic
        return tokenProxies[containerName]?.leases[route] != nil
        #else
        _ = (containerName, target)
        return false
        #endif
    }

    /// Snapshot the translated routes currently leased behind a container's one physical socket.
    /// The dispatching upstream calls this for every request so acquiring or releasing a logical
    /// lease changes routing immediately without replacing the listener.
    public func activeTranslationTargets(for containerName: String) -> Set<TranslationTarget> {
        #if canImport(Network)
        guard let entry = tokenProxies[containerName] else { return [] }
        return Set(entry.leases.keys.compactMap { route in
            guard case .translated(let target) = route else { return nil }
            return target
        })
        #else
        _ = containerName
        return []
        #endif
    }

    /// Stop and drop the services for a container (best-effort; e.g. the container was deleted).
    public func teardown(containerName: String) async {
        if let server = servers.removeValue(forKey: containerName) {
            await server.stop()
        }
        #if canImport(Network)
        if let entry = tokenProxies.removeValue(forKey: containerName) {
            approvalProxyLog.notice(
                site: "listener-close",
                "token proxy listener closing for \(containerName): generation \(entry.generation), "
                    + "teardown with \(entry.leases.values.reduce(0, +)) leases still held")
            await entry.proxy.stop()
        }
        #endif
    }

    /// Stop every shared service (app shutdown).
    public func stopAll() async {
        let all = Array(servers.values)
        servers.removeAll()
        for server in all { await server.stop() }
        #if canImport(Network)
        let allProxies = tokenProxies.values.map(\.proxy)
        for (containerName, entry) in tokenProxies {
            approvalProxyLog.notice(
                site: "listener-close",
                "token proxy listener closing for \(containerName): generation \(entry.generation), "
                    + "stopAll with \(entry.leases.values.reduce(0, +)) leases still held")
        }
        tokenProxies.removeAll()
        for proxy in allProxies { await proxy.stop() }
        #endif
    }

    /// The container-stable **host** path for a control container's approval socket, relayed into the
    /// guest at ``WorkspaceGuestContract/nucleicControl``. Lives under an app-owned runtime dir in
    /// Application Support — deliberately NOT `/tmp`, which the OS can reap out from under a long-lived
    /// listener (one of the desyncs that used to permanently brick a shared control server; the server's
    /// `start(unixSocketPath:)` self-heal and the spawn-time listening check are the other guards).
    /// Only the short `Nucleic/run/<name>.sock` segment lives here, so it stays well under the AF_UNIX
    /// `sun_path` ~104-byte cap even though the full Application-Support *session* path would overflow;
    /// a pathological home path that still overran would make the bind throw and fail the run loudly.
    /// Stable per logical container name, so the persistent server and the relay (re-attached on
    /// container recreate) always agree on where to meet.
    public nonisolated static func controlSocketPath(for containerName: String) -> String {
        "\(NucleicPaths.runDirectory.path)/\(containerName).sock"
    }

    /// The **host** path for a container's Claude token-proxy socket, a sibling of
    /// ``controlSocketPath(for:)`` in the same short, reaper-safe `Nucleic/run` dir so it stays under
    /// the AF_UNIX `sun_path` cap. Relayed into the guest at ``WorkspaceGuestContract/nucleicProxy``.
    public nonisolated static func proxySocketPath(for containerName: String) -> String {
        "\(NucleicPaths.runDirectory.path)/\(containerName)-proxy.sock"
    }
}

/// The sessions leasing one container's shared token-proxy listener, with their lease counts (C3 A6,
/// per-lessee attribution). The listener has no request-level session metadata, so a credential it
/// serves is reported to every session leasing it at that moment: each lessee's trace records the
/// broker reads of the listener it was using, and no lessee is left out. Lock-protected because the
/// proxy reports a serve synchronously from its own actor.
final class TokenProxyLessees: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [SessionID: Int] = [:]

    /// One more lease by `session`; a lease without a session is not attributed.
    func add(_ session: SessionID?) {
        guard let session else { return }
        lock.lock()
        counts[session, default: 0] += 1
        lock.unlock()
    }

    /// One lease by `session` ended.
    func remove(_ session: SessionID?) {
        guard let session else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let count = counts[session] else { return }
        if count > 1 { counts[session] = count - 1 } else { counts.removeValue(forKey: session) }
    }

    /// The sessions leasing now.
    var sessions: Set<SessionID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(counts.keys)
    }

    /// The listener's served-credential observer: the label and consumer reach each lessee's trace,
    /// never the token.
    func observer() -> ClaudeTokenProxy.CredentialServedObserver {
        { [self] consumer in
            for session in sessions.sorted(by: { $0.rawValue < $1.rawValue }) {
                BrokerCredentialTap.emit(
                    session, label: ClaudeCodeBackend.brokerCredentialLabel, consumer: consumer)
            }
        }
    }
}
