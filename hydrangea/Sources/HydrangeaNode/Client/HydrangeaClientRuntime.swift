import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaMirror

/// Permanent transfer transport. It binds directly to the currently committed node client and
/// never calls through the legacy selector helper.
actor HydrangeaNodeTransferTransport: HydrangeaTransferTransport {
    private struct Generation {
        let id: UInt64
        let runtime: any HydrangeaPeerClientRuntime
    }

    private var generation: Generation?
    private var openGenerations: [String: Generation] = [:]

    func install(runtime: any HydrangeaPeerClientRuntime, generationID: UInt64) {
        generation = Generation(id: generationID, runtime: runtime)
    }

    func retire(generationID: UInt64) async {
        guard generation?.id == generationID else { return }
        generation = nil
        let retiring = openGenerations.filter { $0.value.id == generationID }
        for (deviceID, generation) in retiring {
            openGenerations[deviceID] = nil
            await generation.runtime.closeTransferChannel(to: deviceID)
        }
    }

    func openChannel(to deviceID: String) async -> (any TransferChannel)? {
        if let stale = openGenerations.removeValue(forKey: deviceID) {
            await stale.runtime.closeTransferChannel(to: deviceID)
        }
        guard let current = generation else { return nil }
        let peers = await current.runtime.presences()
        guard generation?.id == current.id,
              let peer = peers.first(where: { $0.deviceID == deviceID }),
              peer.connected,
              peer.kind.canOwnSessions,
              peer.canReceiveSessionTransfer,
              await current.runtime.canTransfer(to: deviceID),
              generation?.id == current.id
        else { return nil }
        let channel = await current.runtime.openTransferChannel(to: deviceID)
        guard generation?.id == current.id else {
            if channel != nil { await current.runtime.closeTransferChannel(to: deviceID) }
            return nil
        }
        if channel != nil { openGenerations[deviceID] = current }
        return channel
    }

    func closeTransferChannel(to deviceID: String) async {
        guard let opened = openGenerations.removeValue(forKey: deviceID) else { return }
        await opened.runtime.closeTransferChannel(to: deviceID)
    }
}

/// The node-facing subset of `PeerClient`. Keeping the concrete actor behind this seam lets the
/// portable lifecycle tests suspend handler installation, start, and outbound pairing without
/// loading Network.framework or exposing a lifecycle-capable client to the app.
protocol HydrangeaPeerClientRuntime: Sendable {
    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async
    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async
    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async
    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async
    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async
    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async
    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async
    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async
    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async

    func setLocalAddresses(_ addresses: PeerAddresses?) async
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]>
    func stop() async
    func presences() async -> [PeerClient.PeerPresence]
    func reconcile() async
    func pair(with code: String) async throws -> PeerClient.PeerPresence
    func pushRoster(_ push: MeshRosterPush) async
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async
    func networkPathChanged() async

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate>
    func closeRemoteSession() async
    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async
    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> Bool
    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate>
    func canTransfer(to deviceID: String) async -> Bool
    func openTransferChannel(
        to deviceID: String
    ) async -> (any TransferChannel)?
    func closeTransferChannel(to deviceID: String) async
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]?
    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data]
    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data]
    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome?
    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool
    func refreshAfterWake(reconnectStaleTransports: Bool) async
}

private struct HydrangeaLivePeerClientRuntime: HydrangeaPeerClientRuntime {
    let client: PeerClient

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async { await client.setMeshRosterHandler(handler) }

    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async { await client.setRunnerPoolCredentialHandler(handler) }

    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async {
        await client.setCredentialHandlers(
            manifest: manifest,
            seal: seal,
            landUpdate: landUpdate,
            landRevocation: landRevocation)
    }

    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async { await client.setIntelligenceExecutor(handler) }

    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async { await client.setCastHandlers(cursors: cursors, ingest: ingest) }

    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async { await client.setRevertHandler(handler) }

    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async { await client.setChatStartedHandler(handler) }

    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async { await client.setProjectCreatedHandler(handler) }

    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async { await client.setAppMessageHandler(handler) }

    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        await client.setLocalAddresses(addresses)
    }
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> { await client.start() }
    func stop() async { await client.stop() }
    func presences() async -> [PeerClient.PeerPresence] { await client.presences() }
    func reconcile() async { await client.reconcile() }
    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        try await client.pair(with: code)
    }
    func pushRoster(_ push: MeshRosterPush) async { await client.pushRoster(push) }
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        await client.pushCredentialRevocation(tombstones)
    }
    func networkPathChanged() async { await client.networkPathChanged() }

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await client.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
    }
    func closeRemoteSession() async { await client.closeRemoteSession() }
    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async { await client.sendRemoteInput(input, to: sessionID, on: deviceID) }
    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async { await client.respondRemoteApproval(id, decision, on: deviceID) }
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> Bool {
        await client.sendCommand(message, to: deviceID)
    }
    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await client.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }
    func canTransfer(to deviceID: String) async -> Bool {
        await client.canTransfer(to: deviceID)
    }
    func openTransferChannel(
        to deviceID: String
    ) async -> (any TransferChannel)? {
        await client.openTransferChannel(to: deviceID)
    }
    func closeTransferChannel(to deviceID: String) async {
        await client.closeTransferChannel(to: deviceID)
    }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { await client.setHydrangeaHeadObserver(observer) }
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        await client.fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaManifests(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaShards(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await client.hydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued)
    }
    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool {
        await client.hydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID)
    }
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        await client.refreshAfterWake(reconnectStaleTransports: reconnectStaleTransports)
    }
}

/// Async factory by design: node tests can suspend construction to exercise stop/start races.
struct HydrangeaPeerRuntimeFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config
    ) async throws -> any HydrangeaPeerClientRuntime
    private var makeLiveRuntime: (@Sendable (
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config,
        _ storageAdvertisement: @escaping @Sendable () async -> WireHydrangeaStoragePresence?
    ) async throws -> any HydrangeaPeerClientRuntime)?

    init(_ makeRuntime: @escaping @Sendable (
        UInt64, DeviceIdentity, any PairedDeviceStore, (any PeerDiscovery)?, PeerClient.Config
    ) async throws -> any HydrangeaPeerClientRuntime) {
        self.makeRuntime = makeRuntime
        self.makeLiveRuntime = nil
    }

    private init(live makeLiveRuntime: @escaping @Sendable (
        UInt64, DeviceIdentity, any PairedDeviceStore, (any PeerDiscovery)?, PeerClient.Config,
        @escaping @Sendable () async -> WireHydrangeaStoragePresence?
    ) async throws -> any HydrangeaPeerClientRuntime) {
        self.makeRuntime = { generationID, identity, store, discovery, config in
            try await makeLiveRuntime(generationID, identity, store, discovery, config, { nil })
        }
        self.makeLiveRuntime = makeLiveRuntime
    }

    func makeRuntimeWithStorageAdvertisement(
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config,
        storageAdvertisement: @escaping @Sendable () async -> WireHydrangeaStoragePresence?
    ) async throws -> any HydrangeaPeerClientRuntime {
        guard let makeLiveRuntime else {
            return try await makeRuntime(generationID, identity, store, discovery, config)
        }
        return try await makeLiveRuntime(
            generationID, identity, store, discovery, config, storageAdvertisement)
    }

    static let live = HydrangeaPeerRuntimeFactory(live: {
        _, identity, store, discovery, config, storageAdvertisement in
        HydrangeaLivePeerClientRuntime(client: PeerClient(
            identity: identity,
            store: store,
            dialer: MacPeerDialer(),
            config: config,
            discovery: discovery,
            rendezvousDiscovery:
                (discovery as? any HydrangeaLANDiscoveryRuntime)?.rendezvousDiscovery,
            storageAdvertisement: storageAdvertisement))
    })
}

protocol HydrangeaLANDiscoveryRuntime: PeerLANBrowsing, PeerDiscovery {
    var rendezvousDiscovery: HydrangeaRendezvousDiscovery? { get }
    func start() async
    func stop() async
    func restart() async
}

extension HydrangeaLANDiscoveryRuntime {
    var rendezvousDiscovery: HydrangeaRendezvousDiscovery? { nil }

    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard let endpoint = await endpoint(forFingerprint: fingerprint) else { return [] }
        return [endpoint]
    }

    func restart() async {
        await stop()
        await start()
    }
}

private final class HydrangeaLiveLANDiscoveryRuntime: HydrangeaLANDiscoveryRuntime,
    @unchecked Sendable
{
    #if canImport(Network)
    private let browser: LANBrowser
    private let wideArea: WideAreaDiscovery?
    #endif
    let rendezvousDiscovery: HydrangeaRendezvousDiscovery?
    private let aggregator: PeerDiscoveryAggregator

    init(
        domains: [String] = DiscoveryDomainConfiguration.resolveDomains(),
        rendezvousClient: HydrangeaRendezvousClient = HydrangeaRendezvousClient()
    ) {
        let rendezvous = HydrangeaRendezvousDiscovery(client: rendezvousClient)
        self.rendezvousDiscovery = rendezvous
        #if canImport(Network)
        let browser = LANBrowser()
        let wideArea = domains.isEmpty ? nil : WideAreaDiscovery(domains: domains)
        self.browser = browser
        self.wideArea = wideArea
        var sources: [any PeerDiscovery] = [browser]
        if let wideArea { sources.append(wideArea) }
        sources.append(rendezvous)
        #else
        _ = domains
        let sources: [any PeerDiscovery] = [rendezvous]
        #endif
        self.aggregator = PeerDiscoveryAggregator(
            sources: sources,
            sourceDeadline: .seconds(2.5))
    }

    func start() async {
        #if canImport(Network)
        browser.start()
        wideArea?.start()
        #endif
    }
    func stop() async {
        #if canImport(Network)
        browser.stop()
        wideArea?.stop()
        #endif
    }
    func restart() async {
        #if canImport(Network)
        browser.restart()
        wideArea?.restart()
        #endif
    }
    func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        await endpoints(forFingerprint: fingerprint).first
    }
    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        await aggregator.endpoints(forFingerprint: fingerprint)
    }
}

/// Async factory by design: tests can hold discovery creation at a deterministic suspension point.
struct HydrangeaLANDiscoveryFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64
    ) async -> (any HydrangeaLANDiscoveryRuntime)?

    static let live = HydrangeaLANDiscoveryFactory { _ in
        HydrangeaLiveLANDiscoveryRuntime()
    }
}

protocol HydrangeaPathMonitorRuntime: Sendable {
    func start() async
    func stop() async
}

#if canImport(Network)
private final class HydrangeaLivePathMonitorRuntime: HydrangeaPathMonitorRuntime,
    @unchecked Sendable
{
    private let monitor: MeshPathMonitor
    init(onChange: @escaping @Sendable () -> Void) {
        monitor = MeshPathMonitor(onChange: onChange)
    }
    func start() async { monitor.start() }
    func stop() async { monitor.stop() }
}
#endif

/// Async factory by design: tests can suspend path-monitor creation independently of the client.
struct HydrangeaPathMonitorFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64,
        _ onChange: @escaping @Sendable () -> Void
    ) async -> (any HydrangeaPathMonitorRuntime)?

    static let live = HydrangeaPathMonitorFactory { _, onChange in
        #if canImport(Network)
        HydrangeaLivePathMonitorRuntime(onChange: onChange)
        #else
        nil
        #endif
    }
}

/// Private app migration ports for data ownership that intentionally remains outside 2b.
protocol HydrangeaNodeCastMigrationPort: Sendable {
    func subscriptionCursors() async -> [CastCursor]
    func runnerPresenceSnapshot() async -> [String: RunnerPresence]
    func publishRunnerPresence(_ presence: RunnerPresence) async
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext]
    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async
    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async
}

protocol HydrangeaNodeRevertMigrationPort: Sendable {
    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async
}

private struct HydrangeaNoopNodeCastMigrationPort: HydrangeaNodeCastMigrationPort {
    func subscriptionCursors() async -> [CastCursor] { [] }
    func runnerPresenceSnapshot() async -> [String: RunnerPresence] { [:] }
    func publishRunnerPresence(_ presence: RunnerPresence) async {}
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] { [] }
    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async {}
    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {}
}

private struct HydrangeaNoopNodeRevertMigrationPort: HydrangeaNodeRevertMigrationPort {
    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async {}
}

struct HydrangeaNodeClientDependencies: Sendable {
    var peerRuntimeFactory: HydrangeaPeerRuntimeFactory = .live
    var discoveryFactory: HydrangeaLANDiscoveryFactory = .live
    var pathMonitorFactory: HydrangeaPathMonitorFactory = .live
    var intelligenceProfile: IntelligenceWorkerProfile?
    var castMigrationPort: any HydrangeaNodeCastMigrationPort =
        HydrangeaNoopNodeCastMigrationPort()
    var revertMigrationPort: any HydrangeaNodeRevertMigrationPort =
        HydrangeaNoopNodeRevertMigrationPort()
    /// Borrowed, never constructed (HYDRANGEA_SDK_DESIGN §3.2): the app owns the single
    /// `TranscriptMirrorStore` for the process lifetime and hands it in only when the node is to
    /// own mirroring. `nil` — the default — means no mirror policy is constructed for the
    /// generation at all, so mirroring stays exactly where it is.
    var mirrorStore: TranscriptMirrorStore?

    static let live = HydrangeaNodeClientDependencies()
}
