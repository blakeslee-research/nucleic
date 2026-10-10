import Foundation
import HydrangeaProtocol

/// Everything a backend may ask of the process that hosts it (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3). An app, a headless daemon and a test each implement it; a backend reaches the host's
/// approvals, credentials, workspaces, tool endpoint, process supervision and lock arbitration only
/// through these ports, never through the host's concrete services.
///
/// Port discipline, shared by every concern below:
/// - Every protocol is `Sendable`, every effectful requirement is `async`, and no requirement is
///   `@MainActor`; an adapter over main-actor state hops itself.
/// - Protocols are not actor-constrained, so actors, final classes and structs can all conform.
/// - Callbacks are `@Sendable` closures, never delegate references, so a backend cannot retain the
///   host.
/// - No requirement throws for a policy outcome: a denied call is a value (`.deny`). `throws` means
///   only "the service is unavailable" (spawn failed, endpoint down), which a backend maps to
///   `BackendError.spawnFailed`.
/// - Cancelling a task that waits on an approval does not resolve the approval; it ends only
///   through `resolve` or `cancelOutstanding`.
public protocol HydrangeaRuntimeHost: Sendable {
    /// Per-session approval broker. One broker per backend instance is the expected shape.
    func approvals(for session: SessionID) -> any HydrangeaApprovalBroker
    var approvalPolicy: any HydrangeaApprovalPolicy { get }
    var credentials: any HydrangeaCredentialPort { get }
    var workspaces: any HydrangeaWorkspaceExecPort { get }
    var toolEndpoint: any HydrangeaToolEndpointPort { get }
    var supervision: any HydrangeaProcessSupervisionPort { get }
    /// Lock arbitration and observation. `nil` = the host runs no lock system (tests, hosts
    /// without one); a backend then lets every edit through.
    var editGate: (any HydrangeaEditGatePort)? { get }
    // Step boundaries are not a host concern: per the 2026-10-09 owner decision they travel as
    // capability-gated `AgentEvent` kinds (A4), so there is deliberately no step sink here.
}
