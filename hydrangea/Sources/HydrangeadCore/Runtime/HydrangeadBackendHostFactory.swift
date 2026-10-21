import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// The daemon's host launcher is also what a plugin backend launches host runs with: it spawns with
/// `posix_spawn` and hands the child only its stdio, so an agent CLI that leaves a helper behind (an
/// MCP server, a shell's background job) cannot keep the daemon's exit watch from firing
/// (see ``HydrangeadHostLauncher``).
extension HydrangeadHostLauncher: AgentHostRunLauncher {}

/// What a plugin backend is built from inside `hydrangead` (D1 slice 4b): the daemon's
/// ``HydrangeadRuntimeHost`` (its per-session approval brokers, the SDK tool server as the endpoint
/// and approval server, the credential port over the rooted secrets, the workspace adapter and the
/// process supervision) plus the host-run launcher, a log sink and the host policy.
///
/// It is a `BackendHostFactory`, so anything written against the SDK's factory shape runs on it. A
/// backend is handed an ``AgentBackendHost`` for its own session from ``agentHost(for:)``: the
/// session's broker is the one the control socket's approval verbs list and resolve, so a card a
/// backend raises is a card a control client answers, and a decision a client sends resolves the
/// very broker the backend's `respond` resolves. No adoption seam is needed because the daemon's tool
/// server already raises its cards on that broker.
public struct HydrangeadBackendHostFactory: BackendHostFactory {
    public let runtime: HydrangeadRuntimeHost
    public let hostRuns: any AgentHostRunLauncher
    public let log: any HydrangeaLogSink
    /// The MCP server name the daemon's tools live under: a provider approval that names it is the
    /// host's own gate speaking, and is allowed rather than prompted twice. Claude derives its
    /// permission tool (`mcp__<serverName>__approve`) from the lease, so the tool server must serve
    /// `approve` under the same name.
    public let endpointServerName: String
    /// The client name an agent's handshake reports (Codex app-server, ACP).
    public let clientName: String

    public init(
        runtime: HydrangeadRuntimeHost, hostRuns: any AgentHostRunLauncher,
        log: any HydrangeaLogSink = HydrangeadLogSink(), endpointServerName: String,
        clientName: String = "hydrangead"
    ) {
        self.runtime = runtime
        self.hostRuns = hostRuns
        self.log = log
        self.endpointServerName = endpointServerName
        self.clientName = clientName
    }

    // MARK: HydrangeaRuntimeHost

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        runtime.approvals(for: session)
    }
    public var approvalPolicy: any HydrangeaApprovalPolicy { runtime.approvalPolicy }
    public var credentials: any HydrangeaCredentialPort { runtime.credentials }
    public var workspaces: any HydrangeaWorkspaceExecPort { runtime.workspaces }
    public var toolEndpoint: any HydrangeaToolEndpointPort { runtime.toolEndpoint }
    public var supervision: any HydrangeaProcessSupervisionPort { runtime.supervision }
    public var editGate: (any HydrangeaEditGatePort)? { runtime.editGate }

    // MARK: BackendHostFactory

    /// The SDK's Foundation-based process host. ``agentHost(for:)`` launches host runs through
    /// ``hostRuns`` instead; this is for code written against the factory's own shape.
    public func makeProcessHost() -> AgentProcessHost { AgentProcessHost() }

    // MARK: The backend's host

    /// The host's policy as data: no product policy of its own (no scope guard, no lock system for
    /// ask-time edits, the backends' own wording), the daemon's server and client names, and step
    /// boundaries off (a daemon has no live move to offer yet).
    public var policy: AgentHostPolicy {
        AgentHostPolicy(gatedServerName: endpointServerName, clientName: clientName)
    }

    /// The host a backend built for `session` reaches everything through. Its approval broker is the
    /// session's, shared with the control socket.
    ///
    /// With a `backend`, every process the backend launches carries that backend's credential
    /// environment (D1 slice 5): host runs through ``HydrangeadCredentialHostRuns`` and workspace
    /// launches (a container run) through ``HydrangeadScopedRuntimeHost``'s wrapped port. Without
    /// one, a launch carries only what the backend itself sets.
    public func agentHost(for session: SessionID, backend: BackendID? = nil) -> AgentBackendHost {
        let runtime = self.runtime
        let scoped: any HydrangeaRuntimeHost
        let launcher: any AgentHostRunLauncher
        if let backend {
            scoped = HydrangeadScopedRuntimeHost(base: self, backend: backend)
            launcher = HydrangeadCredentialHostRuns(
                inner: hostRuns, credentials: runtime.credentials, backend: backend)
        } else {
            scoped = self
            launcher = hostRuns
        }
        return AgentBackendHost(
            runtime: scoped, hostRuns: launcher, approvals: approvals(for: session), adoption: nil,
            log: log, policy: policy, toolEndpoint: { runtime.toolEndpoint },
            workspaces: { _ in scoped.workspaces }, editGate: nil,
            approvalPolicy: runtime.approvalPolicy)
    }
}
