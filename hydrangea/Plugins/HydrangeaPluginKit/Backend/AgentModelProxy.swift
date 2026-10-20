import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The host's model proxy: the listener an agent CLI's model requests go through when the host
/// re-bearers them with a fresh credential or translates them to another provider (A2 P11b). The proxy
/// and its credentials stay with the host; a plugin hands it each spawn's environment and launches with
/// what comes back, which points the CLI at the proxy's base URL (and carries whatever model routing
/// the proxy needs). A plugin never sees a credential, a socket path or a base URL it did not get here.
public protocol AgentModelProxy: Sendable {
    /// The environment a host spawn of `model` launches with: `environment` (the spawn's merged
    /// environment) pointed at the host's proxy, or unchanged when the run needs none. Throws when
    /// the model needs the proxy and it could not start.
    func hostSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?
    ) async throws -> [String: String]

    /// The same for a spawn inside `container`, whose spec carries the host's relay for the proxy.
    func containerSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?,
        container: String, spec: ContainerSpec
    ) async throws -> [String: String]

    /// The session ended: release every listener and lease this backend's spawns held.
    func shutdown() async
}

extension ContainerSpec {
    /// Host path of the container's relayed model-proxy socket (the guest contract's proxy socket),
    /// where a model proxy listens for the container's CLI; nil when the host relays none.
    public var relayedModelProxySocketPath: String? {
        relayedSocket(named: WorkspaceGuestContract.proxySocketName)?.hostPath
    }
}

/// A synchronous, ordered hand-off into a backend's event stream, for events produced off the
/// backend's actor (the host's leased tools emit from their own actor): a run's events must reach the
/// stream in the order they were produced (a tool's start note before its result), so the hop cannot
/// be a detached `Task` per event. The backend keeps the continuation and session id current; sequence
/// numbers are provisional.
public final class AgentEventPort: @unchecked Sendable {
    private let lock = NSLock()
    private let backend: BackendID
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var seq: UInt64 = 0

    public init(backend: BackendID) { self.backend = backend }

    public func setContinuation(_ value: AsyncThrowingStream<AgentEvent, Error>.Continuation?) {
        lock.lock()
        continuation = value
        lock.unlock()
    }

    public func setSessionID(_ value: SessionID?) {
        lock.lock()
        sessionID = value
        lock.unlock()
    }

    public func emit(_ kind: AgentEvent.Kind, nativeType: String?, at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        seq += 1
        let event = AgentEvent(
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            seq: seq,
            at: date,
            backend: backend,
            nativeType: nativeType,
            kind: kind)
        continuation?.yield(event)
    }
}
