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
public final class HydrangeadWorkspaceHost: WorkspaceHost, @unchecked Sendable {
    public let naming: WorkspaceNaming
    public let delegate: any WorkspaceHostDelegate
    public let guestContract: WorkspaceGuestContract
    /// The daemon's one gate coordinator (`gated: true`); it reads the live policy's gate mode at
    /// every push, so a reload reaches running containers at their next exec.
    public let gate: HydrangeaGateCoordinator?
    private let policyCell: PolicyCell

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
        gated: Bool = false, gateLog: HydrangeaGateLog = .silent
    ) {
        let cell = PolicyCell(policy)
        self.naming = naming
        self.policyCell = cell
        self.delegate = HydrangeadWorkspaceDelegate(sessions: sessions)
        self.guestContract = guestContract
        self.gate = gated
            ? HydrangeaGateCoordinator(naming: naming, policy: { cell.value }, log: gateLog)
            : nil
    }

    public convenience init(
        configuration: HydrangeadConfiguration, sessions: HydrangeadSessionTable,
        guestContract: WorkspaceGuestContract = HydrangeadWorkspaceHost.noGuestContract,
        gated: Bool = false, gateLog: HydrangeaGateLog = .silent
    ) {
        self.init(
            naming: configuration.naming.workspaceNaming,
            policy: configuration.policy.workspacePolicy, sessions: sessions,
            guestContract: guestContract, gated: gated, gateLog: gateLog)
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
