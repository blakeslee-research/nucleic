import Foundation

/// Nucleic's `HydrangeaRuntimeHost` (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §3): the app's services
/// aggregated behind the six concern ports. It holds the very instances the backend factory hands each
/// backend, so a backend that reaches a concern through the host reaches the service the app already
/// runs; the ports are views, not copies.
///
/// A struct of references, so copies share state: a lease taken through one read of `toolEndpoint` is
/// released through another, and every read of `approvals(for:)` for a session reaches the same broker.
/// The app and the headless entry point build one (``AppStore/makeRuntimeHost(containerManager:claudeCredentialBroker:codexSubscriptionPlanProvider:conflictCoordinator:approvalServers:)``)
/// over the factory's shared registry and hand it to both `AppStore` and each backend (platform plan A2).
public struct NucleicRuntimeHost: HydrangeaRuntimeHost {
    /// The per-session brokers; `approvals(for:)` reads through it.
    public let approvalBrokers: NucleicApprovalBrokers
    /// The approval-server registry the tool endpoint leases from.
    public let approvalServers: ApprovalServerRegistry
    /// The concrete adapters, for tests and for the app to reach the one service it owns.
    public let toolEndpointAdapter: NucleicToolEndpoint
    public let workspaceExecAdapter: NucleicWorkspaceExec
    public let supervisionAdapter: NucleicProcessSupervision
    private let policy: NucleicApprovalPolicyAdapter
    private let credentialPort: NucleicCredentialPort
    private let gate: ConflictCoordinator?

    public init(
        approvalBrokers: NucleicApprovalBrokers = NucleicApprovalBrokers(),
        approvalServers: ApprovalServerRegistry = ApprovalServerRegistry(),
        containerManager: ContainerManager?,
        credentials: NucleicCredentialPort,
        supervision: NucleicProcessSupervision = NucleicProcessSupervision(),
        processHost: ProcessHost = ProcessHost(),
        conflictCoordinator: ConflictCoordinator?,
        macVMManager: MacVMManager? = nil
    ) {
        self.approvalBrokers = approvalBrokers
        self.approvalServers = approvalServers
        // The endpoint registers the platform tools (host_exec, the VM tools, linux_container,
        // copy_artifact, nucleic_monitor) over the very services this host already holds; a VM tool is
        // advertised only when a macOS-VM manager is wired, a container tool only with a container
        // manager.
        let endpoint = NucleicToolEndpoint(
            registry: approvalServers,
            platform: NucleicToolEndpoint.PlatformServices(
                processHost: processHost, containerManager: containerManager,
                macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
                brokers: approvalBrokers))
        self.toolEndpointAdapter = endpoint
        // The `.vm` placement goes through the workspace host over the same VM manager (A2 P6).
        self.workspaceExecAdapter = NucleicWorkspaceExec(
            processHost: processHost, containerManager: containerManager, endpoint: endpoint,
            macVMManager: macVMManager)
        self.supervisionAdapter = supervision
        self.policy = NucleicApprovalPolicyAdapter()
        self.credentialPort = credentials
        self.gate = conflictCoordinator
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        approvalBrokers.broker(for: session)
    }
    public var approvalPolicy: any HydrangeaApprovalPolicy { policy }
    public var credentials: any HydrangeaCredentialPort { credentialPort }
    public var workspaces: any HydrangeaWorkspaceExecPort { workspaceExecAdapter }
    public var toolEndpoint: any HydrangeaToolEndpointPort { toolEndpointAdapter }
    public var supervision: any HydrangeaProcessSupervisionPort { supervisionAdapter }
    /// `nil` when the host runs no lock system (tests, headless without a coordinator).
    public var editGate: (any HydrangeaEditGatePort)? { gate }
}
