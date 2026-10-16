import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl

/// `hydrangead`, composed (platform plan D1, slices 1-2; hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md).
///
/// - A ``HydrangeadWorkspaceHost`` built from the configuration, its delegate over the daemon's
///   ``HydrangeadSessionTable``, no gate.
/// - The SDK ``ToolEndpointServer`` on the configured Unix socket (and loopback once a host-placed
///   lease needs it), with a ``ToolServerEndpointBinder`` over it.
/// - A ``WorkspaceExecAdapter`` with only the host launcher: shell-only until L2/K2.
/// - A ``HydrangeadRuntimeHost`` tying the ports together for plugin backends, and the
///   ``HydrangeadPluginRegistry`` (every backend not installed until A2 P9).
/// - A headless `HydrangeaNode` with the ``HydrangeadNodeControl`` scope, built and started by
///   ``start()``.
/// - The ``HydrangeadSessionController`` behind starts and input from the control socket and peers.
/// - The local control socket, API v1 (``HydrangeadControlEndpoint``), and the slice-1 v0 socket
///   only when `control.legacyV0` asks for it (``HydrangeadControlServer``).
public final class HydrangeadDaemon: @unchecked Sendable {
    public static let version = "hydrangead 0.2.0 (D1 slice 2, shell-only)"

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
    public let sessionController: HydrangeadSessionController
    public let pairing: HydrangeadPairingRequests
    /// Where the control socket learns its peers (the kernel, unless a test substitutes one).
    public let peerCredentials: any HydrangeadPeerCredentialSource

    private let lock = NSLock()
    private var node: HydrangeaNode?
    private var control: HydrangeadControlEndpoint?
    private var legacyControl: HydrangeadControlServer?
    private var hostID: String?

    public init(
        configuration: HydrangeadConfiguration, configurationPath: String? = nil,
        plugins: HydrangeadPluginRegistry = HydrangeadPluginRegistry(),
        tokenSource: (@Sendable () -> String)? = nil,
        peerCredentials: any HydrangeadPeerCredentialSource = HydrangeadSystemPeerCredentials()
    ) {
        self.configuration = configuration
        self.configurationPath = configurationPath
        self.peerCredentials = peerCredentials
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
        self.sessionController = HydrangeadSessionController(
            sessions: sessions, plugins: plugins, brokers: brokers, toolServer: server)
        self.pairing = HydrangeadPairingRequests()
        self.nodeControl = HydrangeadNodeControl(
            pairing: pairing, brokers: brokers, controller: sessionController,
            defaultBackend: configuration.sessions.defaultBackend)
    }

    /// The node's control scope (what a paired peer may make this host do).
    let nodeControl: HydrangeadNodeControl

    /// What `--check` prints.
    public func check() async -> HydrangeadCheckReport {
        await HydrangeadCheckReport.probe(
            configuration: configuration, path: configurationPath, plugins: plugins,
            hostInUse: await sessions.activeCount)
    }

    /// The node, once started.
    public var startedNode: HydrangeaNode? { lock.withLock { node } }

    /// The host id, once started.
    public var hostIdentifier: String? { lock.withLock { hostID } }

    /// The node, or `nodeUnavailable` before ``start()``.
    func requireNode() throws -> HydrangeaNode {
        guard let node = startedNode else {
            throw ControlError(code: .nodeUnavailable, message: "the node is not running")
        }
        return node
    }

    /// Create the directories, build and start the node, and open the tool endpoint and control
    /// sockets.
    public func start() async throws {
        let fm = FileManager.default
        try fm.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: configuration.workdir, withIntermediateDirectories: true)
        // The runtime directory is the daemon's alone unless a group may use the control socket,
        // which then needs to traverse it (0710) but not list or write it.
        let authorizer = try HydrangeadControlAuthorizer.system(
            allowedGroups: configuration.control.allowedGroups)
        let controlGroup = try configuration.control.allowedGroups.first.map {
            try HydrangeadControlAuthorizer.resolveGroup($0)
        }
        let runtimeMode: Int = controlGroup == nil ? 0o700 : 0o710
        try fm.createDirectory(
            atPath: configuration.runtimeDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: runtimeMode])
        var runtimeAttributes: [FileAttributeKey: Any] = [.posixPermissions: runtimeMode]
        if let controlGroup { runtimeAttributes[.groupOwnerAccountID] = NSNumber(value: controlGroup) }
        try fm.setAttributes(runtimeAttributes, ofItemAtPath: configuration.runtimeDirectory)

        let hostID = try resolveHostID()
        let node = try HydrangeadNodeFactory.make(configuration, hostID: hostID, control: nodeControl)
        lock.withLock {
            self.hostID = hostID
            self.node = node
        }
        await node.start()

        try await toolServer.listen(unixSocketPath: configuration.toolSocketPath)
        let control = HydrangeadControlEndpoint(daemon: self)
        try control.start(
            path: configuration.controlSocketPath, authorizer: authorizer,
            credentials: peerCredentials, group: controlGroup)
        lock.withLock { self.control = control }
        if configuration.control.legacyV0 {
            let legacy = HydrangeadControlServer(daemon: self)
            try await legacy.start(path: configuration.legacyControlSocketPath)
            lock.withLock { self.legacyControl = legacy }
        }
    }

    public func stop() async {
        let (control, legacy, node) = lock.withLock { (self.control, self.legacyControl, self.node) }
        control?.stop()
        legacy?.stop()
        await toolServer.stop()
        await node?.stop()
        lock.withLock {
            self.control = nil
            self.legacyControl = nil
            self.node = nil
        }
    }

    /// What the control socket's `status` answers.
    func controlStatus() async -> ControlStatus {
        let report = await check()
        let node = startedNode
        let server = await node?.diagnostics.serverSnapshot()
        let client = await node?.diagnostics.clientSnapshot()
        var problems: [String] = []
        if let node {
            let durability = await node.diagnostics.durabilitySnapshot()
            for (scope, failure) in [
                ("server", server?.lastError), ("client", client?.lastError),
                ("durability", durability.lastError),
            ] {
                if let failure { problems.append("\(scope): \(failure.code.rawValue): \(failure.message)") }
            }
            for gate in await node.diagnostics.persistenceStatuses() where gate.failure != nil {
                problems.append(
                    "persistence \(gate.source.rawValue): \(gate.state.rawValue): "
                        + String(describing: gate.failure!))
            }
        }
        return ControlStatus(
            daemon: Self.version, hostID: hostIdentifier ?? "", hostName: configuration.hostName,
            rung: report.ladder.chosen, activeLeases: await toolServer.activeLeaseCount,
            activeSessions: await sessions.activeCount,
            plugins: plugins.report.map { id, availability in
                switch availability {
                case .installed: return ControlPlugin(backend: id, availability: .installed)
                case .notInstalled: return ControlPlugin(backend: id, availability: .notInstalled)
                }
            },
            node: ControlNodeStatus(
                running: node != nil, profile: "headless", kind: configuration.node.kind,
                transports: configuration.node.transports.map(\.rawValue).sorted(),
                server: server?.state.rawValue ?? "off", client: client?.state.rawValue ?? "off",
                pairingWindowOpen: server?.pairingWindow != nil,
                pendingPairings: await pairing.count,
                pairedDevices: server?.pairedDevices.count ?? 0, problems: problems))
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
        await sessionController.leaseEnded(session)
        return true
    }
}
