import Foundation

/// Everything one host's workspace managers and engines are built over that belongs to the product
/// embedding them (C1 plan §5.3, §5.4, slice D5): its naming, its single policy provider, its
/// delegate, its provisioner, its guest contract, and the container ports. A host builds its
/// managers from one value of this, so every manager and engine it runs reads the same policy and
/// reports to the same delegate. The app, the headless entry point and `hostd` share one
/// implementation; `hydrangead` brings its own.
public protocol WorkspaceHost: Sendable {
    /// How this host names its workspaces.
    var naming: WorkspaceNaming { get }

    /// The host's current policy. Managers and engines read it at each decision instead of
    /// capturing it, because a host may change it at any time (the app reads its settings live).
    func currentPolicy() -> WorkspacePolicy

    /// The host's decisions and notifications, shared by every manager it builds.
    var delegate: any WorkspaceHostDelegate { get }

    /// Product steps on a fresh clone and at every start; `nil` for a host with none.
    var provisioner: (any WorkspaceProvisioner)? { get }

    /// The guest ABI of this host's images.
    var guestContract: WorkspaceGuestContract { get }

    /// Where the emergency-replacement quorum's spawn-timeout evidence comes from; `nil` disables
    /// that half of the quorum.
    var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { get }

    /// The kernel-gate attach for containers started on `engine`; `nil` when this host runs no gate
    /// on that engine.
    func gateAttachment(for engine: any ContainerWorkspaceEngine) -> (any ContainerGateAttachment)?

    /// The kernel-gate coordinator this host owns (C1 plan §5.3, D6): one per host, shared by every
    /// engine and manager it builds, with the host's gate delegate installed once it can answer.
    /// `nil` (the default) for a host that runs no gate.
    var kernelGateCoordinator: HydrangeaGateCoordinator? { get }
}

extension WorkspaceHost {
    /// Default: no gate coordinator.
    public var kernelGateCoordinator: HydrangeaGateCoordinator? { nil }

    /// Default: started containers attach to ``kernelGateCoordinator`` over the engine's own gate
    /// transport (``HydrangeaGateEngineAttachment``); nothing attaches without a coordinator.
    public func gateAttachment(for engine: any ContainerWorkspaceEngine)
        -> (any ContainerGateAttachment)?
    {
        kernelGateCoordinator.map { HydrangeaGateEngineAttachment(coordinator: $0, engine: engine) }
    }
}

extension WorkspaceHost {
    /// ``currentPolicy()`` as the provider closure the managers' designated initializers take.
    public var policyProvider: @Sendable () -> WorkspacePolicy {
        let host = self
        return { host.currentPolicy() }
    }
}
