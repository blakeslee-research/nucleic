import Foundation
import HydrangeaProtocol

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

    // MARK: Control and VM operations (C1 D6)

    // Embedders retain their presentation values while VM policy moves into the SDK.
    associatedtype ControlEntry: Sendable = Never
    associatedtype CLIUpdateResult: Sendable = Never
    associatedtype MaintenanceInfo: Sendable = Never
    associatedtype BaseProgress: Sendable = Never
    associatedtype BaseStatus: Sendable = Never
    associatedtype VMLogLine: Sendable = Never
    associatedtype SurfaceHost: Sendable = Never

    /// Local storage belonging to the requested families, for reclamation accounting.
    func storageRoots(_ families: WorkspaceFamilies) -> [URL]
    func controlContainerStatus(_ families: WorkspaceFamilies) async -> (exists: Bool, running: Bool)
    func controlContainers(_ families: WorkspaceFamilies) async -> [ControlEntry]
    func controlContainerUsages(_ families: WorkspaceFamilies, of names: Set<String>?) async -> [String: WorkspaceUsageSample]
    func controlDownloadProgress(_ families: WorkspaceFamilies) async -> WorkspaceDownloadProgress?
    func restartShared(_ families: WorkspaceFamilies) async
    func recreateShared(_ families: WorkspaceFamilies) async
    func teardownShared(_ families: WorkspaceFamilies) async
    func reclaimMemoryNow(_ families: WorkspaceFamilies) async
    func pruneUnusedImages(_ families: WorkspaceFamilies, projectImages: Set<String>) async -> Int
    func checkImageUpdate(_ families: WorkspaceFamilies) async -> WorkspaceImageUpdateStatus
    func updateAgentCLIs(_ families: WorkspaceFamilies) async -> [CLIUpdateResult]
    func requestControlPlaneRecovery(_ families: WorkspaceFamilies, name: String) async
    func vmChanges(_ families: WorkspaceFamilies) async -> AsyncStream<[VMEntry]>
    func baseMaintenanceVM(_ families: WorkspaceFamilies) async -> MaintenanceInfo?
    func baseProgress(_ families: WorkspaceFamilies) async -> BaseProgress?
    func baseBuildGuest(_ families: WorkspaceFamilies) async -> WorkspaceGuestOS?
    func baseImageOSVersion(_ families: WorkspaceFamilies) async -> String?
    func baseStatus(_ families: WorkspaceFamilies) async -> BaseStatus?
    func linuxBaseStatus(_ families: WorkspaceFamilies) async -> BaseStatus?
    func sampleResourceUsage(_ families: WorkspaceFamilies, name: String) async -> WorkspaceUsageSample?
    func captureScreen(_ families: WorkspaceFamilies, name: String) async -> String?
    func captureScreenData(_ families: WorkspaceFamilies, name: String) async -> Data?
    func isWorkingInBackground(_ families: WorkspaceFamilies, name: String) async -> Bool
    func isWaiting(_ families: WorkspaceFamilies, name: String) async -> Bool
    func backgroundLog(_ families: WorkspaceFamilies, name: String) async -> [VMLogLine]
    func suspendIfIdle(_ families: WorkspaceFamilies, owner: SessionID) async
    func scheduleDoneReap(_ families: WorkspaceFamilies, owner: SessionID, stillDone: @escaping @Sendable () async -> Bool) async
    func stop(_ families: WorkspaceFamilies, name: String) async
    func installApps(_ families: WorkspaceFamilies, name: String, appPaths: [String]) async throws -> [String]
    func installAppsIntoBase(_ families: WorkspaceFamilies, appPaths: [String]) async throws -> [String]
    func installPackages(_ families: WorkspaceFamilies, name: String, packageIDs: [String]) async throws -> [String]
    func installPackagesIntoBase(_ families: WorkspaceFamilies, packageIDs: [String]) async throws -> [String]
    func buildBaseImage(_ families: WorkspaceFamilies, localRestoreImagePath: String?) async throws
    func deleteBaseImage(_ families: WorkspaceFamilies, includingRestoreImages: Bool, force: Bool) async throws
    func buildLinuxBaseImage(_ families: WorkspaceFamilies) async throws
    func deleteLinuxBaseImage(_ families: WorkspaceFamilies, force: Bool) async throws
    func revalidateBaseMDMPolicy(_ families: WorkspaceFamilies) async throws
    func forceCancelBaseWork(_ families: WorkspaceFamilies) async -> String
    func reprovisionStaleBaseImagesIfNeeded(_ families: WorkspaceFamilies) async
    func presentOperatorAssist(_ families: WorkspaceFamilies, name: String, visible: Bool) async
    func setBaseProvisionObserver(_ families: WorkspaceFamilies, visible: Bool) async
    func setSurfaceHost(_ families: WorkspaceFamilies, host: SurfaceHost) async

    // MARK: Lifecycle (C1 plan §2.4, D6; defaults in WorkspaceHostLifecycle.swift do nothing)

    /// Garbage-collect workspace disk, keeping `keep`'s owners per family (a `nil` family is not
    /// reconciled). The families run concurrently.
    func reconcile(keep: WorkspaceOwnerKeep) async

    /// Tear down `owner`'s workspaces in `families`, containers before VMs; `waitForActive` drains
    /// in-flight runs first. Returns what could not be removed.
    func teardown(owner: SessionID, in families: WorkspaceFamilies, waitForActive: Bool) async
        -> WorkspaceTeardownResidue

    /// Stop every workspace in `families` before the storage under them moves.
    func stopAllForRelocation(_ families: WorkspaceFamilies) async

    /// Reclaim idle clones in `families` whose owners are not in `keep`; `scratchRetention` is the
    /// scratch containers' own idle clock (`nil`: scratch reclamation off).
    func reclaim(_ families: WorkspaceFamilies, keep: [SessionID], scratchRetention: TimeInterval?)
        async

    /// Fetch the default workspace image when this host does not have it yet (never re-pulls).
    func prefetch() async

    /// This host's environment profile for its mesh presence card.
    func environmentProfile(inputs: WorkspaceEnvironmentInputs) async -> EnvironmentProfile

    /// What this host runs now in `families`.
    func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory

    /// Hold every workspace `owner` has on this host through a background wait (a `.pin` lease:
    /// no idle stop, suspend or reap; nothing is booted). Idempotent per owner.
    func pin(_ owner: SessionID, ownerGeneration: UInt64?) async -> WorkspacePinLease

    /// Drop `owner`'s pins, so the ordinary idle policy resumes. A no-op for an unpinned owner.
    func releasePins(of owner: SessionID) async

    // MARK: Routing (C1 X1: A2 P6, M3, A5; defaults in WorkspaceHostRouting.swift serve nothing)

    /// The `.vm` placement's exec provider over this host's VM workspaces, under the host's own
    /// admission and idle policy; `nil` (the default) when this host serves no `.vm` placement.
    func vmExecProvider() -> (any WorkspaceExecProvider)?

    /// The strings every macOS base this host builds is written with (M3); `nil` (the default) for
    /// a host that builds no macOS base.
    var macOSBaseImageBranding: MacOSBaseImageBranding? { get }

    /// The macOS base-image pipeline's host port (the user's choices, secrets and UI hand-offs) for
    /// the VMs in `families`; `nil` (the default) when no VM family here builds a macOS base.
    func macOSBaseImageHost(_ families: WorkspaceFamilies) -> (any MacOSBaseImageHostPort)?

    /// Where the VMs in `families` get a ready base bundle; `nil` (the default) without a VM family.
    func baseImageProvisioner(_ families: WorkspaceFamilies) -> (any VMBaseImageProvisioner)?

    /// The kernel gate transport of container `name`'s current guest generation (a logical name,
    /// as the store holds it), whose ``HydrangeaGateTransport/records(onRecords:)`` stream carries
    /// the resolver and binding records C3 A5 ingests beside the event batches; `nil` (the default)
    /// when no workspace in `families` by that name runs a gate.
    func gateTransport(_ families: WorkspaceFamilies, name: String) async
        -> (any HydrangeaGateTransport)?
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
