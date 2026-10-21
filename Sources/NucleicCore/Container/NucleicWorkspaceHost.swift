// The app's `WorkspaceHost` (C1 D5, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §5.3, §5.4): the
// one place the app, the headless entry point and hostd build their container and VM engines and
// managers from. It supplies the single policy provider (container settings with the VM settings
// applied over them, read live), and owns the host delegate both managers share, the provisioner
// and the kernel-gate wiring: since D6 the host owns its gate coordinator (one per host value, which
// every engine and manager it builds shares) and supplies the lock-event wiring the store chains off
// its lock manager. ContainerManager.swift, MacVMManager.swift and the generic engines read none of
// these directly.
//
// Compiled on every platform. The container manager and engine halves follow where their files
// compile (the portable container manager everywhere, the Apple-containerization engine where
// `Containerization` imports, the VM manager and engine on macOS only); elsewhere the host builds the
// LinuxSupport.swift VM stubs.
import Foundation
import HydrangeaCore
#if canImport(Containerization)
import HydrangeaWorkspacesDarwin
#endif

/// The app's host delegate, shared by its container and VM managers (C1 D5). A permanently removed
/// shared control container releases its container-scoped approval server and control socket; the
/// VM eviction ranking (only `AppStore` knows which chats are done) is bound after construction,
/// because the managers exist before the store does.
public final class NucleicWorkspaceHostDelegate: WorkspaceHostDelegate, @unchecked Sendable {
    private let onSharedWorkspaceRemoved: (@Sendable (String) async -> Void)?
    private let lock = NSLock()
    private var evictionRanking: (@Sendable ([String]) async -> [String])?

    /// `onSharedWorkspaceRemoved` hears a shared control container's **logical** name the moment
    /// that container is *permanently* removed (never on an idle stop or restart).
    public init(onSharedWorkspaceRemoved: (@Sendable (String) async -> Void)? = nil) {
        self.onSharedWorkspaceRemoved = onSharedWorkspaceRemoved
    }

    public func sharedWorkspaceRemoved(_ logicalName: String) async {
        await onSharedWorkspaceRemoved?(logicalName)
    }

    /// True once ``bindEvictionRanking(_:)`` has run. Until then the VM manager installs no ranking,
    /// so a boot at the concurrent-guest ceiling fails at once, exactly as before `AppStore` wired it.
    public var ranksEvictableVMs: Bool { lock.withLock { evictionRanking != nil } }

    public func rankEvictableVMs(_ occupying: [String]) async -> [String] {
        guard let ranking = lock.withLock({ evictionRanking }) else { return [] }
        return await ranking(occupying)
    }

    /// Install the admission/eviction ranking for the concurrent-VM ceiling (`AppStore` calls this
    /// once at hydration). Given the VM names currently holding slots, `ranking` returns those whose
    /// owning chat is *done*, stalest interaction first, so a boot that would exceed the ceiling
    /// reclaims the stalest done chat's VM instead of failing, and queues only when every slot is a
    /// busy chat. The VM manager hands it to its engine before its next boot or resume.
    public func bindEvictionRanking(_ ranking: @escaping @Sendable ([String]) async -> [String]) {
        lock.withLock { evictionRanking = ranking }
    }
}

/// Nucleic's workspace host: `WorkspaceNaming.nucleic`, `WorkspaceGuestContract.nucleic`, the
/// settings-backed policy, ``NucleicWorkspaceProvisioner``, the spawn watchdog's timeouts and the
/// kernel gate. A struct of references: copies share the delegate and the gate coordinator.
public struct NucleicWorkspaceHost: WorkspaceHost {
    /// The delegate every manager this host builds reports to.
    public let hostDelegate: NucleicWorkspaceHostDelegate
    /// The provisioner the engine seeds clones with and the manager runs ready steps through.
    public let nucleicProvisioner = NucleicWorkspaceProvisioner()
    /// This host's kernel gate coordinator (C1 D6; there is no process-wide instance): over
    /// `WorkspaceNaming.nucleic` and the live policy (whose `gate.mode` maps
    /// `nucleic.container.kernelGateMode`, observe by default), logging to the app's `gate` log. The
    /// container engine this host builds binds session execs through it (``execGate``), the manager
    /// attaches started containers to it (``gateAttachment(for:)``), and `AppStore` installs its
    /// delegate into it, reaching it through its container manager (`ContainerManager.gateCoordinator`).
    public let gateCoordinator: HydrangeaGateCoordinator
    /// The container manager the lifecycle calls drive (C1 D6, ``init(managing:macVMManager:)``);
    /// `nil` on a host that is building its managers, whose lifecycle calls then do nothing.
    public let containerWorkspaces: ContainerManager?
    /// The VM manager the lifecycle calls drive; `nil` as for ``containerWorkspaces``.
    public let vmWorkspaces: MacVMManager?

    /// A host whose delegate forwards permanent shared-container removals to
    /// `onSharedWorkspaceRemoved` (the app releases the container-scoped approval server there).
    public init(onSharedWorkspaceRemoved: (@Sendable (String) async -> Void)? = nil) {
        self.hostDelegate = NucleicWorkspaceHostDelegate(
            onSharedWorkspaceRemoved: onSharedWorkspaceRemoved)
        self.gateCoordinator = HydrangeaGateCoordinator(
            naming: .nucleic, policy: { NucleicWorkspaceHost.policy() }, log: .nucleic)
        self.containerWorkspaces = nil
        self.vmWorkspaces = nil
    }

    /// The host behind managers a host value already built (C1 D6): `AppStore` holds the managers,
    /// not the host, and routes its §2.4 lifecycle calls (reconcile, teardown, relocation,
    /// reclamation, prefetch, environment profile, inventory, pins) through this. It shares the
    /// managers' delegate and the container manager's gate coordinator; with no gate (Linux, the
    /// wslc engine, no manager) it holds a coordinator nothing attaches to, so ask the manager
    /// (`ContainerManager.gateCoordinator`) for the gate, as the store does.
    public init(managing containerManager: ContainerManager?, macVMManager: MacVMManager?) {
        self.hostDelegate = macVMManager?.workspaceHostDelegate
            ?? containerManager?.nucleicHostDelegate ?? NucleicWorkspaceHostDelegate()
        #if os(Linux)
        let gate: HydrangeaGateCoordinator? = nil
        #else
        let gate = containerManager?.gateCoordinator
        #endif
        self.gateCoordinator = gate ?? HydrangeaGateCoordinator(
            naming: .nucleic, policy: { NucleicWorkspaceHost.policy() }, log: .nucleic)
        self.containerWorkspaces = containerManager
        self.vmWorkspaces = macVMManager
    }

    /// The single policy provider: the container settings' policy with the VM settings applied over
    /// it (``MacVMSettings/workspacePolicy()``), read at each call. The container fields equal
    /// ``ContainerServiceSettings/workspacePolicy()``'s, so a container manager or engine reading
    /// this reads what it always read.
    public static func policy() -> WorkspacePolicy { MacVMSettings.workspacePolicy() }

    public var naming: WorkspaceNaming { .nucleic }
    public func currentPolicy() -> WorkspacePolicy { Self.policy() }
    public var delegate: any WorkspaceHostDelegate { hostDelegate }
    public var provisioner: (any WorkspaceProvisioner)? { nucleicProvisioner }
    public var guestContract: WorkspaceGuestContract { .nucleic }
    public var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { NucleicSpawnTimeoutSource() }
    public var kernelGateCoordinator: HydrangeaGateCoordinator? { gateCoordinator }

    /// The kernel gate attaches to Apple-containerization containers only; the wslc engine and the
    /// test fakes have no guest gate. A started container attaches to the coordinator its engine
    /// binds execs through (``ContainerEngine/gateCoordinator``), so an engine and a manager built by
    /// two host values (the construction shims) still meet in one coordinator, as they did when it
    /// was process-wide; an engine configured without a coordinator attaches to this host's.
    public func gateAttachment(for engine: any ContainerWorkspaceEngine)
        -> (any ContainerGateAttachment)?
    {
        #if canImport(Containerization)
        guard let engine = engine as? ContainerEngine else { return nil }
        return HydrangeaGateEngineAttachment(
            coordinator: engine.gateCoordinator ?? gateCoordinator, engine: engine)
        #else
        nil
        #endif
    }

    /// The lock manager's events as this host's gate hears them (C1 plan §5.3: the lock-event
    /// wiring is the host's, not the store's). Chain it off the lock manager's single event handler.
    public var gateLockEventHandler: @Sendable (SessionID, LockEvent) async -> Void {
        Self.gateLockEventHandler(gateCoordinator)
    }

    /// ``gateLockEventHandler`` for a coordinator reached through a container manager (`nil`: no
    /// gate, and the handler does nothing). A grant or release re-projects every container's policy,
    /// debounced in the coordinator; queueing changes no holder, so it does not.
    public static func gateLockEventHandler(_ coordinator: HydrangeaGateCoordinator?)
        -> @Sendable (SessionID, LockEvent) async -> Void
    {
        { _, event in
            if case .waiting = event { return }
            await coordinator?.lockStateChanged()
        }
    }
}

// MARK: - Container engine and manager

#if canImport(Containerization)
extension NucleicWorkspaceHost {
    /// The exec gate the container engine binds session execs through: this host's gate coordinator
    /// (``gateCoordinator``, C1 W3/D6).
    public var execGate: any WorkspaceExecGate { gateCoordinator }

    /// The Apple-containerization engine over `storageRoot` (`locations.containers`), configured
    /// from this host (``ContainerEngine/Configuration/nucleic(storageRoot:host:)``).
    public func containerEngine(storageRoot: URL) -> ContainerEngine {
        ContainerEngine(configuration: .nucleic(storageRoot: storageRoot, host: self))
    }
}
#endif

extension NucleicWorkspaceHost {
    /// The container manager over an SDK engine (the Apple-containerization engine conforms
    /// natively): this host's naming, policy, delegate, provisioner, gate and spawn timeouts.
    public func containerManager(engine: any ContainerWorkspaceEngine) -> ContainerManager {
        ContainerManager(engine: engine, host: self)
    }

    /// The container manager over an app `SandboxEngine` that is not yet an SDK engine (the
    /// Windows wslc broker engine, the test fakes), seen through `SandboxEngineWorkspaceAdapter`.
    /// An engine that already conforms is passed as is.
    public func containerManager(adapting engine: any SandboxEngine) -> ContainerManager {
        containerManager(engine: ContainerManager.workspaceEngine(engine))
    }
}
#if os(Linux)
extension NucleicWorkspaceHost {
    /// Runners still run directly in their sandbox; retain the unavailable service until an engine
    /// is explicitly supplied, using the same portable policy actor as every other host.
    public func containerManager() -> ContainerManager {
        containerManager(engine: UnavailableContainerWorkspaceEngine())
    }
}
#endif

// MARK: - VM engine and manager

#if os(macOS)
extension NucleicWorkspaceHost {
    /// The VM engine over `storageRoot` (`locations.virtualMachines`), configured from this host
    /// (``MacVMEngine/Configuration/nucleic(storageRoot:host:)``).
    public func macVMEngine(storageRoot: URL) -> MacVMEngine {
        MacVMEngine(configuration: .nucleic(storageRoot: storageRoot, host: self))
    }

    /// The VM manager over `engine`: this host's naming, policy and delegate, so the eviction
    /// ranking bound on ``hostDelegate`` reaches the engine.
    public func macVMManager(engine: MacVMEngine) -> MacVMManager {
        MacVMManager(engine: engine, naming: naming, policy: policyProvider, delegate: hostDelegate)
    }
}

extension MacVMManager {
    /// The app's host delegate this manager reports to, when a ``NucleicWorkspaceHost`` built it
    /// (every app construction path does, the `init(engine:)` shim included).
    public nonisolated var workspaceHostDelegate: NucleicWorkspaceHostDelegate? {
        delegate as? NucleicWorkspaceHostDelegate
    }
}

extension NucleicWorkspaceHost {
    /// The `.vm` placement's provider (C1 D6): `manager`'s guests behind the exec adapter, under its
    /// admission, idle suspend and Done reap (``MacVMWorkspaceExecProvider``).
    public static func vmExecProvider(manager: MacVMManager) -> (any WorkspaceExecProvider)? {
        MacVMWorkspaceExecProvider(manager: manager)
    }
}
#else
extension NucleicWorkspaceHost {
    /// Linux and Windows build the LinuxSupport.swift stub, which has no engine seam.
    public func macVMManager() -> MacVMManager { MacVMManager() }

    /// The stub has no VM service, so the `.vm` placement has no provider.
    public static func vmExecProvider(manager: MacVMManager) -> (any WorkspaceExecProvider)? { nil }
}

extension MacVMManager {
    /// The stub has no VM service, so nothing ranks evictions.
    public nonisolated var workspaceHostDelegate: NucleicWorkspaceHostDelegate? { nil }
}
#endif

// MARK: - Lifecycle (C1 D6, plan §2.4)

// The store's host-wide workspace calls, over the managers ``NucleicWorkspaceHost/init(managing:macVMManager:)``
// adopted. Each forwards to exactly the manager calls the store used to make, in the same order, so
// nothing a user sees changes; on Linux and Windows the VM half reaches the LinuxSupport.swift
// stubs, which do nothing, as before.
extension NucleicWorkspaceHost {
    public func reconcile(keep: WorkspaceOwnerKeep) async {
        // Concurrent, as launch reconcile always ran the two disk passes.
        async let containerGC: Void = Self.reconcile(containerWorkspaces, keep: keep.containers)
        async let vmDiskGC: Void = Self.reconcile(vmWorkspaces, keep: keep.vms)
        _ = await (containerGC, vmDiskGC)
    }

    private static func reconcile(_ manager: ContainerManager?, keep: [SessionID]?) async {
        guard let manager, let keep else { return }
        await manager.reconcile(activeSessions: keep)
    }

    private static func reconcile(_ manager: MacVMManager?, keep: [SessionID]?) async {
        guard let manager, let keep else { return }
        await manager.reconcile(activeSessions: keep)
    }

    public func teardown(owner: SessionID, in families: WorkspaceFamilies, waitForActive: Bool)
        async -> WorkspaceTeardownResidue
    {
        var residue = WorkspaceTeardownResidue()
        if families.contains(.containers) {
            residue.container = await containerWorkspaces?.teardown(
                owner, waitForActive: waitForActive)
        }
        if families.contains(.vms) {
            residue.vm = await vmWorkspaces?.teardown(owner, waitForActive: waitForActive)
        }
        return residue
    }

    public func stopAllForRelocation(_ families: WorkspaceFamilies) async {
        if families.contains(.containers) { await containerWorkspaces?.stopAllForRelocation() }
        if families.contains(.vms) { await vmWorkspaces?.stopAllForRelocation() }
    }

    public func reclaim(
        _ families: WorkspaceFamilies, keep: [SessionID], scratchRetention: TimeInterval?
    ) async {
        if families.contains(.containers) {
            await containerWorkspaces?.reclaimIdleClones(
                keepSessions: keep, scratchIdleRetention: scratchRetention)
        }
        if families.contains(.vms) { await vmWorkspaces?.reclaimIdleClones(keepSessions: keep) }
    }

    public func prefetch() async {
        await containerWorkspaces?.prefetchImage()
    }

    public func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory {
        var inventory = WorkspaceInventory()
        if families.contains(.containers), let containerWorkspaces {
            inventory.containers = await containerWorkspaces.materializedContainers()
        }
        if families.contains(.vms), let vmWorkspaces {
            inventory.vms = await vmWorkspaces.runningVMs()
        }
        return inventory
    }

    /// The VM admission read fresh, then the running-container count (a runtime probe, acceptable
    /// because presence publishes on change, debounced by the node), folded by the store's pure
    /// rule (`AppStore.environmentProfile(admission:…)`).
    public func environmentProfile(inputs: WorkspaceEnvironmentInputs) async -> EnvironmentProfile {
        let admission = await vmWorkspaces?.admission()
        let containers: Int?
        if let containerWorkspaces, inputs.countsContainers {
            containers = await containerWorkspaces.materializedContainers().filter(\.running).count
        } else {
            containers = nil
        }
        return AppStore.environmentProfile(
            admission: MacVMManager.isSupported ? admission : nil,
            servesMacVMs: inputs.servesMacVMs,
            servesLinuxVMs: inputs.servesLinuxVMs,
            runningContainers: containers,
            nativeArch: inputs.nativeArch,
            memory: inputs.memory,
            cpuCores: inputs.cpuCores)
    }

    /// The managers' background-wait marks: the sandbox container (and the owner's scratch boxes)
    /// and the per-session VM are neither idle-stopped nor auto-killed until released.
    public func pin(_ owner: SessionID, ownerGeneration: UInt64?) async -> WorkspacePinLease {
        await containerWorkspaces?.holdForBackgroundWait(owner)
        await vmWorkspaces?.holdForBackgroundWait(owner)
        return WorkspacePinLease(owner: owner, ownerGeneration: ownerGeneration, acquiredAt: Date())
    }

    public func releasePins(of owner: SessionID) async {
        await containerWorkspaces?.releaseBackgroundWait(owner)
        await vmWorkspaces?.releaseBackgroundWait(owner)
    }
}

// MARK: - Ports

/// The spawn watchdog's phase timeouts (``SpawnAttemptPhaseTimeoutEvents``), as the container
/// manager's quorum evidence.
struct NucleicSpawnTimeoutSource: ContainerSpawnTimeoutSource {
    func spawnTimeouts() async -> AsyncStream<ContainerSpawnTimeoutEvent> {
        let events = await SpawnAttemptPhaseTimeoutEvents.shared.stream()
        let (stream, continuation) = AsyncStream<ContainerSpawnTimeoutEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64))
        let relay = Task {
            for await event in events {
                continuation.yield(
                    ContainerSpawnTimeoutEvent(
                        attemptID: event.attemptID, containerName: event.containerName,
                        generation: event.generation, phase: event.phase.rawValue,
                        occurredAt: event.occurredAt))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return stream
    }
}

// MARK: - Control and VM operations (C1 D6)

extension NucleicWorkspaceHost {
    public typealias ControlEntry = ControlContainerEntry
    public typealias CLIUpdateResult = AgentCLIUpdateResult
    public typealias MaintenanceInfo = MacVMMaintenanceInfo
    public typealias BaseProgress = MacVMBaseProgress
    public typealias BaseStatus = MacVMBaseStatus
    public typealias VMLogLine = MacVMLogLine
    public typealias SurfaceHost = any MacVMSurfaceHost

    public func storageRoots(_ families: WorkspaceFamilies) -> [URL] {
        var roots: [URL] = []
        if families.contains(.containers), let root = containerWorkspaces?.sandboxStorageRoot { roots.append(root) }
        if families.contains(.vms), let root = vmWorkspaces?.storageRoot { roots.append(root) }
        return roots
    }
    public func controlContainerStatus(_ families: WorkspaceFamilies) async -> (exists: Bool, running: Bool) {
        guard families.contains(.containers) else { return (false, false) }
        return await containerWorkspaces?.controlContainerStatus() ?? (false, false)
    }
    public func controlContainers(_ families: WorkspaceFamilies) async -> [ControlEntry] {
        guard families.contains(.containers) else { return [] }
        return await containerWorkspaces?.controlContainers() ?? []
    }
    public func controlContainerUsages(_ families: WorkspaceFamilies, of names: Set<String>?) async -> [String: WorkspaceUsageSample] {
        guard families.contains(.containers) else { return [:] }
        return await containerWorkspaces?.controlContainerUsages(of: names) ?? [:]
    }
    public func controlDownloadProgress(_ families: WorkspaceFamilies) async -> WorkspaceDownloadProgress? {
        guard families.contains(.containers) else { return nil }
        return await containerWorkspaces?.controlDownloadProgress()
    }
    public func restartShared(_ families: WorkspaceFamilies) async {
        guard families.contains(.containers) else { return }
        await containerWorkspaces?.restartShared()
    }
    public func recreateShared(_ families: WorkspaceFamilies) async {
        guard families.contains(.containers) else { return }
        await containerWorkspaces?.recreateShared()
    }
    public func teardownShared(_ families: WorkspaceFamilies) async {
        guard families.contains(.containers) else { return }
        await containerWorkspaces?.teardownShared()
    }
    public func reclaimMemoryNow(_ families: WorkspaceFamilies) async {
        guard families.contains(.containers) else { return }
        await containerWorkspaces?.reclaimMemoryNow()
    }
    public func pruneUnusedImages(_ families: WorkspaceFamilies, projectImages: Set<String>) async -> Int {
        guard families.contains(.containers) else { return 0 }
        return await containerWorkspaces?.pruneUnusedImages(projectImages: projectImages) ?? 0
    }
    public func checkImageUpdate(_ families: WorkspaceFamilies) async -> WorkspaceImageUpdateStatus {
        guard families.contains(.containers) else { return .idle }
        return await containerWorkspaces?.checkImageUpdate() ?? .idle
    }
    public func updateAgentCLIs(_ families: WorkspaceFamilies) async -> [CLIUpdateResult] {
        guard families.contains(.containers) else { return [] }
        return await containerWorkspaces?.updateAgentCLIs() ?? []
    }
    public func requestControlPlaneRecovery(_ families: WorkspaceFamilies, name: String) async {
        guard families.contains(.containers) else { return }
        await containerWorkspaces?.requestControlPlaneRecovery(name: name)
    }
    public func vmChanges(_ families: WorkspaceFamilies) async -> AsyncStream<[VMEntry]> {
        guard families.contains(.vms) else { return AsyncStream { $0.yield([]); $0.finish() } }
        return await vmWorkspaces?.vmChanges() ?? AsyncStream { $0.yield([]); $0.finish() }
    }
    public func baseMaintenanceVM(_ families: WorkspaceFamilies) async -> MaintenanceInfo? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.baseMaintenanceVM()
    }
    public func baseProgress(_ families: WorkspaceFamilies) async -> BaseProgress? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.baseProgress()
    }
    public func baseBuildGuest(_ families: WorkspaceFamilies) async -> WorkspaceGuestOS? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.baseBuildGuest()
    }
    public func baseImageOSVersion(_ families: WorkspaceFamilies) async -> String? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.baseImageOSVersion()
    }
    public func baseStatus(_ families: WorkspaceFamilies) async -> BaseStatus? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.baseStatus()
    }
    public func linuxBaseStatus(_ families: WorkspaceFamilies) async -> BaseStatus? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.linuxBaseStatus()
    }
    public func sampleResourceUsage(_ families: WorkspaceFamilies, name: String) async -> WorkspaceUsageSample? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.sampleResourceUsage(name: name)
    }
    public func captureScreen(_ families: WorkspaceFamilies, name: String) async -> String? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.captureScreen(name: name)
    }
    public func captureScreenData(_ families: WorkspaceFamilies, name: String) async -> Data? {
        guard families.contains(.vms) else { return nil }
        return await vmWorkspaces?.captureScreenData(name: name)
    }
    public func isWorkingInBackground(_ families: WorkspaceFamilies, name: String) async -> Bool {
        guard families.contains(.vms) else { return false }
        return await vmWorkspaces?.isWorkingInBackground(name: name) ?? false
    }
    public func isWaiting(_ families: WorkspaceFamilies, name: String) async -> Bool {
        guard families.contains(.vms) else { return false }
        return await vmWorkspaces?.isWaiting(name: name) ?? false
    }
    public func backgroundLog(_ families: WorkspaceFamilies, name: String) async -> [VMLogLine] {
        guard families.contains(.vms) else { return [] }
        return await vmWorkspaces?.backgroundLog(name: name) ?? []
    }
    public func suspendIfIdle(_ families: WorkspaceFamilies, owner: SessionID) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.suspendIfIdle(owner)
    }
    public func scheduleDoneReap(_ families: WorkspaceFamilies, owner: SessionID, stillDone: @escaping @Sendable () async -> Bool) async {
        guard families.contains(.vms) else { return  }
        await vmWorkspaces?.scheduleDoneReap(owner, stillDone: stillDone)
    }
    public func stop(_ families: WorkspaceFamilies, name: String) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.stop(name: name)
    }
    public func installApps(_ families: WorkspaceFamilies, name: String, appPaths: [String]) async throws -> [String] {
        guard families.contains(.vms) else { return [] }
        return try await vmWorkspaces?.installApps(name: name, appPaths: appPaths) ?? []
    }
    public func installAppsIntoBase(_ families: WorkspaceFamilies, appPaths: [String]) async throws -> [String] {
        guard families.contains(.vms) else { return [] }
        return try await vmWorkspaces?.installAppsIntoBase(appPaths: appPaths) ?? []
    }
    public func installPackages(_ families: WorkspaceFamilies, name: String, packageIDs: [String]) async throws -> [String] {
        guard families.contains(.vms) else { return [] }
        return try await vmWorkspaces?.installPackages(name: name, packageIDs: packageIDs) ?? []
    }
    public func installPackagesIntoBase(_ families: WorkspaceFamilies, packageIDs: [String]) async throws -> [String] {
        guard families.contains(.vms) else { return [] }
        return try await vmWorkspaces?.installPackagesIntoBase(packageIDs: packageIDs) ?? []
    }
    public func buildBaseImage(_ families: WorkspaceFamilies, localRestoreImagePath: String?) async throws {
        guard families.contains(.vms) else { return }
        try await vmWorkspaces?.buildBaseImage(localRestoreImagePath: localRestoreImagePath)
    }
    public func deleteBaseImage(_ families: WorkspaceFamilies, includingRestoreImages: Bool, force: Bool) async throws {
        guard families.contains(.vms) else { return }
        try await vmWorkspaces?.deleteBaseImage(includingRestoreImages: includingRestoreImages, force: force)
    }
    public func buildLinuxBaseImage(_ families: WorkspaceFamilies) async throws {
        guard families.contains(.vms) else { return }
        try await vmWorkspaces?.buildLinuxBaseImage()
    }
    public func deleteLinuxBaseImage(_ families: WorkspaceFamilies, force: Bool) async throws {
        guard families.contains(.vms) else { return }
        try await vmWorkspaces?.deleteLinuxBaseImage(force: force)
    }
    public func revalidateBaseMDMPolicy(_ families: WorkspaceFamilies) async throws {
        guard families.contains(.vms) else { return }
        _ = try await vmWorkspaces?.revalidateBaseMDMPolicy()
    }
    public func forceCancelBaseWork(_ families: WorkspaceFamilies) async -> String {
        guard families.contains(.vms) else { return "" }
        return await vmWorkspaces?.forceCancelBaseWork() ?? ""
    }
    public func reprovisionStaleBaseImagesIfNeeded(_ families: WorkspaceFamilies) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.reprovisionStaleBaseImagesIfNeeded()
    }
    public func presentOperatorAssist(_ families: WorkspaceFamilies, name: String, visible: Bool) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.presentOperatorAssist(name: name, visible: visible)
    }
    public func setBaseProvisionObserver(_ families: WorkspaceFamilies, visible: Bool) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.setBaseProvisionObserver(visible: visible)
    }
    public func setSurfaceHost(_ families: WorkspaceFamilies, host: SurfaceHost) async {
        guard families.contains(.vms) else { return }
        await vmWorkspaces?.setSurfaceHost(host)
    }
}

// MARK: - Routing (C1 X1: A2 P6, M3, A5)

extension NucleicWorkspaceHost {
    /// The `.vm` placement's provider over ``vmWorkspaces`` (``vmExecProvider(manager:)``): `nil` on a
    /// building host, and off macOS, where the stub serves no VM.
    public func vmExecProvider() -> (any WorkspaceExecProvider)? {
        vmWorkspaces.flatMap { Self.vmExecProvider(manager: $0) }
    }

    /// The container's current guest gate, by logical name: the container engine's own transport
    /// for the manager's physical name of `name`, the one the coordinator subscribes to. The store
    /// does not subscribe to its records yet; that is C3 A5's ingest.
    public func gateTransport(_ families: WorkspaceFamilies, name: String) async
        -> (any HydrangeaGateTransport)?
    {
        guard families.contains(.containers), let manager = containerWorkspaces else { return nil }
        return await manager.engine.gateTransport(name: manager.physicalName(of: name))
    }
}

#if os(macOS)
extension NucleicWorkspaceHost {
    /// Nucleic's base-image strings (``MacVMEngine/baseImageBranding``, pinned by the golden corpus).
    public var macOSBaseImageBranding: MacOSBaseImageBranding? { MacVMEngine.baseImageBranding }

    /// The VM engine's base-image host port (``MacVMEngine/baseImageHost``).
    public func macOSBaseImageHost(_ families: WorkspaceFamilies) -> (any MacOSBaseImageHostPort)? {
        guard families.contains(.vms) else { return nil }
        return vmWorkspaces?.baseImageHost
    }

    /// The VM engine's base-image provisioner (``MacVMEngine/baseImageProvisioner``).
    public func baseImageProvisioner(_ families: WorkspaceFamilies)
        -> (any VMBaseImageProvisioner)?
    {
        guard families.contains(.vms) else { return nil }
        return vmWorkspaces?.baseImageProvisioner
    }
}
#endif
