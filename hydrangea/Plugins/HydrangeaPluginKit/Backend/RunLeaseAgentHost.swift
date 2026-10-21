import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

extension AgentBackendHost {
    /// Retain this host's provider policy and credentials while confining every launch to the
    /// admitted guest and every approval/tool call to the lease owner.
    public func leasingRun(session: SessionID, backend: BackendID,
                           workspaces: any HydrangeaWorkspaceExecPort,
                           endpoint: any HydrangeaToolEndpointPort,
                           peer: RunLeasePeer) -> AgentBackendHost {
        let approvals = RunLeaseApprovalProxy(peer: peer)
        let scoped = runtime.map { RunLeaseRuntimeHost(base: $0, workspaces: workspaces,
                                                       toolEndpoint: endpoint, broker: approvals) }
        return AgentBackendHost(runtime: scoped,
            hostRuns: RunLeaseHostLauncher(workspaces: workspaces, session: session,
                                          backend: backend, credentials: credentials),
            approvals: approvals, log: log, policy: policy, toolEndpoint: { endpoint },
            workspaces: { _ in workspaces }, editGate: editGate, approvalPolicy: approvalPolicy)
    }
}

private struct RunLeaseRuntimeHost: HydrangeaRuntimeHost {
    let base: any HydrangeaRuntimeHost
    let workspaces: any HydrangeaWorkspaceExecPort
    let toolEndpoint: any HydrangeaToolEndpointPort
    let broker: any HydrangeaApprovalBroker
    func approvals(for session: SessionID) -> any HydrangeaApprovalBroker { broker }
    var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
    var credentials: any HydrangeaCredentialPort { base.credentials }
    var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
    var editGate: (any HydrangeaEditGatePort)? { base.editGate }
}

private struct RunLeaseHostLauncher: AgentHostRunLauncher {
    let workspaces: any HydrangeaWorkspaceExecPort
    let session: SessionID
    let backend: BackendID
    let credentials: (any HydrangeaCredentialPort)?
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle {
        let prepared = try await workspaces.prepare(.host, session: session, endpoint: nil)
        let credentialEnv = try await credentials?.agentEnvironment(for: backend, placement: .host) ?? [:]
        return try await workspaces.launch(ProcessSpec(
            executable: spec.executable, args: spec.args, cwd: spec.cwd,
            env: credentialEnv.merging(spec.env) { _, explicit in explicit },
            stdinMode: spec.stdinMode, removeFromEnvironment: spec.removeFromEnvironment),
            in: prepared, as: nil)
    }
}
