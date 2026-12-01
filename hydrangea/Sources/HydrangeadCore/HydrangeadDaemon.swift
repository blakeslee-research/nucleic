import Foundation
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
#if os(Linux)
import HydrangeaWorkspacesLinux
#endif

/// `hydrangead`, composed (platform plan D1, slices 1-3; hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md).
///
/// - A ``HydrangeadWorkspaceHost`` built from the configuration, its delegate over the daemon's
///   ``HydrangeadSessionTable``, and (on Linux) a daemon-owned `HydrangeaGateCoordinator`.
/// - The SDK ``ToolEndpointServer`` on the configured Unix socket (and loopback once a host-placed
///   lease needs it), with a ``ToolServerEndpointBinder`` over it.
/// - A ``WorkspaceExecAdapter`` with the host launcher and, when the ladder takes rung 2 (a
///   hydrangeaOS host kernel with the gate, the daemon as uid 0 in the kernel's writer cgroup,
///   `crun` installed), a ``HydrangeadContainerExecProvider`` over K2's host-kernel engine.
///   Everywhere else the daemon is shell-only and runs as any user.
/// - A ``HydrangeadRuntimeHost`` tying the ports together for plugin backends (slice 4b), the
///   ``HydrangeadBackendHostFactory`` over it, and the ``HydrangeadPluginRegistry`` linking the four
///   plugins with a per-session constructor each.
/// - A headless `HydrangeaNode` with the ``HydrangeadNodeControl`` scope, built and started by
///   ``start()``.
/// - The ``HydrangeadSessionController`` behind starts and input from the control socket and peers.
/// - The local control socket, API v1 (``HydrangeadControlEndpoint``), and the slice-1 v0 socket
///   only when `control.legacyV0` asks for it (``HydrangeadControlServer``).
public final class HydrangeadDaemon: @unchecked Sendable {
    public static let version = "hydrangead 0.4.0 (D1 slice 7, packaging)"

    public let configuration: HydrangeadConfiguration
    public let configurationPath: String?
    public let sessions: HydrangeadSessionTable
    public let workspaceHost: HydrangeadWorkspaceHost
    public let brokers: HydrangeadApprovalBrokers
    public let approvalPolicy: HydrangeadApprovalPolicy
    public let toolServer: ToolEndpointServer
    public let binder: ToolServerEndpointBinder
    public let workspaces: WorkspaceExecAdapter
    /// The gate coordinator that binds container execs to their sessions and relays the kernel's
    /// events (Linux; `nil` elsewhere).
    public let gate: HydrangeaGateCoordinator?
    /// The container provider, present only when the ladder took rung 2.
    public let containerProvider: HydrangeadContainerExecProvider?
    #if os(Linux)
    public let hostKernel: HydrangeadHostKernel
    #endif
    public let runtimeHost: HydrangeadRuntimeHost
    /// The stored provider logins and their refresh (D1 slice 5b): what the credential port serves
    /// the OAuth kinds from.
    public let oauthCredentials: HydrangeadOAuthCredentials
    /// What a plugin backend is built from: the runtime host, the host-run launcher, a log sink and
    /// the host policy.
    public let backendHostFactory: HydrangeadBackendHostFactory
    public let plugins: HydrangeadPluginRegistry
    /// What this daemon lends to the mesh (`leases`): nil for a default configuration, and for one
    /// that names classes this host has no container provider for.
    public let leaseLending: HydrangeadLeaseLending?
    public let sessionController: HydrangeadSessionController
    public let pairing: HydrangeadPairingRequests
    /// Where the control socket learns its peers (the kernel, unless a test substitutes one).
    public let peerCredentials: any HydrangeadPeerCredentialSource

    private let lock = NSLock()
    private var node: HydrangeaNode?
    private var control: HydrangeadControlEndpoint?
    private var legacyControl: HydrangeadControlServer?
    private var hostID: String?
    /// The kind resolved at start (nil before): what the node advertises and `--check` reports.
    private var kindResolution: HydrangeadNodeKindResolution?
    private var gateEvents: Task<Void, Never>?
    private let gateEventCounter = HydrangeadEventCounter()
    private var nodeEventDrain: Task<Void, Never>?
    private let nodeEventCounter = HydrangeadEventCounter()
    /// The node's mesh view (node tenancy T4), what the `mesh*` control verbs read through: built
    /// after the node starts, ended by ``stop()``. Read it through ``meshView``.
    private var meshViewStorage: HydrangeaNodeView?

    public init(
        configuration: HydrangeadConfiguration, configurationPath: String? = nil,
        plugins: HydrangeadPluginRegistry? = nil,
        tokenSource: (@Sendable () -> String)? = nil,
        peerCredentials: any HydrangeadPeerCredentialSource = HydrangeadSystemPeerCredentials()
    ) {
        self.configuration = configuration
        self.configurationPath = configurationPath
        self.peerCredentials = peerCredentials
        let sessions = HydrangeadSessionTable()
        self.sessions = sessions
        #if os(Linux)
        let host = HydrangeadWorkspaceHost(
            configuration: configuration, sessions: sessions,
            guestContract: HydrangeadHostKernel.guestContract(configuration.workspaces),
            gated: true,
            gateLog: HydrangeaGateLog { level, message in
                if level == .notice || level == .error {
                    FileHandle.standardError.write(Data("hydrangead: gate: \(message)\n".utf8))
                }
            })
        #else
        let host = HydrangeadWorkspaceHost(configuration: configuration, sessions: sessions)
        #endif
        self.workspaceHost = host
        self.gate = host.gate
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
            guestBridgePort: configuration.workspaces.controlBridgePort,
            approvals: { brokers.broker(for: $0) }, approvalPolicy: policy)
        if let tokenSource { serverConfiguration.tokenSource = tokenSource }
        let server = ToolEndpointServer(configuration: serverConfiguration)
        self.toolServer = server
        let binder = ToolServerEndpointBinder(server: server)
        self.binder = binder
        let workdir = configuration.workdir
        var providers = WorkspaceExecAdapter.Providers()
        var containerProvider: HydrangeadContainerExecProvider?
        #if os(Linux)
        let hostKernel = HydrangeadHostKernel(configuration: configuration, execGate: host.gate)
        self.hostKernel = hostKernel
        // The ladder is read once: a daemon that starts on shell-only stays there until restarted.
        if hostKernel.probe.report().rung == .hostKernel {
            let provider = HydrangeadContainerExecProvider(
                engine: hostKernel.engine,
                gateAttachment: host.gateAttachment(for: hostKernel.engine))
            containerProvider = provider
            providers.containers = provider
            host.adopt(containers: hostKernel.engine, provider: provider)
        }
        #endif
        self.containerProvider = containerProvider
        let hostLauncher = HydrangeadHostLauncher()
        let workspaces = WorkspaceExecAdapter(
            launcher: hostLauncher, providers: providers, binder: binder,
            hostWorkdir: { workdir })
        self.workspaces = workspaces
        let oauth = configuration.makeOAuthCredentials()
        self.oauthCredentials = oauth
        let runtimeHost = HydrangeadRuntimeHost(
            brokers: brokers, approvalPolicy: policy,
            credentials: HydrangeadCredentialPort(
                directory: configuration.secretsDirectory, oauth: oauth),
            workspaces: workspaces, toolEndpoint: server,
            supervision: HydrangeadProcessSupervision())
        self.runtimeHost = runtimeHost
        let hostFactory = HydrangeadBackendHostFactory(
            runtime: runtimeHost, hostRuns: hostLauncher, log: HydrangeadLogSink(),
            endpointServerName: endpoint.serverName)
        self.backendHostFactory = hostFactory
        let plugins =
            plugins
            ?? HydrangeadPluginRegistry(
                host: hostFactory, settings: configuration.plugins, log: HydrangeadLogSink())
        self.plugins = plugins
        // Lending is opt-in (`leases.serve`); the lease server rides the container provider, so a
        // daemon on the shell-only rung lends nothing however it is configured.
        self.leaseLending = HydrangeadLeaseLending.compose(
            configuration: configuration, containers: containerProvider)
        // On rung 2 a session's agent runs in the session's container; its removal at stop goes
        // through the workspace host, which drives the engine the provider serves. A Codex or Grok
        // session's container mounts that session's own copy of the login's home.
        var placement: HydrangeadSessionPlacement?
        var teardown: (@Sendable (SessionID) async -> Void)?
        if containerProvider != nil {
            placement = HydrangeadSessionPlacement(
                configuration: configuration,
                credentialHome: { [oauth] kind, session in await oauth.home(for: kind, session: session) },
                discardCredentialHomes: { [oauth] session in oauth.discardHomes(of: session) })
            teardown = { [host] id in
                _ = await host.teardown(owner: id, in: .containers, waitForActive: true)
            }
        }
        self.sessionController = HydrangeadSessionController(
            sessions: sessions, plugins: plugins, brokers: brokers, toolServer: server,
            maxUnavailable: configuration.sessions.maxUnavailable, workdir: workdir,
            eventBacklog: configuration.sessions.eventBacklog,
            store: HydrangeadSessionStore(
                directory: configuration.sessionsDirectory,
                backlog: configuration.sessions.eventBacklog),
            placement: placement, teardown: teardown)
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
            hostInUse: await sessions.activeCount, nodeKind: resolvedNodeKind)
    }

    /// The kind this daemon advertises and why: what ``start()`` resolved, or, before start, what
    /// it would resolve now (nothing is written).
    public var resolvedNodeKind: HydrangeadNodeKindResolution {
        lock.withLock { kindResolution } ?? HydrangeadNodeKindResolution.resolve(configuration)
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

    /// The node's mesh view (node tenancy T4), once the node started and until ``stop()``.
    var meshView: HydrangeaNodeView? { lock.withLock { meshViewStorage } }

    /// The mesh view, or `nodeUnavailable` when there is none: the control socket opens after the
    /// view is built, so a request meets none only while ``stop()`` runs. (Over the socket
    /// `nodeUnavailable` otherwise means a remote host is not connected, which the view layer
    /// reports as `hostNotConnected`.)
    func requireMeshView() throws -> HydrangeaNodeView {
        guard let view = meshView else {
            throw ControlError(code: .nodeUnavailable, message: "the node is not running")
        }
        return view
    }

    /// Create the directories, build and start the node, and open the tool endpoint and control
    /// sockets.
    public func start() async throws {
        // A configuration built in code skips `load`, which is where a file is validated; refuse it
        // here, before anything is created or claimed.
        try configuration.validate()
        let fm = FileManager.default
        // A socket path past `sun_path` would fail to bind with a bare EINVAL; say why up front.
        if let problem = configuration.socketPathProblems.first {
            throw HydrangeadStartError.socketPathTooLong(problem)
        }
        try fm.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        // The store-root claim (node tenancy §3.11, T0), before anything below the state
        // directory is read or written: a second node on this root fails here, naming the holder.
        // Held for the process's lifetime; the node's own rooted runtime reuses it.
        let storeClaim = try HydrangeaStoreRootLock.claimForProcess(
            storeRoot: configuration.nodeStoreRoot,
            holder: .current(program: "hydrangead", version: Self.version))
        // The advertised kind (node tenancy T2): resolved under the claim and BEFORE the node is
        // built, because the node's persistence creates the identity and an identity that
        // already exists is what keeps `cloud` for an install with no `node.kind`. A brand-new
        // state directory has none yet, so it resolves to the default.
        let kindResolution = HydrangeadNodeKindResolution.resolve(configuration)
        for line in kindResolution.startLogLines {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        try kindResolution.record(stateDirectory: configuration.stateDirectory)
        lock.withLock { self.kindResolution = kindResolution }
        // The host id is resolved under the claim (two openers can no longer both create one),
        // and a root last claimed under another host id is another node's store (§3.11).
        let hostID = try resolveHostID()
        try storeClaim.recordHostID(hostID)
        try fm.createDirectory(atPath: configuration.workdir, withIntermediateDirectories: true)
        // The host git cap shared with the app and other same-user hosts, when configured on.
        if let directory = configuration.hostGitCapDirectory {
            HydrangeaHostGitCap.configureShared(
                HydrangeaHostGitCap(directory: directory, limit: configuration.git.hostCapLimit))
        }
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

        // Sessions an earlier run stored come back before anything can ask about them.
        await sessionController.rehydrate()

        // Provider logins are refreshed once now (a daemon that was down past a token's life) and
        // then on the configured interval; a run also refreshes the login it is about to use.
        let oauth = oauthCredentials
        Task { await oauth.refreshAll() }
        await oauth.startTimer(interval: configuration.credentials.refreshCheckSeconds)

        // Run leases install their backend factory before the node can admit one.
        try await leaseLending?.install(host: backendHostFactory, settings: configuration.plugins)

        let node = try HydrangeadNodeFactory.make(
            configuration.applying(kindResolution), hostID: hostID, control: nodeControl,
            sessions: sessionController,
            credentials: HydrangeadCredentialDelegate(
                store: configuration.credentialStore, oauth: oauth, deviceID: hostID),
            workspaceLeases: leaseLending?.server, leaseServing: leaseLending?.classes ?? [])
        lock.withLock {
            self.hostID = hostID
            self.node = node
        }
        // Before `node.start()`: the stream buffers without bound until something reads it, so the
        // drain is in place before the first event the start itself yields.
        startNodeEventDrain(node)
        await node.start()
        // The mesh view the control socket's `mesh*` verbs read through (node tenancy T4). It
        // never reads `node.events`: the drain above is that stream's one reader.
        let meshView = HydrangeaNodeView(node: node)
        lock.withLock { self.meshViewStorage = meshView }

        if containerProvider != nil, let gate {
            await gate.install(
                HydrangeadGateDelegate(sessions: sessions, defaultWorktree: configuration.workdir))
            startGateEvents(gate)
        }
        try await toolServer.listen(unixSocketPath: configuration.toolSocketPath)
        // The control socket's clients (node tenancy T1): `<stateDirectory>/clients.json`, with the
        // ownership of sessions that no longer exist dropped now that the stored ones are back.
        let clients = HydrangeadClientRegistry.inStateDirectory(
            configuration.stateDirectory, daemonUID: authorizer.daemonUID)
        clients.retainSessions(Set(await sessionController.list().map(\.sessionID)))
        let control = HydrangeadControlEndpoint(daemon: self)
        try control.start(
            path: configuration.controlSocketPath, authorizer: authorizer,
            credentials: peerCredentials, group: controlGroup, clients: clients)
        lock.withLock { self.control = control }
        if configuration.control.legacyV0 {
            let legacy = HydrangeadControlServer(daemon: self)
            try await legacy.start(path: configuration.legacyControlSocketPath)
            lock.withLock { self.legacyControl = legacy }
        }
    }

    /// Drain the gate's event stream (its one consumer is the daemon's), counting what the kernel
    /// reported. A trace sink takes this over when the daemon records traces.
    private func startGateEvents(_ gate: HydrangeaGateCoordinator) {
        let counter = gateEventCounter
        let task = Task {
            guard await gate.claimEventConsumer() else { return }
            for await batch in gate.sink.stream { counter.add(batch.count) }
        }
        lock.withLock { gateEvents = task }
    }

    /// How many kernel gate events the daemon has drained.
    public var gateEventsSeen: Int { gateEventCounter.value }

    /// Read and discard the node's event stream. The stream is unbounded and its one reader is the
    /// macOS app, so in a daemon nothing else would ever empty it: every peer snapshot and client
    /// diagnostics event would stay buffered for the life of the process. Nothing is logged per event.
    private func startNodeEventDrain(_ node: HydrangeaNode) {
        let counter = nodeEventCounter
        let stream = node.events
        let task = Task {
            for await _ in stream { counter.add(1) }
        }
        lock.withLock { nodeEventDrain = task }
    }

    /// How many node events the daemon has drained and discarded.
    var nodeEventsDrained: Int { nodeEventCounter.value }

    /// Whether the node-event drain task exists (it is dropped by ``stop()``).
    var nodeEventDrainRunning: Bool { lock.withLock { nodeEventDrain != nil } }

    public func stop() async {
        let (control, legacy, node) = lock.withLock { (self.control, self.legacyControl, self.node) }
        control?.stop()
        legacy?.stop()
        // The mesh view ends every follow and wakes every parked `mesh*` read (node tenancy T4).
        let view = lock.withLock { () -> HydrangeaNodeView? in
            defer { meshViewStorage = nil }
            return meshViewStorage
        }
        await view?.stop()
        // The agents the daemon runs end with it, and their logs close for any reader still parked.
        await sessionController.stopAll()
        // Containers do not outlive the daemon that gates them: their subjects would stay
        // registered in the kernel with nobody to unbind them.
        #if os(Linux)
        if containerProvider != nil { await hostKernel.engine.stopAllForRelocation() }
        #endif
        lock.withLock { gateEvents }?.cancel()
        await oauthCredentials.stopTimer()
        await toolServer.stop()
        await node?.stop()
        // After the node stops, so the events its stop yields are still drained.
        lock.withLock { () -> Task<Void, Never>? in
            defer { nodeEventDrain = nil }
            return nodeEventDrain
        }?.cancel()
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
        for login in report.credentials.logins where login.needsLogin {
            problems.append("credentials \(login.name): \(login.summary)")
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
                running: node != nil, profile: "headless", kind: resolvedNodeKind.kind,
                transports: configuration.node.transports.map(\.rawValue).sorted(),
                server: server?.state.rawValue ?? "off", client: client?.state.rawValue ?? "off",
                pairingWindowOpen: server?.pairingWindow != nil,
                pendingPairings: await pairing.count,
                pairedDevices: server?.pairedDevices.count ?? 0, problems: problems),
            rungBlocker: report.hostKernelBlocker)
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

/// The daemon's workspace lending (C5, brief C3): a `WorkspaceLeaseServer` over its container
/// provider, resolving offers under the `leases` section, and, when `leases.servesRuns` is set,
/// able to host a borrower's agent run in the lent container.
///
/// Nothing exists unless `leases.serve` names a container class and a provider is present. Classes
/// without a provider here (VMs; containers off the host-kernel rung) are dropped, so the node never
/// advertises a class it would refuse.
public struct HydrangeadLeaseLending: Sendable {
    public let server: WorkspaceLeaseServer
    /// The classes lent: `leases.serve` restricted to the containers this host can provide.
    public let classes: Set<WorkspaceClass>
    public let servesRuns: Bool
    public let guestBridgePort: UInt16
    /// The short directory run leases' relayed control sockets live in: the one the daemon's own
    /// session containers use, under the runtime directory.
    public let socketDirectory: String

    public static func compose(
        configuration: HydrangeadConfiguration, containers: (any WorkspaceExecProvider)?
    ) -> HydrangeadLeaseLending? {
        let classes = Set(configuration.leases.serve.filter(\.isContainer))
        guard !classes.isEmpty, let containers else { return nil }
        let socketDirectory = (configuration.runtimeDirectory as NSString).appendingPathComponent("ws")
        let policy = WorkspaceLeaseServePolicy(classes: classes)
        let base = PolicyWorkspaceLeaseSpecResolver(
            policy: { policy }, hostArchitecture: Self.hostArchitecture,
            defaults: .init(
                containerImage: configuration.workspaces.image,
                containerIdleTimeout: configuration.policy.defaultIdleTimeoutSeconds))
        let servesRuns = configuration.leases.servesRuns
        // Only container classes are served here, so every offer that reaches the wrapper is one a
        // run can use.
        let resolver: any WorkspaceLeaseSpecResolver = servesRuns
            ? RunWorkspaceLeaseSpecResolver(base: base, socketDirectory: socketDirectory) : base
        let server = WorkspaceLeaseServer(
            leasableClasses: classes, resolver: resolver,
            provider: { $0.isContainer ? containers : nil }, checkout: { _ in nil })
        return HydrangeadLeaseLending(
            server: server, classes: classes, servesRuns: servesRuns,
            guestBridgePort: configuration.leases.guestBridgePort
                ?? configuration.workspaces.controlBridgePort,
            socketDirectory: socketDirectory)
    }

    /// Make the socket directory and install the run backend factory when runs are served.
    func install(host: HydrangeadBackendHostFactory, settings: HydrangeadConfiguration.Plugins)
        async throws
    {
        guard servesRuns else { return }
        try FileManager.default.createDirectory(
            atPath: socketDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        await host.configureRunLeases(on: server, settings: settings, guestBridgePort: guestBridgePort)
    }

    /// What this build runs natively, in the spelling leases compare.
    private static var hostArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

/// A counter safe to bump from a task and read from anywhere.
final class HydrangeadEventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func add(_ amount: Int) { lock.withLock { count += amount } }

    var value: Int { lock.withLock { count } }
}

/// Why ``HydrangeadDaemon/start()`` refused before opening anything (node tenancy T0). The
/// store-root claim's own refusal is `HydrangeaStoreRootLockError`.
public enum HydrangeadStartError: Error, Sendable, Equatable, CustomStringConvertible {
    case socketPathTooLong(String)
    /// `<stateDirectory>/node-kind` could not be written (path, reason).
    case nodeKindNotRecorded(String, String)

    public var description: String {
        switch self {
        case .socketPathTooLong(let problem): return problem
        case .nodeKindNotRecorded(let path, let reason):
            return "cannot record the node kind in \(path): \(reason)"
        }
    }
}
