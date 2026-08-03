import Foundation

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
    /// A container has one relayed token-proxy socket, just as it has one relayed approval socket.
    /// Backends sharing that container lease this one listener instead of unlinking/rebinding each
    /// other's socket. The provider closures all reach the same app-level credential broker.
    private struct TokenProxyEntry {
        let proxy: ClaudeTokenProxy
        var references: Int
    }
    private var tokenProxies: [String: TokenProxyEntry] = [:]
    #endif

    public init() {}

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
    public func acquireTokenProxy(
        for containerName: String,
        socketPath: String,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool {
        #if canImport(Network)
        if var existing = tokenProxies[containerName] {
            existing.references += 1
            tokenProxies[containerName] = existing
            return true
        }
        let proxy = ClaudeTokenProxy(tokenProvider: tokenProvider)
        do {
            try await proxy.start(unixSocketPath: socketPath)
            tokenProxies[containerName] = TokenProxyEntry(proxy: proxy, references: 1)
            return true
        } catch {
            claudeAuthLog.error(
                "Claude token proxy (container) failed to start: \(String(describing: error), privacy: .public)")
            return false
        }
        #else
        _ = (containerName, socketPath, tokenProvider)
        return false
        #endif
    }

    /// Release one backend's proxy lease. The listener remains until the final session using that
    /// container releases it, so ending chat A can never interrupt chat B.
    public func releaseTokenProxy(for containerName: String) async {
        #if canImport(Network)
        guard var existing = tokenProxies[containerName] else { return }
        existing.references -= 1
        guard existing.references <= 0 else {
            tokenProxies[containerName] = existing
            return
        }
        tokenProxies.removeValue(forKey: containerName)
        await existing.proxy.stop()
        #else
        _ = containerName
        #endif
    }

    /// Whether this container still owns a live proxy entry. A backend keeps its lease across turns,
    /// but a container deletion tears registry services down; checking before reuse lets the next
    /// turn reacquire the listener instead of trusting stale backend-local lease state.
    public func tokenProxyIsActive(for containerName: String) -> Bool {
        #if canImport(Network)
        return tokenProxies[containerName] != nil
        #else
        _ = containerName
        return false
        #endif
    }

    /// Stop and drop the services for a container (best-effort; e.g. the container was deleted).
    public func teardown(containerName: String) async {
        if let server = servers.removeValue(forKey: containerName) {
            await server.stop()
        }
        #if canImport(Network)
        if let proxy = tokenProxies.removeValue(forKey: containerName)?.proxy {
            await proxy.stop()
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
        tokenProxies.removeAll()
        for proxy in allProxies { await proxy.stop() }
        #endif
    }

    /// The container-stable **host** path for a control container's approval socket, relayed into the
    /// guest at ``ContainerSpec/controlSocketGuestPath``. Lives under an app-owned runtime dir in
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
    /// the AF_UNIX `sun_path` cap. Relayed into the guest at ``ContainerSpec/proxySocketGuestPath``.
    public nonisolated static func proxySocketPath(for containerName: String) -> String {
        "\(NucleicPaths.runDirectory.path)/\(containerName)-proxy.sock"
    }
}
