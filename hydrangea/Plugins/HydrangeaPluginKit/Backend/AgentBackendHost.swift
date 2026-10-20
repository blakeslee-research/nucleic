import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

// What an agent plugin's backend is built from (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice
// P11b). A backend reaches its host through these values only, so the same backend runs in the app, in
// `hydrangead` and in a test:
//
// - `AgentBackendHost`: the runtime host's ports when one is threaded (approval policy, credentials,
//   workspace exec, the tool endpoint, the edit gate), the embedder's own ports when none is (tests,
//   spikes), the host-run launcher, the backend's own approval broker, the adoption seam, a log sink,
//   and the host's product policy (`AgentHostPolicy`).
// - Each plugin's own host data (`ClaudeHostData` and so on) for what only that provider needs.
//
// A host built from a `BackendHostFactory` (`init(factory:...)`) needs no fallbacks: the factory is the
// runtime host and supplies the process launcher.

/// Launches an agent CLI on the host itself, for a run placed on the host (a container run launches
/// through the workspace port instead). `AgentProcessHost` is one; a host may wrap it in its own
/// environment policy.
public protocol AgentHostRunLauncher: Sendable {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle
}

extension AgentProcessHost: AgentHostRunLauncher {}

/// The adoption seam (A3): before a session's lease, a host whose tool endpoint raises its approval
/// cards on a broker the backend does not own lets the endpoint adopt the backend's own broker for the
/// session (and whatever per-backend tool limits the host keeps beside it), so the cards the leased
/// tools raise are the ones the backend's `respond` resolves. A host whose endpoint already raises the
/// session's cards on the backend's broker supplies none.
public protocol AgentLeaseAdoption: Sendable {
    func adopt(session: SessionID, on endpoint: any HydrangeaToolEndpointPort) async
}

/// A backend's host, resolved: every port a backend reaches comes through here.
public struct AgentBackendHost: Sendable {
    /// The runtime host the backend was handed, or nil for a hostless embedder (tests, spikes), whose
    /// fallbacks below then stand in for its ports.
    public let runtime: (any HydrangeaRuntimeHost)?
    /// Launches a run placed on the host.
    public let hostRuns: any AgentHostRunLauncher
    /// The backend's own approval broker: its `respond` resolves it, and its native gates suspend on it.
    public let approvals: any HydrangeaApprovalBroker
    /// The adoption seam, when the host's endpoint needs it.
    public let adoption: (any AgentLeaseAdoption)?
    /// Where the backend writes its diagnostics.
    public let log: any HydrangeaLogSink
    /// The host's product policy: wording, guards and run scope a plugin never spells.
    public let policy: AgentHostPolicy

    private let fallbackToolEndpoint: @Sendable () -> any HydrangeaToolEndpointPort
    private let fallbackWorkspaces:
        @Sendable (any HydrangeaToolEndpointPort) -> any HydrangeaWorkspaceExecPort
    private let fallbackEditGate: (any HydrangeaEditGatePort)?
    private let fallbackApprovalPolicy: any HydrangeaApprovalPolicy

    /// A backend host. `toolEndpoint`, `workspaces`, `editGate` and `approvalPolicy` are the embedder's
    /// own ports, used only where `runtime` supplies none: the endpoint and workspace port only without
    /// a runtime host (each built at most once per backend, on first use), the edit gate whenever the
    /// runtime host carries no gate, the policy only without a runtime host.
    public init(
        runtime: (any HydrangeaRuntimeHost)?,
        hostRuns: any AgentHostRunLauncher,
        approvals: any HydrangeaApprovalBroker,
        adoption: (any AgentLeaseAdoption)? = nil,
        log: any HydrangeaLogSink = HydrangeaDiscardingLogSink(),
        policy: AgentHostPolicy = AgentHostPolicy(),
        toolEndpoint: @escaping @Sendable () -> any HydrangeaToolEndpointPort,
        workspaces: @escaping @Sendable (any HydrangeaToolEndpointPort) -> any HydrangeaWorkspaceExecPort,
        editGate: (any HydrangeaEditGatePort)? = nil,
        approvalPolicy: any HydrangeaApprovalPolicy
    ) {
        self.runtime = runtime
        self.hostRuns = hostRuns
        self.approvals = approvals
        self.adoption = adoption
        self.log = log
        self.policy = policy
        self.fallbackToolEndpoint = toolEndpoint
        self.fallbackWorkspaces = workspaces
        self.fallbackEditGate = editGate
        self.fallbackApprovalPolicy = approvalPolicy
    }

    /// A backend host over a `BackendHostFactory`: the factory is the runtime host, and its process
    /// host launches host runs. The backend still owns its approval broker (`approvals`); pass the
    /// session's broker from `factory.approvals(for:)` when the backend is built for a known session.
    public init(
        factory: any BackendHostFactory,
        approvals: any HydrangeaApprovalBroker,
        adoption: (any AgentLeaseAdoption)? = nil,
        log: any HydrangeaLogSink = HydrangeaDiscardingLogSink(),
        policy: AgentHostPolicy = AgentHostPolicy()
    ) {
        self.init(
            runtime: factory, hostRuns: factory.makeProcessHost(), approvals: approvals,
            adoption: adoption, log: log, policy: policy,
            toolEndpoint: { factory.toolEndpoint }, workspaces: { _ in factory.workspaces },
            editGate: nil, approvalPolicy: factory.approvalPolicy)
    }

    /// The tool endpoint a run leases from: the runtime host's, else the embedder's own. A backend
    /// resolves it once and keeps it, so the embedder's endpoint is built at most once.
    public func toolEndpoint() -> any HydrangeaToolEndpointPort {
        if let runtime { return runtime.toolEndpoint }
        return fallbackToolEndpoint()
    }

    /// The workspace port a run launches through: the runtime host's, else the embedder's own over
    /// `endpoint` (which binds a container's control socket to the lease's server).
    public func workspaces(endpoint: any HydrangeaToolEndpointPort) -> any HydrangeaWorkspaceExecPort {
        RunWorkspaces.resolved(host: runtime) { fallbackWorkspaces(endpoint) }
    }

    /// The lock system as the SDK port: the runtime host's gate, else the embedder's. `nil` when the
    /// process runs no lock system, which lets every edit through.
    public var editGate: (any HydrangeaEditGatePort)? {
        if let gate = runtime?.editGate { return gate }
        return fallbackEditGate
    }

    /// The approval policy a backend classifies with: the runtime host's, else the embedder's.
    public var approvalPolicy: any HydrangeaApprovalPolicy {
        runtime?.approvalPolicy ?? fallbackApprovalPolicy
    }

    /// The runtime host's credentials, or nil without a runtime host.
    public var credentials: (any HydrangeaCredentialPort)? { runtime?.credentials }
}

extension HydrangeaToolEndpointPort {
    /// Lease the endpoint for `run` on behalf of a backend: the host adopts the backend's broker first
    /// (when it supplies the seam), and the request carries the host's run scope. The backend
    /// contributes only its native gates and the transcript hand-off in `callbacks`.
    public func leaseRun(
        _ run: RunSpec, backend: BackendID, placement: WorkspacePlacement, host: AgentBackendHost,
        callbacks: ToolEndpointCallbacks
    ) async throws -> ToolEndpointLease {
        await host.adoption?.adopt(session: run.sessionID, on: self)
        return try await lease(
            ToolEndpointRequest(
                sessionID: run.sessionID, backend: backend, placement: placement,
                grants: PlatformToolGrants(run), extensions: host.policy.leaseExtensions(run)),
            callbacks: callbacks)
    }
}

extension ContainerSpec {
    /// Host path of the container's relayed control socket (the guest contract's control socket),
    /// through which a run in the container reaches the host's tool endpoint; nil for a container
    /// that runs no control plane.
    public var relayedControlSocketPath: String? {
        relayedSocket(named: WorkspaceGuestContract.controlSocketName)?.hostPath
    }
}

extension EditClearance {
    /// The agent-facing refusal, or `nil` when the edit may proceed. A host's gate parks real lock
    /// contention inside the call, so `.wait` never comes back from it; a gate that does return one is
    /// saying the edit is not clear yet, and a backend cannot retry on the host's behalf, so it is
    /// refused with the gate's note rather than let through unlocked.
    public var agentRefusal: String? {
        switch self {
        case .clear: return nil
        case .wait(let note): return note
        case .deny(let reason): return reason
        }
    }
}
