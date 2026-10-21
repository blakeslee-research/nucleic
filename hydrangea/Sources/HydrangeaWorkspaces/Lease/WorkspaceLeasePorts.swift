import Foundation
import HydrangeaProtocol

// The cross-host lease ports (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §4). Declared here with the
// lease model so the node (grantor service P3, borrower client P4) and the workspace runtime
// (`WorkspaceLeaseServer`, `MeshWorkspaceExecProvider`, P6) meet on one vocabulary; nothing in this
// target implements them.

/// What the grantor's host makes of a portable request: a real workspace spec (its own image cache,
/// storage roots and mounts, the session's lane checkout mounted at the worktree's guest path) and
/// the architecture the guest will run at.
public struct WorkspaceLeaseResolution: Sendable {
    public let spec: WorkspaceSpec
    public let architecture: String
    public let emulated: Bool
    /// The owner's worktree path as mounted in the guest; nil without a worktree.
    public let guestWorktreePath: String?

    public init(
        spec: WorkspaceSpec, architecture: String, emulated: Bool = false,
        guestWorktreePath: String? = nil
    ) {
        self.spec = spec
        self.architecture = architecture
        self.emulated = emulated
        self.guestWorktreePath = guestWorktreePath
    }
}

/// A refusal raised while serving an offer, carried to the borrower as a `refuse` event.
public struct WorkspaceLeaseRefusalError: Error, Sendable, Equatable {
    public let reason: WorkspaceLeaseRefusal
    public let detail: String?

    public init(_ reason: WorkspaceLeaseRefusal, detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }
}

/// Host port: portable spec → real workspace. The embedding host supplies its provisioner, images
/// and the lease root its lane checkouts live under.
public protocol WorkspaceLeaseSpecResolver: Sendable {
    /// - Throws: ``WorkspaceLeaseRefusalError`` (`unsupportedClass`, `unsupportedArchitecture`,
    ///   `servingDisabled`, ...) for a request this host will not serve.
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution
}

/// The grantor's side over its local providers: what the node's grantor service drives for each
/// admitted offer and command. `WorkspaceLeaseServer` (HydrangeaWorkspaceRuntime, P6) implements it
/// over the host's exec providers and a ``WorkspaceLeaseSpecResolver``.
public protocol WorkspaceLeaseServing: Sendable {
    /// Classes this host lends, published as `EnvironmentClassCapacity.leasable`.
    var leasableClasses: Set<WorkspaceClass> { get async }
    /// Resolve and acquire a workspace for an admitted offer. For an adoption, `adopting` is the
    /// prior lease's provider hold on the same guest.
    ///
    /// - Throws: ``WorkspaceLeaseRefusalError`` to refuse the offer.
    func acquire(_ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?) async throws
        -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution)
    /// Run one command in a held workspace.
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle
    /// P11 backend run. Ordinary commands never enter this port.
    func run(_ request: LeaseRunRequest, in lease: WorkspaceLease) async throws -> any ProcessHandle
    /// Release a provider hold. Idempotent.
    func release(_ lease: WorkspaceLease) async
    /// The prepared-checkout seam (C5 P8): the grantor's lane checkout for a worktree lease's
    /// session has completed its first reset, so a workspace whose acquisition was deferred to the
    /// first command can be acquired now, with the checkout mounted, before any command arrives.
    /// Best effort and idempotent: a failure leaves the first command to acquire (and report) as
    /// before. The default does nothing.
    func prepare(_ lease: WorkspaceLease) async
}

public extension WorkspaceLeaseServing {
    func prepare(_ lease: WorkspaceLease) async {}
    func run(_ request: LeaseRunRequest, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        throw WorkspaceLeaseRefusalError(.workspaceFailed, detail: "Run leases are not served")
    }
}

/// What the borrower's client reports about its leases.
public enum WorkspaceLeaseClientEvent: Sendable, Equatable {
    case lost(MeshWorkspaceLease, WorkspaceLeaseLoss)
}

/// The borrower's side: what `MeshWorkspaceExecProvider` (P6) drives. The node's borrower client
/// `HydrangeaNode.workspaceLeases` (P4) implements it over one channel per grantor.
public protocol WorkspaceLeaseClient: Sendable {
    /// Offer to `grantorDeviceID` and wait for the answer.
    ///
    /// - Throws: ``WorkspaceLeaseRefusalError`` when refused, so the caller tries the next candidate.
    func offer(_ offer: WorkspaceLeaseOffer, to grantorDeviceID: String) async throws
        -> MeshWorkspaceLease
    /// Run a command; the handle's streams carry the grantor's output, deduplicated and in order.
    func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle
    /// Release a lease. Idempotent.
    func release(_ leaseID: UUID) async
    /// Losses, for the attachments' `onLost`.
    func events() -> AsyncStream<WorkspaceLeaseClientEvent>
}
