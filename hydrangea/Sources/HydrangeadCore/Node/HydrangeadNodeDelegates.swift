import Foundation
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol

/// What the daemon's node reads about its host. The control scope is ``HydrangeadNodeControl``
/// (slice 2): pairing approvals through the control socket, input and starts through the session
/// controller.
struct HydrangeadNodeObservation: HydrangeaHostObservationDelegate {
    let hostInfo: HostInfo
    let kind: PeerKind

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: hostInfo, hostKind: kind,
            capabilities: WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: []),
            modelCatalog: .empty, intelligenceCatalog: .empty)
    }

    // No agent sessions run until the plugin targets land, so there is nothing to describe yet.
    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        nil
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
                enabled: Set(configuration.node.transports), directPathEnabled: false),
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
        control: (any HydrangeaHostControlDelegate)?
    ) throws -> HydrangeaNode {
        let observation = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: hostID, hostName: configuration.hostName),
            kind: PeerKind(rawValue: configuration.node.kind))
        let delegates = HydrangeaNode.Delegates(
            hostObservation: observation, hostControl: control,
            durability: HydrangeadDurabilitySource(), dispatch: nil)
        return try HydrangeaNode(
            configuration: Self.configuration(configuration), delegates: delegates)
    }
}
