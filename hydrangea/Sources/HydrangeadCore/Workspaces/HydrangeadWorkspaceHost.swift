import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The sessions this daemon runs, as its workspace delegate reads them: who owns which workspace,
/// and which sessions are finished (and since when).
public actor HydrangeadSessionTable {
    public struct Record: Sendable, Equatable {
        public let sessionID: SessionID
        public let backend: BackendID
        public let startedAt: Date
        public var finishedAt: Date?
        /// Workspace names (containers, VMs) the session holds.
        public var workspaces: Set<String>
        /// The checkout the session works in, when it has one (what the kernel gate watches).
        public var worktree: String?

        public var isFinished: Bool { finishedAt != nil }
    }

    private var records: [SessionID: Record] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Record a session start (idempotent: a restarted turn keeps its first start).
    public func begin(_ session: SessionID, backend: BackendID, worktree: String? = nil) {
        if records[session] != nil {
            records[session]?.finishedAt = nil
            if let worktree { records[session]?.worktree = worktree }
            return
        }
        records[session] = Record(
            sessionID: session, backend: backend, startedAt: now(), finishedAt: nil, workspaces: [],
            worktree: worktree)
    }

    /// Put back a session an earlier run of the daemon recorded, with its original start (and
    /// finish). It holds no workspaces yet: a container comes back when its next turn leases it.
    public func restore(
        _ session: SessionID, backend: BackendID, startedAt: Date, finishedAt: Date?,
        worktree: String?
    ) {
        records[session] = Record(
            sessionID: session, backend: backend, startedAt: startedAt, finishedAt: finishedAt,
            workspaces: [], worktree: worktree)
    }

    public func finish(_ session: SessionID) {
        records[session]?.finishedAt = now()
    }

    public func attach(workspace name: String, to session: SessionID) {
        records[session]?.workspaces.insert(name)
    }

    public func forget(_ session: SessionID) {
        records.removeValue(forKey: session)
    }

    public func record(_ session: SessionID) -> Record? { records[session] }

    /// Every record, oldest start first.
    public func all() -> [Record] {
        records.values.sorted { ($0.startedAt, $0.sessionID.rawValue) < ($1.startedAt, $1.sessionID.rawValue) }
    }

    public var activeCount: Int { records.values.filter { !$0.isFinished }.count }

    /// The workspaces in `occupying` whose owner is finished, stalest finish first. A workspace no
    /// record claims is not this daemon's to give up.
    public func evictable(_ occupying: [String]) -> [String] {
        var ranked: [(name: String, finishedAt: Date)] = []
        for name in occupying {
            guard let owner = records.values.first(where: { $0.workspaces.contains(name) }),
                let finishedAt = owner.finishedAt
            else { continue }
            ranked.append((name, finishedAt))
        }
        return ranked.sorted { ($0.finishedAt, $0.name) < ($1.finishedAt, $1.name) }.map(\.name)
    }
}

/// The daemon's workspace delegate, over its session table.
public struct HydrangeadWorkspaceDelegate: WorkspaceHostDelegate {
    public let sessions: HydrangeadSessionTable

    public init(sessions: HydrangeadSessionTable) {
        self.sessions = sessions
    }

    /// The daemon shares no control workspaces on the shell-only rung, so a removal frees nothing.
    public func sharedWorkspaceRemoved(_ logicalName: String) async {}

    public var ranksEvictableVMs: Bool { true }

    public func rankEvictableVMs(_ occupying: [String]) async -> [String] {
        await sessions.evictable(occupying)
    }
}

/// What the kernel gate's coordinator asks the daemon: which sessions exist and where they work.
/// The daemon holds no lock table (locks are a product concern), so no path is ever denied by a
/// lock and the gate observes writes under each session's checkout; its container kind is the
/// session container, and a scratch box belongs to the session its name carries.
public struct HydrangeadGateDelegate: HydrangeaGateDelegate {
    public let sessions: HydrangeadSessionTable
    /// The checkout of a session that recorded none.
    public let defaultWorktree: String

    public init(sessions: HydrangeadSessionTable, defaultWorktree: String) {
        self.sessions = sessions
        self.defaultWorktree = defaultWorktree
    }

    public func lockState() async -> [HydrangeaGateLockHold] { [] }

    public func session(_ id: SessionID) async -> HydrangeaGateSessionInfo? {
        guard let record = await sessions.record(id) else { return nil }
        return HydrangeaGateSessionInfo(
            sessionID: id, lockIdentity: id, worktree: record.worktree ?? defaultWorktree,
            gitDir: nil, domain: nil)
    }

    public func scratchOwner(short: String) async -> SessionID? {
        await sessions.all().first { $0.sessionID.short.lowercased() == short }?.sessionID
    }
}

/// `hydrangead`'s own `WorkspaceHost` (C1 plan §5.3): naming and policy from its configuration, a
/// delegate over its session table, no provisioner. Shell-only hosts relay nothing and have no
/// gate; on rung 2 the guest contract names the control socket the host-kernel engine relays and
/// `gateAttachment` hands a started host-kernel container to the daemon's gate coordinator.
///
/// The lifecycle requirements (C1 D6/X1) drive the container engine the daemon hands over with
/// ``adopt(containers:provider:)`` (rung 2). Until then (a shell-only daemon) every lifecycle call
/// keeps the SDK's do-nothing default. The daemon runs no VM engine, so the `.vms` family is always
/// empty. An owner's containers are its session container, its scratch boxes and every workspace
/// its session-table record holds.
public final class HydrangeadWorkspaceHost: WorkspaceHost, @unchecked Sendable {
    public let naming: WorkspaceNaming
    public let delegate: any WorkspaceHostDelegate
    public let guestContract: WorkspaceGuestContract
    /// The daemon's one gate coordinator (`gated: true`); it reads the live policy's gate mode at
    /// every push, so a reload reaches running containers at their next exec.
    public let gate: HydrangeaGateCoordinator?
    /// Who owns which workspace, for the lifecycle calls.
    public let sessions: HydrangeadSessionTable
    /// How long a teardown that waits for active runs waits for the provider's holds to drain.
    public let teardownDrainTimeout: Duration
    private let policyCell: PolicyCell
    private let adopted = AdoptedCell()

    /// The rung-2 engine and its lease provider, and the pinned owners.
    private final class AdoptedCell: @unchecked Sendable {
        private let lock = NSLock()
        private var engine: (any ContainerWorkspaceEngine)?
        private var provider: HydrangeadContainerExecProvider?
        private var pinned: Set<SessionID> = []

        func adopt(_ engine: any ContainerWorkspaceEngine, _ provider: HydrangeadContainerExecProvider) {
            lock.withLock {
                self.engine = engine
                self.provider = provider
            }
        }

        var containers: (engine: any ContainerWorkspaceEngine, provider: HydrangeadContainerExecProvider)? {
            lock.withLock {
                guard let engine, let provider else { return nil }
                return (engine, provider)
            }
        }

        func pin(_ owner: SessionID) { _ = lock.withLock { pinned.insert(owner) } }
        func unpin(_ owner: SessionID) { _ = lock.withLock { pinned.remove(owner) } }
        var pinnedOwners: Set<SessionID> { lock.withLock { pinned } }
    }

    private final class PolicyCell: @unchecked Sendable {
        private let lock = NSLock()
        private var policy: WorkspacePolicy

        init(_ policy: WorkspacePolicy) { self.policy = policy }

        var value: WorkspacePolicy {
            get { lock.withLock { policy } }
            set { lock.withLock { policy = newValue } }
        }
    }

    /// The contract of a host with no guest images: nothing is relayed and there is no VM agent.
    public static let noGuestContract = WorkspaceGuestContract(
        relayedSockets: [], controlBridgeGuestPath: "", vmAgentPort: 0)

    public init(
        naming: WorkspaceNaming, policy: WorkspacePolicy, sessions: HydrangeadSessionTable,
        guestContract: WorkspaceGuestContract = HydrangeadWorkspaceHost.noGuestContract,
        gated: Bool = false, gateLog: HydrangeaGateLog = .silent,
        teardownDrainTimeout: Duration = .seconds(30)
    ) {
        let cell = PolicyCell(policy)
        self.teardownDrainTimeout = teardownDrainTimeout
        self.naming = naming
        self.policyCell = cell
        self.sessions = sessions
        self.delegate = HydrangeadWorkspaceDelegate(sessions: sessions)
        self.guestContract = guestContract
        self.gate = gated
            ? HydrangeaGateCoordinator(naming: naming, policy: { cell.value }, log: gateLog)
            : nil
    }

    public convenience init(
        configuration: HydrangeadConfiguration, sessions: HydrangeadSessionTable,
        guestContract: WorkspaceGuestContract = HydrangeadWorkspaceHost.noGuestContract,
        gated: Bool = false, gateLog: HydrangeaGateLog = .silent,
        teardownDrainTimeout: Duration = .seconds(30)
    ) {
        self.init(
            naming: configuration.naming.workspaceNaming,
            policy: configuration.policy.workspacePolicy, sessions: sessions,
            guestContract: guestContract, gated: gated, gateLog: gateLog,
            teardownDrainTimeout: teardownDrainTimeout)
    }

    public func currentPolicy() -> WorkspacePolicy { policyCell.value }

    /// A configuration reload: managers read the new policy at their next decision.
    public func replacePolicy(_ policy: WorkspacePolicy) { policyCell.value = policy }

    public var provisioner: (any WorkspaceProvisioner)? { nil }

    public var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }

    /// The host-kernel engine gates through the daemon's coordinator: every start hands the
    /// container's current generation to it. Any other engine (and a host with no coordinator)
    /// runs ungated.
    public func gateAttachment(for engine: any ContainerWorkspaceEngine)
        -> (any ContainerGateAttachment)?
    {
        guard let gate, engine.kind == .linuxHostKernel else { return nil }
        return HydrangeaGateEngineAttachment(coordinator: gate, engine: engine)
    }
}

// MARK: - Lifecycle over the daemon's engine (C1 D6/X1)

extension HydrangeadWorkspaceHost {
    /// Hand the host the rung-2 container engine and its lease provider, so the lifecycle calls
    /// drive them. Called once by the daemon after it builds them; a shell-only daemon never calls
    /// it, and its lifecycle calls stay no-ops.
    public func adopt(containers engine: any ContainerWorkspaceEngine, provider: HydrangeadContainerExecProvider) {
        adopted.adopt(engine, provider)
    }

    /// Whether `name` is one of `owner`'s containers: its session container, one of its scratch
    /// boxes, or a workspace its session record holds.
    private func owns(_ owner: SessionID, _ name: String, recorded: Set<String>) -> Bool {
        name == naming.sessionContainer(for: owner)
            || name.hasPrefix(naming.scratchPrefix(for: owner)) || recorded.contains(name)
    }

    private func recorded(_ owner: SessionID) async -> Set<String> {
        await sessions.record(owner)?.workspaces ?? []
    }

    /// The disk reconcile keeps the listed owners' containers (and anything still starting or
    /// running, which the engine never reaps).
    public func reconcile(keep: WorkspaceOwnerKeep) async {
        guard let owners = keep.containers, case let (engine, _)? = adopted.containers else { return }
        var keepSet = WorkspaceKeepSet()
        for owner in owners {
            keepSet.names.insert(naming.sessionContainer(for: owner))
            keepSet.names.formUnion(await recorded(owner))
            keepSet.prefixes.insert(naming.scratchPrefix(for: owner))
        }
        await engine.reconcileDisk(keep: keepSet)
    }

    /// Remove `owner`'s containers (after their holds drain, up to ``teardownDrainTimeout``, when
    /// `waitForActive`); the first that survives is the residue. Its pin is dropped.
    public func teardown(owner: SessionID, in families: WorkspaceFamilies, waitForActive: Bool)
        async -> WorkspaceTeardownResidue
    {
        var residue = WorkspaceTeardownResidue()
        guard families.contains(.containers), case let (engine, provider)? = adopted.containers else {
            return residue
        }
        adopted.unpin(owner)
        let recorded = await recorded(owner)
        var names = Set(await engine.list().filter { owns(owner, $0, recorded: recorded) })
        names.insert(naming.sessionContainer(for: owner))
        names.formUnion(recorded)
        for name in names.sorted() {
            if waitForActive { await drain(name, provider: provider) }
            let removed = await engine.remove(name: name)
            if !removed, await engine.containerExists(name), residue.container == nil {
                residue.container = name
            }
        }
        return residue
    }

    private func drain(_ name: String, provider: HydrangeadContainerExecProvider) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: teardownDrainTimeout)
        while await provider.holdCount(name) > 0, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    public func stopAllForRelocation(_ families: WorkspaceFamilies) async {
        guard families.contains(.containers), case let (engine, _)? = adopted.containers else { return }
        await engine.stopAllForRelocation()
    }

    /// Stop running containers that no lease holds, no pin covers, and whose owner is not in
    /// `keep`. Scratch boxes are left to the provider's own idle timer (it has the idle clock);
    /// `scratchRetention` is therefore unused here.
    public func reclaim(_ families: WorkspaceFamilies, keep: [SessionID], scratchRetention: TimeInterval?)
        async
    {
        guard families.contains(.containers), case let (engine, provider)? = adopted.containers else { return }
        var kept: [(SessionID, Set<String>)] = []
        for owner in Set(keep).union(adopted.pinnedOwners) { kept.append((owner, await recorded(owner))) }
        for name in await engine.list() where !name.hasPrefix(naming.scratchNamePrefix) {
            guard await provider.holdCount(name) == 0,
                !kept.contains(where: { owns($0.0, name, recorded: $0.1) })
            else { continue }
            await engine.stop(name: name)
        }
    }

    public func prefetch() async {
        guard case let (engine, _)? = adopted.containers else { return }
        await engine.prefetchDefaultImage()
    }

    /// The engine's running containers (its names are both logical and physical).
    public func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory {
        guard families.contains(.containers), case let (engine, _)? = adopted.containers else {
            return WorkspaceInventory()
        }
        return WorkspaceInventory(containers: await engine.list().sorted().map {
            WorkspaceInventoryEntry(logicalName: $0, physicalName: $0, running: true)
        })
    }

    /// Mark `owner` pinned: ``reclaim(_:keep:scratchRetention:)`` keeps its containers. Nothing is
    /// booted. (The provider's own per-container idle timer is not held by a pin.)
    public func pin(_ owner: SessionID, ownerGeneration: UInt64?) async -> WorkspacePinLease {
        adopted.pin(owner)
        return WorkspacePinLease(owner: owner, ownerGeneration: ownerGeneration, acquiredAt: Date())
    }

    public func releasePins(of owner: SessionID) async {
        adopted.unpin(owner)
    }
}
