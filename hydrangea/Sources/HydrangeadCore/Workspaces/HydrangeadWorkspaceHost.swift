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

        public var isFinished: Bool { finishedAt != nil }
    }

    private var records: [SessionID: Record] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Record a session start (idempotent: a restarted turn keeps its first start).
    public func begin(_ session: SessionID, backend: BackendID) {
        if records[session] != nil {
            records[session]?.finishedAt = nil
            return
        }
        records[session] = Record(
            sessionID: session, backend: backend, startedAt: now(), finishedAt: nil, workspaces: [])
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

/// `hydrangead`'s own `WorkspaceHost` (C1 plan §5.3): naming and policy from its configuration, a
/// delegate over its session table, no provisioner, and no kernel gate. Shell-only until L2/K2 put
/// an engine in a `LinuxHostEngines` slot, so `gateAttachment` answers nil for every engine and the
/// guest contract relays nothing.
public final class HydrangeadWorkspaceHost: WorkspaceHost, @unchecked Sendable {
    public let naming: WorkspaceNaming
    public let delegate: any WorkspaceHostDelegate
    public let guestContract: WorkspaceGuestContract
    private let lock = NSLock()
    private var policy: WorkspacePolicy

    /// The contract of a host with no guest images: nothing is relayed and there is no VM agent.
    public static let noGuestContract = WorkspaceGuestContract(
        relayedSockets: [], controlBridgeGuestPath: "", vmAgentPort: 0)

    public init(
        naming: WorkspaceNaming, policy: WorkspacePolicy, sessions: HydrangeadSessionTable,
        guestContract: WorkspaceGuestContract = HydrangeadWorkspaceHost.noGuestContract
    ) {
        self.naming = naming
        self.policy = policy
        self.delegate = HydrangeadWorkspaceDelegate(sessions: sessions)
        self.guestContract = guestContract
    }

    public convenience init(configuration: HydrangeadConfiguration, sessions: HydrangeadSessionTable)
    {
        self.init(
            naming: configuration.naming.workspaceNaming,
            policy: configuration.policy.workspacePolicy, sessions: sessions)
    }

    public func currentPolicy() -> WorkspacePolicy { lock.withLock { policy } }

    /// A configuration reload: managers read the new policy at their next decision.
    public func replacePolicy(_ policy: WorkspacePolicy) { lock.withLock { self.policy = policy } }

    public var provisioner: (any WorkspaceProvisioner)? { nil }

    public var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }

    /// No gate on the shell-only rung; K2's host-kernel engine brings the first attachment.
    public func gateAttachment(for engine: any ContainerWorkspaceEngine)
        -> (any ContainerGateAttachment)?
    {
        nil
    }
}
