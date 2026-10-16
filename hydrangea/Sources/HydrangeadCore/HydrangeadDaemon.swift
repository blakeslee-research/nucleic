import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces

/// `hydrangead`, composed (platform plan D1, slice 1; hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md).
///
/// - A ``HydrangeadWorkspaceHost`` built from the configuration, its delegate over the daemon's
///   ``HydrangeadSessionTable``, no gate.
/// - The SDK ``ToolEndpointServer`` on the configured Unix socket (and loopback once a host-placed
///   lease needs it), with a ``ToolServerEndpointBinder`` over it.
/// - A ``WorkspaceExecAdapter`` with only the host launcher: shell-only until L2/K2.
/// - A ``HydrangeadRuntimeHost`` tying the ports together for plugin backends, and the
///   ``HydrangeadPluginRegistry`` (every backend not installed until A2 P9).
/// - A headless `HydrangeaNode`, built and started by ``start()``.
/// - The local control socket (``HydrangeadControlServer``).
public final class HydrangeadDaemon: @unchecked Sendable {
    public let configuration: HydrangeadConfiguration
    public let configurationPath: String?
    public let sessions: HydrangeadSessionTable
    public let workspaceHost: HydrangeadWorkspaceHost
    public let brokers: HydrangeadApprovalBrokers
    public let approvalPolicy: HydrangeadApprovalPolicy
    public let toolServer: ToolEndpointServer
    public let binder: ToolServerEndpointBinder
    public let workspaces: WorkspaceExecAdapter
    public let runtimeHost: HydrangeadRuntimeHost
    public let plugins: HydrangeadPluginRegistry

    private let lock = NSLock()
    private var node: HydrangeaNode?
    private var control: HydrangeadControlServer?
    private var hostID: String?

    public init(
        configuration: HydrangeadConfiguration, configurationPath: String? = nil,
        plugins: HydrangeadPluginRegistry = HydrangeadPluginRegistry(),
        tokenSource: (@Sendable () -> String)? = nil
    ) {
        self.configuration = configuration
        self.configurationPath = configurationPath
        let sessions = HydrangeadSessionTable()
        self.sessions = sessions
        self.workspaceHost = HydrangeadWorkspaceHost(configuration: configuration, sessions: sessions)
        let brokers = HydrangeadApprovalBrokers()
        self.brokers = brokers
        let policy = HydrangeadApprovalPolicy()
        self.approvalPolicy = policy
        let endpoint = configuration.toolEndpoint
        var serverConfiguration = ToolServerConfiguration(
            identity: ToolServerIdentity(
                serverName: endpoint.serverName, tokenEnvVar: endpoint.tokenEnvVar,
                implementationName: "hydrangead"),
            loopbackHost: endpoint.loopbackHost,
            approvals: { brokers.broker(for: $0) }, approvalPolicy: policy)
        if let tokenSource { serverConfiguration.tokenSource = tokenSource }
        let server = ToolEndpointServer(configuration: serverConfiguration)
        self.toolServer = server
        let binder = ToolServerEndpointBinder(server: server)
        self.binder = binder
        let workdir = configuration.workdir
        let workspaces = WorkspaceExecAdapter(
            launcher: HydrangeadHostLauncher(), binder: binder, hostWorkdir: { workdir })
        self.workspaces = workspaces
        self.runtimeHost = HydrangeadRuntimeHost(
            brokers: brokers, approvalPolicy: policy, credentials: HydrangeadCredentialPort(),
            workspaces: workspaces, toolEndpoint: server,
            supervision: HydrangeadProcessSupervision())
        self.plugins = plugins
    }

    /// What `--check` prints.
    public func check() async -> HydrangeadCheckReport {
        await HydrangeadCheckReport.probe(
            configuration: configuration, path: configurationPath, plugins: plugins,
            hostInUse: await sessions.activeCount)
    }

    /// The node, once started.
    public var startedNode: HydrangeaNode? { lock.withLock { node } }

    /// Create the directories, build and start the node, and open the tool endpoint and control
    /// sockets.
    public func start() async throws {
        let fm = FileManager.default
        try fm.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: configuration.workdir, withIntermediateDirectories: true)
        try fm.createDirectory(
            atPath: configuration.runtimeDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configuration.runtimeDirectory)

        let hostID = try resolveHostID()
        let node = try HydrangeadNodeFactory.make(configuration, hostID: hostID)
        lock.withLock {
            self.hostID = hostID
            self.node = node
        }
        await node.start()

        try await toolServer.listen(unixSocketPath: configuration.toolSocketPath)
        let control = HydrangeadControlServer(daemon: self)
        try await control.start(path: configuration.controlSocketPath)
        lock.withLock { self.control = control }
    }

    public func stop() async {
        let (control, node) = lock.withLock { (self.control, self.node) }
        control?.stop()
        await toolServer.stop()
        await node?.stop()
        lock.withLock {
            self.control = nil
            self.node = nil
        }
    }

    /// The host id: the configured one, else the one kept in the state directory (created once).
    func resolveHostID() throws -> String {
        if let configured = configuration.hostID { return configured }
        let path = (configuration.stateDirectory as NSString).appendingPathComponent("host-id")
        if let existing = try? String(contentsOfFile: path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty
        {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        try Data((created + "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        return created
    }

    // MARK: Leases for out-of-process clients

    /// Lease the tool endpoint for a client that is not linked into the daemon (a plugin under
    /// development, the end-to-end check). The permission prompt raises its cards on the session's
    /// broker, where the control socket's approval routes answer them.
    public func leaseForClient(
        session: SessionID, backend: BackendID, placement: WorkspacePlacement = .host
    ) async throws -> ToolEndpointLease {
        let callbacks = ToolEndpointCallbacks(
            permissionPrompt: ToolServerApprovals.permissionPrompt(
                session: session, broker: brokers.broker(for: session), policy: approvalPolicy))
        let lease = try await toolServer.lease(
            ToolEndpointRequest(
                sessionID: session, backend: backend, placement: placement,
                grants: PlatformToolGrants(), extensions: RunExtensions()),
            callbacks: callbacks)
        await sessions.begin(session, backend: backend)
        return lease
    }

    /// Release a client lease by token; the session is finished once it holds no lease.
    public func releaseClientLease(token: String) async -> Bool {
        guard let session = await toolServer.session(forToken: token) else { return false }
        await toolServer.endSession(session)
        await brokers.end(session, reason: "The lease was released.")
        await sessions.finish(session)
        return true
    }
}
