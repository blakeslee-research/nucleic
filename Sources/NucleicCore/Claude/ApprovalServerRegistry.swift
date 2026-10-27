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
    ///
    /// The entry is the physical listener ``TokenProxyLifecycle`` owns for one canonical socket path
    /// (A1 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md): the lifecycle holds it strongly until its
    /// stop has finished, so the proxy's handler can never outlive the proxy it calls.
    private final class TokenProxyEntry: TokenProxyLifecycleListener {
        let proxy: ClaudeTokenProxy
        /// The sessions leasing the listener, whose traces each credential it serves reaches.
        let lessees: TokenProxyLessees

        init(proxy: ClaudeTokenProxy, lessees: TokenProxyLessees) {
            self.proxy = proxy
            self.lessees = lessees
        }

        func startListening(at path: String) async throws -> TokenProxySocketIdentity {
            // The listener is shared, so its serves are attributed by lease, not by its first
            // lessee; the observer is in place before the first request can arrive.
            await proxy.setCredentialServedObserver(lessees.observer())
            let state = try await proxy.start(unixSocketPath: path)
            guard let bound = state.boundIdentity else {
                throw ClaudeTokenProxy.ProxyError.listenerFailed("no bound socket identity at \(path)")
            }
            return Self.identity(bound)
        }

        func stopListening() async { await proxy.stopAndWait() }

        func probeListener() async -> TokenProxyListenerProbe {
            guard let state = await proxy.unixListenerState() else {
                return TokenProxyListenerProbe(channelActive: false)
            }
            return TokenProxyListenerProbe(
                channelActive: state.isActive, boundIdentity: state.boundIdentity.map(Self.identity),
                pathIdentity: state.pathIdentity.map(Self.identity))
        }

        private static func identity(_ file: ControlSocketFileIdentity) -> TokenProxySocketIdentity {
            TokenProxySocketIdentity(device: file.device, inode: file.inode, changeTime: file.changeTime)
        }
    }
    private let tokenProxies = TokenProxyLifecycle<TokenProxyEntry, TokenProxyRoute, SessionID>(
        onEvent: ApprovalServerRegistry.logTokenProxyEvent)

    private static func describe(_ route: TokenProxyRoute) -> String {
        switch route {
        case .anthropic: "anthropic"
        case .translated(let target): "translated(\(String(describing: target)))"
        }
    }

    /// The lifecycle's transitions as the approval-proxy lines (the sites are the diagnostics
    /// commit's; generation, phase, socket identity and lease counts ride along).
    private static func logTokenProxyEvent(_ event: TokenProxyLifecycleEvent<TokenProxyRoute>) {
        routeTokenProxyHealth(event)
        switch event {
        case .leaseAcquired(let container, let route, let generation, let leases, let kind):
            approvalProxyLog.notice(
                site: "lease-acquired",
                "token proxy lease acquired (\(kind.rawValue)) for \(container) route \(describe(route)): "
                    + "listener generation \(generation), \(leases) leases")
        case .leaseReleased(let container, let route, let generation, let leasesLeft):
            approvalProxyLog.notice(
                site: "lease-released",
                "token proxy lease released for \(container) route \(describe(route)): "
                    + "listener generation \(generation), \(leasesLeft) leases left")
        case .releaseUnmatched(let container, let route, let generation):
            approvalProxyLog.notice(
                site: "release-unmatched",
                "token proxy lease release for \(container) route \(describe(route)) found "
                    + (generation.map { "no lease: listener generation \($0)" } ?? "no listener"))
        case .listenerOpen(let container, let path, let generation, let identity, let route):
            approvalProxyLog.notice(
                site: "listener-open",
                "token proxy listener open for \(container) at \(path): generation \(generation), "
                    + "socket \(identity), first lease route \(route.map(describe) ?? "none")")
        case .listenerReject(let container, let path, let generation, let error):
            claudeAuthLog.error(
                "Claude token proxy (container) failed to start: \(error, privacy: .public)")
            approvalProxyLog.notice(
                site: "listener-reject",
                "token proxy listener rejected for \(container) at \(path): generation \(generation), "
                    + "lease refused, \(error)")
        case .listenerUnhealthy(let container, let path, let generation, let probe, let leases):
            approvalProxyLog.notice(
                site: "listener-unhealthy",
                "token proxy listener for \(container) at \(path) is not serving: generation "
                    + "\(generation), \(probe), \(leases) leases kept for its repair")
        case .listenerClose(
            let container, let path, let generation, let reason, let phase, let leases, let route):
            approvalProxyLog.notice(
                site: "listener-close",
                "token proxy listener closing for \(container) at \(path): generation \(generation), "
                    + "\(reason.rawValue) from \(phase.rawValue)"
                    + (route.map { " (route \(describe($0)))" } ?? "")
                    + ", \(leases) leases still held")
        case .acquireInvalidated(let container, let path, let route):
            approvalProxyLog.notice(
                site: "acquire-invalidated",
                "token proxy lease for \(container) route \(describe(route)) at \(path) refused: "
                    + "the container was torn down while it waited")
        case .aliasRejected(let container, let path, let detail):
            approvalProxyLog.notice(
                site: "alias-rejected",
                "token proxy lease for \(container) at \(path) refused: \(detail)")
        }
    }

    /// The same transitions as typed events for the persistent ``ProxyHealthLog`` (A3). Each case
    /// names its fields explicitly; nothing is parsed from the prose above. A listener opening or
    /// closing also starts or stops the host-local probe of its socket.
    private static func routeTokenProxyHealth(_ event: TokenProxyLifecycleEvent<TokenProxyRoute>) {
        let sink = NucleicLogSink.claudeAuth
        func socket(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
        switch event {
        case .leaseAcquired(let container, let route, let generation, let leases, let kind):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .registry, event: "lease-acquired", stream: "lease", outcome: .info,
                    container: container, generation: generation, phase: "lifecycle",
                    numbers: ["leases": Int64(leases)],
                    detail: "kind=\(kind.rawValue) route=\(describe(route))", recordClass: .counter))
        case .leaseReleased(let container, let route, let generation, let leasesLeft):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .registry, event: "lease-released", stream: "lease", outcome: .info,
                    container: container, generation: generation, phase: "lifecycle",
                    numbers: ["leases": Int64(leasesLeft)], detail: "route=\(describe(route))",
                    recordClass: .counter))
        case .releaseUnmatched(let container, let route, let generation):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .registry, event: "release-unmatched", stream: "lease", outcome: .info,
                    container: container, generation: generation, phase: "lifecycle",
                    detail: "route=\(describe(route))", recordClass: .counter))
        case .listenerOpen(let container, let path, let generation, let identity, _):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .listener, event: "listener-open", stream: "listener", outcome: .ok,
                    container: container, generation: generation, phase: "lifecycle",
                    numbers: [
                        "socket_dev": Int64(clamping: identity.device),
                        "socket_ino": Int64(clamping: identity.inode),
                    ], detail: "socket=\(socket(path))"))
            ProxyHealthLog.sharedHostProbes.start(
                container: container, socketPath: path, generation: generation)
        case .listenerReject(let container, let path, let generation, let error):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .listener, event: "listener-reject", stream: "listener", outcome: .failure,
                    container: container, generation: generation, phase: "lifecycle",
                    detail: "socket=\(socket(path)) error=\(error)"))
        case .listenerUnhealthy(let container, let path, let generation, let probe, let leases):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .listener, event: "listener-unhealthy", stream: "listener",
                    outcome: .failure, container: container, generation: generation,
                    phase: "lifecycle", numbers: ["leases": Int64(leases)],
                    detail: "socket=\(socket(path)) \(probe)"))
        case .listenerClose(
            let container, let path, let generation, let reason, let phase, let leases, _):
            ProxyHealthLog.sharedHostProbes.stop(container: container, generation: generation)
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .listener, event: "listener-close", stream: "listener", outcome: .info,
                    container: container, generation: generation, phase: "lifecycle",
                    numbers: ["leases": Int64(leases)],
                    detail: "socket=\(socket(path)) reason=\(reason.rawValue) from=\(phase.rawValue)"))
        case .acquireInvalidated(let container, let path, let route):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .registry, event: "acquire-invalidated", stream: "lease", outcome: .info,
                    container: container, phase: "lifecycle",
                    detail: "socket=\(socket(path)) route=\(describe(route))"))
        case .aliasRejected(let container, let path, let detail):
            sink.diagnostic(
                ProxyHealthEvent(
                    source: .registry, event: "alias-rejected", stream: "alias", outcome: .failure,
                    container: container, phase: "lifecycle",
                    detail: "socket=\(socket(path)) \(detail)"))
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
    ///
    /// Acquisitions racing the first start join it; one arriving while the previous listener is
    /// still stopping waits for that stop and its cleanup. A listener that stopped serving is
    /// repaired here with its leases kept, and a holder re-acquiring after ``tokenProxyIsActive``
    /// said no reuses its lease. A container already bound to another socket path, or a path owned
    /// by another container, is refused.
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
        // Swift closures have no comparable identity, so the incoming tokenProvider cannot be
        // asserted equal to the provider captured by the physical proxy. Log every lease at debug
        // level instead; today all production callers use the same process-wide broker.
        claudeAuthLog.debug(
            "Claude token proxy (container) leasing; tokenProvider identity is not comparable for \(containerName, privacy: .public)")
        // Always construct the physical proxy with the OAuth provider. A translated session may
        // create the shared listener first, then a genuine Anthropic session can lease it later.
        let credentialSources = credentialPort.map { TranslationCredentials.Sources.port($0) }
            ?? .live
        let makeEntry: @Sendable () -> TokenProxyEntry = {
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
            return TokenProxyEntry(proxy: proxy, lessees: TokenProxyLessees())
        }
        return await tokenProxies.acquire(
            container: containerName, path: socketPath, route: route, session: session,
            makeListener: makeEntry,
            onLease: { entry in entry.lessees.add(session) }
        ).isLeased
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
        // The last release waits for the listener's stop and its socket cleanup.
        await tokenProxies.release(
            container: containerName, route: route, session: session,
            onRelease: { entry in entry.lessees.remove(session) })
        #else
        _ = (containerName, target, session)
        #endif
    }

    /// The sessions a credential served by `containerName`'s shared listener is attributed to now.
    func tokenProxyLessees(for containerName: String) async -> Set<SessionID> {
        #if canImport(Network)
        return await tokenProxies.listener(for: containerName)?.lessees.sessions ?? []
        #else
        _ = containerName
        return []
        #endif
    }

    /// Whether this container holds a lease for `target` AND its listener is serving now: an open
    /// channel for the current generation whose bound socket is still the file at the path. A lease
    /// alone is not liveness. A backend keeps its lease across turns and asks this before reuse; a
    /// "no" for a lease it holds means it acquires again, and that acquisition repairs the listener
    /// while reusing the lease (the count does not grow).
    public func tokenProxyIsActive(
        for containerName: String, target: TranslationTarget? = nil
    ) async -> Bool {
        #if canImport(Network)
        let route = target.map(TokenProxyRoute.translated) ?? .anthropic
        return await tokenProxies.isActive(container: containerName, route: route)
        #else
        _ = (containerName, target)
        return false
        #endif
    }

    /// The listener's ownership state for `containerName` (phase, generation, socket identity,
    /// lease counts), for diagnostics.
    func tokenProxySnapshot(for containerName: String) async -> TokenProxyLifecycleSnapshot? {
        #if canImport(Network)
        return await tokenProxies.snapshot(for: containerName)
        #else
        _ = containerName
        return nil
        #endif
    }

    /// Snapshot the translated routes currently leased behind a container's one physical socket.
    /// The dispatching upstream calls this for every request so acquiring or releasing a logical
    /// lease changes routing immediately without replacing the listener.
    public func activeTranslationTargets(for containerName: String) async -> Set<TranslationTarget> {
        #if canImport(Network)
        return Set(await tokenProxies.leasedRoutes(for: containerName).compactMap { route in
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
        // Invalidates acquisitions still waiting (a late bind cannot re-create the entry) and
        // returns once the listener, including a bind in flight, has stopped and cleaned up.
        await tokenProxies.teardown(container: containerName)
        #endif
    }

    /// Stop every shared service (app shutdown).
    public func stopAll() async {
        let all = Array(servers.values)
        servers.removeAll()
        for server in all { await server.stop() }
        #if canImport(Network)
        await tokenProxies.stopAll()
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
