import Foundation
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaWorkspaces

/// What the daemon's node reads about its host. The control scope is ``HydrangeadNodeControl``
/// (slice 2): pairing approvals through the control socket, input and starts through the session
/// controller.
struct HydrangeadNodeObservation: HydrangeaHostObservationDelegate {
    let hostInfo: HostInfo
    let kind: PeerKind
    /// The sessions the daemon runs, which a peer's session list shows (D1 slice 5). Nil describes
    /// a host with none.
    var controller: HydrangeadSessionController?

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: hostInfo, hostKind: kind,
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canReceiveSealedCredentials: true),
            modelCatalog: .empty, intelligenceCatalog: .empty)
    }

    func sessionSummaries() async -> [WireSessionSummary] {
        await controller?.summaries() ?? []
    }

    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await controller?.snapshot(id)
    }

    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }

    /// The session's events past `afterSeq`. The in-memory log is bounded by `sessions.eventBacklog`
    /// but the stored transcript is complete, so a peer that asks from sequence 0 gets all of it.
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        guard let events = await controller?.transcript(id, afterSeq: afterSeq) else { return nil }
        return HydrangeaTranscriptBatch(header: nil, revertEpoch: nil, events: events)
    }

    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        // Open and silent: the node keeps its subscription, and nothing changes on this host yet.
        AsyncStream { _ in }
    }
}

/// The daemon's durability batches: empty, and fail-closed on lock preparation, until it holds
/// projects of its own.
struct HydrangeadDurabilitySource: HydrangeaDurabilityDataSource {
    func capturableSessions() async -> [HydrangeaService.SessionInput] { [] }
    func projectInputs() async -> [HydrangeaService.ProjectInput] { [] }
    func storageInventory() async -> HydrangeaStorageInventorySnapshot? { nil }
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] { [] }
    func lockContexts() async -> [HydrangeaLockContext] { [] }

    func prepareWorktreesForLockGrant(_ batch: HydrangeaLockPreparationBatch) async
        -> HydrangeaLockPreparationBatchResult
    {
        HydrangeaLockPreparationBatchResult(
            items: batch.items.map {
                HydrangeaLockPreparationBatchResult.Item(
                    sessionID: $0.sessionID, outcome: .failed(reason: "this host holds no worktrees"))
            })
    }
}

enum HydrangeadNodeFactory {
    /// The node's configuration: headless, the configured listeners, the store under the state
    /// directory.
    static func configuration(_ configuration: HydrangeadConfiguration) -> HydrangeaNode.Configuration
    {
        var node = HydrangeaNode.Configuration(
            hostName: configuration.hostName,
            selfKind: PeerKind(rawValue: configuration.node.kind),
            transports: TransportSelection(
                enabled: Set(configuration.node.transports), directPathEnabled: false,
                // Its own strict port and Bonjour name beside the app (node tenancy §3.11, T0).
                lanListener: configuration.lanListenerConfiguration),
            inboundPairingPolicy: configuration.node.inboundPairingPolicy,
            durabilityStoreRoot: configuration.nodeStoreRoot,
            profile: .headless,
            alwaysOnHint: true)
        node.traceEnabled = configuration.node.traceEnabled
        // Identity, paired devices and settings live below the state directory, not in the
        // account's home: two daemons under one user stay apart, and a service account with no
        // home directory works.
        node.persistenceRoot = configuration.nodeStoreRoot
        return node
    }

    static func make(
        _ configuration: HydrangeadConfiguration, hostID: String,
        control: (any HydrangeaHostControlDelegate)?,
        sessions: HydrangeadSessionController? = nil,
        credentials: (any HydrangeaCredentialDelegate)? = nil,
        workspaceLeases: (any WorkspaceLeaseServing)? = nil,
        leaseServing: Set<WorkspaceClass> = []
    ) throws -> HydrangeaNode {
        let observation = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: hostID, hostName: configuration.hostName),
            kind: PeerKind(rawValue: configuration.node.kind), controller: sessions)
        // The credential files back the node's credential mesh: devices seal logins and keys to
        // this host; nil lands nothing.
        var delegates = HydrangeaNode.Delegates(
            hostObservation: observation, hostControl: control,
            durability: HydrangeadDurabilitySource(), dispatch: nil, credentials: credentials)
        // Lending is the daemon's opt-in (`leases.serve`): with no server or no classes the node
        // grants nothing and advertises no `canServeWorkspaceLeases`.
        delegates.workspaceLeases = workspaceLeases
        // The vault (credential vault plan §6.1, W4 step 7): entries in the node's rooted store,
        // sealed to the same key the credential files' manifest advertises. Only over the daemon's
        // own credential delegate, whose sealing key it reads.
        if let daemonCredentials = credentials as? HydrangeadCredentialDelegate {
            delegates.vault = HydrangeadVaultDelegate(credentials: daemonCredentials)
        }
        var node = Self.configuration(configuration)
        node.leaseServing = leaseServing
        return try HydrangeaNode(configuration: node, delegates: delegates)
    }
}
