import Foundation
import NucleicProtocol

@MainActor
extension AppStore {
    // Task-local test seam: fixtures inject an immutable launch snapshot without mutating the
    // process environment or shared defaults observed by concurrently constructed AppStores.
    @TaskLocal static var hydrangeaNodeRolloutOverride: HydrangeaNodeRollout?

    // Test seam: lifecycle matrix tests replace real node factories while production stays live.
    static var hydrangeaNodeServerDependenciesOverride:
        ((AppStore, HydrangeaNodeServerDependencies) -> HydrangeaNodeServerDependencies)?

    // Test seam: the legacy matrix avoids reading or writing the process Keychain.
    static var hydrangeaLegacyIdentityLoaderOverride: (() -> DeviceIdentity)?

    func resolvedHydrangeaTransportSelection() -> TransportSelection {
        var enabled = SyncTransportSetting.resolveEnabled()
        if UserDefaults.standard.bool(forKey: SyncedSettings.resolveApprovalsViaCloudKey) {
            enabled.insert(.relay)
        }
        let pushRelay = PushRelayConfig.resolve()
        return TransportSelection(
            enabled: Set(enabled.compactMap(\.hydrangeaListenerTransport)),
            directPathEnabled: DirectPathSetting.enabled(),
            relayBaseURL: RelayAccess.resolveBaseURL(),
            pushRelay: pushRelay.map {
                PushRelayConfiguration(baseURL: $0.baseURL, apnsEnvironment: $0.apnsEnv)
            })
    }

    /// Who owns the outbound mesh client for a generation this process starts. `.client` hands
    /// `PeerClient`, LAN discovery, path monitoring and dispatch correlation to the node; the
    /// earlier checkpoints keep the app's compatibility slice in `startPeerClient`.
    var hydrangeaNodeClientOwnership: HydrangeaNodeClientOwnership {
        switch hydrangeaNodeRollout {
        case .legacy, .server: .compatibilityHook
        case .client, .replicationProducer: .nodeOwned
        }
    }

    var hydrangeaNodeDurabilityOwnership: HydrangeaNodeDurabilityOwnership {
        switch hydrangeaNodeRollout {
        case .legacy, .server, .client: .compatibilityHook
        case .replicationProducer: .nodeOwned
        }
    }

    /// App-supplied client wiring. The peer-runtime, LAN-discovery and path-monitor factories
    /// stay on their live defaults (they already wrap `PeerClient`, `LANBrowser` and
    /// `MeshPathMonitor`); what only the app can provide is this device's intelligence profile
    /// and the cast/revert ports whose storage stays app-owned through 2b.
    func hydrangeaNodeClientDependencies() -> HydrangeaNodeClientDependencies {
        var dependencies = HydrangeaNodeClientDependencies.live
        dependencies.intelligenceProfile = meshIntelligenceProfile
        dependencies.castMigrationPort = HydrangeaAppStoreCastMigrationPort(store: self)
        dependencies.revertMigrationPort = HydrangeaAppStoreRevertMigrationPort(store: self)
        return dependencies
    }

    func hydrangeaNodeForStart(
        additionalListeners: [any SyncListener]
    ) -> HydrangeaNode {
        if let hydrangeaNode { return hydrangeaNode }
        if syncHostName == "Mac" { syncHostName = Host.current().localizedName ?? "Mac" }

        let configuration = HydrangeaNode.Configuration(
            hostName: syncHostName,
            selfKind: meshSelfKind,
            releaseChannel: releaseChannel,
            transports: resolvedHydrangeaTransportSelection(),
            inboundPairingPolicy: meshAutoApprovePairing ? .autoApprove : .requireApproval,
            durabilityStoreRoot: hydrangeaDurabilityStoreRoot)
        // The credential/intelligence delegates are installed for every checkpoint: the server
        // bridge routes to them only once the generation is node-owned (`.client`), so under
        // `.legacy`/`.server` they are inert and every credential call still lands on the
        // compatibility bridge exactly as it does in 2a.
        let delegates = HydrangeaNode.Delegates(
            host: self,
            durability: self,
            credentials: self,
            intelligence: HydrangeaAppStoreIntelligenceExecutor(store: self),
            transferPayloads: self)
        let selectedDurabilityRoute = hydrangeaDurabilityRoute
        let liveDurabilityFactory = HydrangeaDurabilityRuntimeFactory.live
        let durabilityRuntimeFactory = HydrangeaDurabilityRuntimeFactory {
            root, escrow, ownerDeviceID in
            precondition(
                selectedDurabilityRoute == .node,
                "The node Hydrangea service is unavailable under compatibility durability")
            return try liveDurabilityFactory.makeRuntime(root, escrow, ownerDeviceID)
        }
        let transfer = hydrangeaNodeTransferDependencies()
        let liveDependencies = HydrangeaNodeServerDependencies(
            identityLoader: .live,
            pairedStoreFactory: .live,
            pairedStoreURL: hydrangeaNodePairedStoreURL,
            listenerFactory: .live,
            tailnetFactory: .live,
            relayFactory: .live,
            hostFactory: .live,
            clock: .continuous,
            compatibilityBridge: self,
            migrationHook: self,
            supplementalListeners: additionalListeners,
            clientOwnership: hydrangeaNodeClientOwnership,
            clientDependencies: hydrangeaNodeClientDependencies(),
            durabilityOwnership: hydrangeaNodeDurabilityOwnership,
            durabilityRuntimeFactory: durabilityRuntimeFactory,
            durabilityEscrow: .live,
            ownerDeviceIDProvider: hydrangeaOwnerDeviceIDProvider,
            transferPersistence: transfer.persistence,
            transferRepository: transfer.repository,
            transferMirrorSource: transfer.mirrorSource,
            transferClaimProjection: self,
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: transfer.stagingRoot,
            // BORROWED, never constructed (HYDRANGEA_SDK_DESIGN §3.2): the app's single
            // `HydrangeaLockManager` is what makes LOCKING §11 `reservedBySession` re-entrancy work
            // across two Orchestra siblings, so the node must arbitrate on the very same table the
            // ~35 app-side call sites drive. `lockEngine` is deliberately undefaulted upstream, so
            // dropping this line is a compile error rather than a silent second lock table.
            lockEngine: lockManager)
        let dependencies = Self.hydrangeaNodeServerDependenciesOverride?(
            self, liveDependencies) ?? liveDependencies
        let node = HydrangeaNode(
            configuration: configuration,
            delegates: delegates,
            serverDependencies: dependencies)
        hydrangeaNode = node
        hydrangeaNodeDurabilityCompatibilityPort = node.durabilityCompatibilityPort
        hydrangeaNodeEventsTask = Task { [weak self, events = node.events] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .inboundPairingRequested, .inboundPairingClosed:
                    // These arrive through HydrangeaHostDelegate too. The delegate is the single
                    // UI/broadcast publisher so one request cannot be presented twice.
                    continue
                default:
                    await self.foldHydrangeaNode(event: event)
                }
            }
        }
        return node
    }

    /// Fold the node's event/snapshot/lease vocabulary into the existing AppStore observables so
    /// RemoteAccessView and both headless hosts remain unaware of the selected owner.
    func foldHydrangeaNode(
        event: HydrangeaNode.Event? = nil,
        snapshot explicitSnapshot: HydrangeaServerDiagnostics? = nil,
        lease: HydrangeaNodeServerLease? = nil
    ) async {
        if let lease {
            syncHostID = lease.identity.hostID
            syncHost = lease.host
            syncPairedStore = lease.store
            syncStopRequested = false
        }

        var snapshot = explicitSnapshot
        if let event {
            switch event {
            case .serverDiagnosticsChanged(let diagnostics):
                snapshot = diagnostics
            case .pairingWindowChanged(let window):
                hydrangeaNodePairingWindowID = window?.id
                pairingQR = window?.qrString
            case .inboundPairingRequested(let request):
                hydrangeaInboundPairingRequestID = request.requestID
                pendingMacPairRequest = MacPairRequest(
                    deviceID: request.deviceID, label: request.label)
                broadcast(.macPairRequested(WireMacPairRequest(
                    deviceID: request.deviceID, label: request.label)))
            case .inboundPairingClosed(let requestID, let reason):
                guard hydrangeaInboundPairingRequestID == requestID else { break }
                if let pendingMacPairRequest {
                    broadcast(.macPairResolved(
                        deviceID: pendingMacPairRequest.deviceID,
                        approved: reason == .approved))
                }
                hydrangeaInboundPairingRequestID = nil
                pendingMacPairRequest = nil
            case .pairedDevicesChanged(let devices):
                pairedDevices = devices.map(PairedDevice.init)
            case .clientDiagnosticsChanged(let diagnostics):
                foldHydrangeaClientDiagnostics(diagnostics)
            case .peersChanged(let peers):
                await foldHydrangeaPeerSnapshot(peers)
            case .dispatchOutcome(let outcome):
                // Diagnostics only: a matched outcome has already resumed the node-internal
                // waiter that `startDispatchedChat`/`createRemoteProject` is suspended on, so
                // the app must not re-deliver it (that would double-settle the request).
                foldHydrangeaDispatchOutcome(outcome)
            case .durabilityDiagnosticsChanged(let diagnostics):
                foldHydrangeaDurabilityDiagnostics(diagnostics)
            case .headAdvanced, .lockLedgerAdvanced:
                // Both local production and a completed generation-scoped peer observe can
                // satisfy a release fence. Wire fan-out remains wholly inside the node.
                await recheckHydrangeaLockFences()
            case .transferClaimsChanged:
                // The synchronous projection port installed the snapshot before this diagnostic
                // event was yielded. There is deliberately no second asynchronous state write.
                break
            }
        }

        if let snapshot {
            let wasRunning = syncRunning
            syncRunning = snapshot.state == .running
            syncStartInFlight = snapshot.state == .starting
            syncActiveTransports = Set(snapshot.activeTransports.map(\.syncTransportHint))
            syncTransportHealth = Dictionary(uniqueKeysWithValues: snapshot.transportRows.compactMap {
                guard $0.state != .active, let message = $0.message else { return nil }
                return ($0.transport.syncTransportHint, message)
            })

            if let tailnet = snapshot.transportRows.first(where: { $0.transport == .tailnet }) {
                switch tailnet.state {
                case .starting:
                    tailnetStatus = tailnet.message ?? "Starting…"
                case .active:
                    tailnetStatus = tailnet.message ?? "Connected"
                case .degraded:
                    tailnetStatus = tailnet.message ?? "Degraded"
                case .unavailable:
                    tailnetStatus = tailnet.message ?? "Off"
                }
                tailnetLoginURL = tailnet.loginURL
            } else {
                tailnetStatus = nil
                tailnetLoginURL = nil
            }

            hydrangeaNodePairingWindowID = snapshot.pairingWindow?.id
            pairingQR = snapshot.pairingWindow?.qrString
            pairedDevices = snapshot.pairedDevices.map(PairedDevice.init)
            if let failure = snapshot.lastError { lastError = failure.message }

            if snapshot.state != .running, lease == nil, syncStopRequested {
                syncHost = nil
                syncPairedStore = nil
            }
            if !wasRunning, snapshot.state == .running {
                meshDiag(.peer, "mesh service started",
                    detail: syncActiveTransports.map(\.label).sorted().joined(separator: ", "))
            } else if wasRunning, snapshot.state == .off {
                meshDiag(.peer, "mesh service stopped")
            }
        }

        if lease != nil || event?.containsPairedDevices == true {
            let previousInbound = inboundConnectedDeviceIDs
            if let syncHost {
                inboundConnectedDeviceIDs = await syncHost.connectedDeviceIDs()
                recordInboundDeviceChanges(from: previousInbound, to: inboundConnectedDeviceIDs)
            }
        }
    }
}

// MARK: - Checkpoint 2b client folding

@MainActor
extension AppStore {
    /// Fold the node's outbound-client state. The client has no observable of its own yet, so a
    /// failure surfaces on `lastError` and running/off transitions land in mesh diagnostics —
    /// deduped, because the node republishes diagnostics on every presence update.
    func foldHydrangeaClientDiagnostics(_ diagnostics: HydrangeaClientDiagnostics) {
        if let failure = diagnostics.lastError { lastError = failure.message }
        guard diagnostics.state != hydrangeaNodeClientState else { return }
        hydrangeaNodeClientState = diagnostics.state
        switch diagnostics.state {
        case .running:
            meshDiag(.peer, "mesh client started", detail: "\(diagnostics.peerCount) peers")
        case .off:
            meshDiag(.peer, "mesh client stopped")
        case .starting:
            break
        }
    }

    func foldHydrangeaDurabilityDiagnostics(_ diagnostics: HydrangeaDurabilityDiagnostics) {
        if let failure = diagnostics.lastError { lastError = failure.message }
        guard diagnostics != hydrangeaDurabilityDiagnostics else { return }
        let previousState = hydrangeaDurabilityDiagnostics.state
        hydrangeaDurabilityDiagnostics = diagnostics
        if previousState != diagnostics.state {
            switch diagnostics.state {
            case .running:
                meshDiag(.peer, "Hydrangea durability started",
                    detail: diagnostics.producerGenerationID.map(String.init))
            case .off:
                meshDiag(.peer, "Hydrangea durability stopped")
            }
        }
    }

    /// Replace the app's peer table from a node snapshot. `meshPeers` remains the one surface
    /// every existing reader (sidebar, dispatcher, transfer pickers, Settings) looks at, so this
    /// runs exactly the consumer body `startPeerClient`'s presence task runs under `.server` —
    /// the app stays the temporary event consumer while the node owns the presence stream.
    func foldHydrangeaPeerSnapshot(_ snapshot: HydrangeaPeerSnapshot) async {
        let peers = snapshot.peers.map(PeerClient.PeerPresence.init)
        recordMeshPeerChanges(from: meshPeers, to: peers)
        meshPeers = peers
        refreshHydrangeaMirrors()
        trackCloudRunnerDisconnects(peers)
        await reconcileTranscriptSync()
        if hydrangeaDurabilityRoute == .compatibilityService {
            await reconcileHydrangeaSync()
        }
    }

    /// Diagnostics only. The node emits this *after* resuming the waiter the corresponding
    /// `startDispatchedChat`/`createRemoteProject` call is suspended on, so the app must not
    /// deliver it anywhere — under `.client` the app keeps no waiter maps at all.
    func foldHydrangeaDispatchOutcome(_ outcome: HydrangeaDispatchOutcome) {
        switch outcome {
        case .chatStarted(_, let peerDeviceID, let started):
            meshDiag(.dispatch, "node correlated chatStarted",
                detail: "peer \(peerDeviceID.prefix(8)) request \(started.requestID)")
        case .projectCreated(_, let peerDeviceID, let created):
            meshDiag(.dispatch, "node correlated projectCreated",
                detail: "peer \(peerDeviceID.prefix(8)) request \(created.requestID ?? "-")")
        }
    }

    /// The `.client` counterpart to `stopHydrangeaNodeClientSlice`: the node owns `PeerClient`,
    /// LAN discovery, path monitoring and the presence/address tasks for this generation, so the
    /// app tears down only what it installed in `nodeClientDidCommit` plus its own cloud-prune
    /// bookkeeping. `meshPeers` is cleared by the node's closing empty peer snapshot.
    func stopHydrangeaNodeOwnedClientSlice() async {
        syncStopRequested = true
        transcriptSyncTicker?.cancel()
        transcriptSyncTicker = nil
        transcriptSyncCoordinator = nil
        if hydrangeaDurabilityRoute == .compatibilityService {
            compatibilityHydrangeaService.deactivateReplication()
        }
        cloudTombstonePruneTask?.cancel()
        cloudTombstonePruneTask = nil
        cloudPeerDisconnectedSince = [:]
        hydrangeaNodeClientLease = nil
        lastGossipedRoster = nil
    }
}

extension AppStore: HydrangeaNode2aMigrationHook {
    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let snapshot = await hydrangeaNode?.diagnostics.serverSnapshot()
        await foldHydrangeaNode(snapshot: snapshot, lease: lease)
        // Under `.client` the node starts its own client for this generation; the app's
        // compatibility client must not also come up (two PeerClients on one identity).
        guard hydrangeaNodeClientOwnership == .compatibilityHook else { return }
        await startPeerClient(identity: lease.identity, store: lease.store, host: lease.host)
    }

    /// Installs the app-owned transcript slice that outlives the client migration. `.client`
    /// additionally retains compatibility Hydrangea replication; `.replicationProducer` leaves
    /// replication, its observer, and its reconcile task exclusively inside the node.
    func nodeClientDidCommit(_ lease: HydrangeaNodeClientCompatibilityLease) async {
        guard hydrangeaNodeClientOwnership == .nodeOwned else { return }
        hydrangeaNodeClientLease = lease
        syncStopRequested = false
        // Mesh dispatch: (re)announce this host's presence card now the mesh is up.
        publishRunnerPresence()
        // Full-transcript mesh sync: mirror peers' active-session transcripts so they open with
        // full history. The fetch closure dials the peer through the leased client surface.
        let coordinator = TranscriptSyncCoordinator(
            mirrorStore: mirrorStore
        ) { [weak lease] sessionID, afterSeq, deviceID in
            guard let lease else {
                return AsyncStream<PeerClient.TranscriptFetchUpdate> { $0.finish() }
            }
            return await lease.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
        }
        transcriptSyncCoordinator = coordinator
        if hydrangeaDurabilityRoute == .compatibilityService {
            // Hydrangea replication (HYDRANGEA_SHARDING §8.2): same binding as the
            // compatibility slice, with every hop revalidated against this generation.
            compatibilityHydrangeaService.activateReplication(
                transport: HydrangeaSyncCoordinator.PeerTransport(
                    fetchHeads: { [weak lease] peer, project in
                        await lease?.fetchHydrangeaHeads(projectUUID: project, from: peer)
                    },
                    fetchManifests: { [weak lease] peer, project, ids in
                        await lease?.fetchHydrangeaManifests(
                            ids: ids, projectUUID: project, from: peer) ?? [:]
                    },
                    fetchShards: { [weak lease] peer, project, ids in
                        await lease?.fetchHydrangeaShards(
                            ids: ids, projectUUID: project, from: peer) ?? [:]
                    },
                    transportClass: { [weak self] peer in
                        await self?.hydrangeaTransportClass(of: peer) ?? .direct
                    }))
            await lease.setHydrangeaHeadObserver { [weak self] head, deviceID in
                await self?.handleHydrangeaHeadPush(head, from: deviceID)
            }
        }
        // Periodic re-scan catches gaps missed between broadcasts / after a transient failure.
        transcriptSyncTicker?.cancel()
        transcriptSyncTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(90))
                guard let self, !Task.isCancelled else { break }
                await self.reconcileTranscriptSync()
                if self.hydrangeaDurabilityRoute == .compatibilityService {
                    await self.reconcileHydrangeaSync()
                }
            }
        }
    }

    func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {
        switch notice.clientOwnership {
        case .compatibilityHook:
            await nodeServerWillStop(generationID: notice.generationID)
        case .nodeOwned:
            await stopHydrangeaNodeOwnedClientSlice()
        }
    }

    func nodeServerWillStop(generationID: UInt64) async {
        await stopHydrangeaNodeClientSlice()
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        await foldHydrangeaNode(event: .pairedDevicesChanged(devices))
    }
}

extension AppStore: HydrangeaDurabilityDataSource {
    public func capturableSessions() async -> [HydrangeaService.SessionInput] {
        await hydrangeaCapturableSessionInputs()
    }

    public func projectInputs() async -> [HydrangeaService.ProjectInput] {
        hydrangeaDurabilityProjectInputs()
    }

    public func lockContexts() async -> [HydrangeaLockContext] {
        await hydrangeaLockContextBatch()
    }

    public func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        await runHydrangeaLockGrantPreparation(batch)
    }
}

extension AppStore: HydrangeaHostDelegate {
    public func inboundPairingConfirmationRequested(
        _ request: HydrangeaInboundPairingRequest
    ) async {
        await foldHydrangeaNode(event: .inboundPairingRequested(request))
    }

    public func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        await foldHydrangeaNode(event: .inboundPairingClosed(
            requestID: requestID, reason: reason))
    }

    public func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: hostInfo,
            hostKind: hostKind,
            capabilities: capabilities,
            modelCatalog: modelCatalog,
            intelligenceCatalog: intelligenceCatalog,
            releaseChannel: releaseChannel)
    }

    public func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await snapshot(id, sinceSeq: sinceSeq)
    }

    public func transcriptBatch(
        _ id: SessionID,
        afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? {
        guard let batch = await transcriptEvents(id, afterSeq: afterSeq) else { return nil }
        return HydrangeaTranscriptBatch(
            header: batch.header, revertEpoch: batch.revertEpoch, events: batch.events)
    }

    public func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        AsyncStream { continuation in
            Task { [weak self] in
                await self?.beginAgentLogin(request, from: deviceID) { message in
                    switch message {
                    case .agentLoginChallenge(let challenge):
                        continuation.yield(.challenge(challenge))
                    case .agentLoginResult(let result):
                        continuation.yield(.result(result))
                        continuation.finish()
                    default:
                        break
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.cancelAgentLogin(requestID: request.requestID) }
            }
        }
    }

    public func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        let upstream: AsyncStream<HostBroadcast> = await (self as any SyncHostBridge).broadcasts()
        return AsyncStream { continuation in
            let task = Task {
                for await event in upstream {
                    if let projected = event.hydrangeaHostEvent {
                        continuation.yield(projected)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension SyncTransportHint {
    var hydrangeaListenerTransport: ListenerTransport? {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        case .direct: nil
        }
    }
}

private extension ListenerTransport {
    var syncTransportHint: SyncTransportHint {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        }
    }
}

private extension PairedDevice {
    init(_ device: HydrangeaPairedDevice) {
        self.init(
            deviceID: device.deviceID,
            label: device.label,
            staticPublicKey: device.staticPublicKey,
            scope: device.scope,
            pushToken: device.pushToken,
            pairedAt: device.pairedAt,
            lastSeenAt: device.lastSeenAt,
            kind: device.kind,
            capabilities: device.capabilities,
            addresses: device.addresses,
            relayMembershipToken: device.relayMembershipToken,
            relayURL: device.relayURL)
    }
}

private extension HydrangeaNode.Event {
    var containsPairedDevices: Bool {
        if case .pairedDevicesChanged = self { return true }
        return false
    }
}

private extension HostBroadcast {
    var hydrangeaHostEvent: HydrangeaHostEvent? {
        switch self {
        case .events(let sessionID, let events): .events(sessionID: sessionID, events: events)
        case .approvalRequested(let request): .approvalRequested(request)
        case .approvalResolved(let resolution): .approvalResolved(resolution)
        case .sessionUpdated(let summary): .sessionUpdated(summary)
        case .sessionList(let summaries): .sessionListChanged(summaries)
        case .dashboard(let snapshot): .dashboardChanged(snapshot)
        case .toolSummaries(let sessionID, let summaries):
            .toolSummariesChanged(sessionID: sessionID, summaries: summaries)
        case .transcriptReverted(let sessionID, let throughSeq, let revertEpoch):
            .transcriptReverted(
                sessionID: sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch)
        case .intelligenceCatalog(let catalog): .intelligenceCatalogChanged(catalog)
        default: nil
        }
    }
}

// MARK: - Node delegates (checkpoint 2b)

private extension PeerClient.PeerPresence {
    /// The inverse of `MeshPeer.init(_:)` — the node projects presence out, the app folds it
    /// back so `meshPeers` (and every one of its readers) keeps its existing element type.
    init(_ peer: MeshPeer) {
        self.init(
            deviceID: peer.deviceID,
            label: peer.label,
            kind: peer.kind,
            connected: peer.connected,
            transport: peer.transport,
            grantedScope: peer.grantedScope,
            remotePeers: peer.remotePeers,
            sessions: peer.sessions,
            dashboard: peer.dashboard,
            canReceiveSessionTransfer: peer.canReceiveSessionTransfer,
            canAcknowledgeDispatch: peer.canAcknowledgeDispatch,
            canTransferOnRequest: peer.canTransferOnRequest,
            lastError: peer.lastError)
    }
}

/// The app-owned half of the credential mesh, exactly as `startPeerClient` wires it today. The
/// node owns tombstone merge/record/gossip under `.client`; this delegate only reads, seals,
/// lands and deletes *material*. `runnerPoolCredential`, `mergeRunnerPoolCredential`,
/// `providerAuthStatuses`, `beginAgentLogin`, `deliverAgentLoginCallback` and `cancelAgentLogin`
/// are satisfied by AppStore's existing bridge implementations.
extension AppStore: HydrangeaCredentialDelegate {
    /// What this device holds. The node filters suppressed records and attaches its own
    /// tombstones, so the app returns its raw manifest.
    public func credentialManifest(
        tombstones: [CredentialTombstone]
    ) async -> CredentialManifest? {
        let deviceID = credentialProviderDeviceID
        return await Task.detached(priority: .userInitiated) {
            // Keychain reads stay off the main actor (the Settings beach-ball lesson).
            CredentialProvider(deviceID: deviceID).manifest()
        }.value
    }

    public func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        let deviceID = credentialProviderDeviceID
        return await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID).sealedEnvelope(for: need)
        }.value
    }

    /// A runner mirrored a rotated credential back (`credentialUpdate`).
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        let deviceID = credentialProviderDeviceID
        let landed = await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID).landUpdate(envelope)
        }.value
        if !landed.isEmpty { noteCredentialUpdateLanded(landed) }
        return HydrangeaCredentialLandingResult(landedKinds: landed)
    }

    /// Freshness of what this device actually holds, so the node can absorb it into a deletion
    /// before recording — the app-side equivalent of `applyTombstones`' absorption step.
    public func credentialRevisionStamps(
        for kinds: [CredentialKind]
    ) async -> [HydrangeaCredentialRevisionStamp] {
        let deviceID = credentialProviderDeviceID
        return await Task.detached(priority: .userInitiated) {
            let provider = CredentialProvider(deviceID: deviceID)
            return kinds.compactMap { kind in
                provider.heldFreshness(of: kind).map {
                    HydrangeaCredentialRevisionStamp(kind: kind, updatedAt: $0)
                }
            }
        }.value
    }

    /// Delete only. The node has already merged, absorbed and recorded these tombstones and
    /// will gossip them itself, so this is `applyCredentialRevocation`'s material half: clear
    /// the provider's stores plus (on a runner) the landed files, forget the mirror digests,
    /// and re-push auth status so every device's Agent Accounts view converges.
    public func deleteCredentialMaterial(
        _ batch: HydrangeaCredentialDeletionBatch
    ) async {
        let tombstones = batch.tombstones
        guard !tombstones.isEmpty else { return }
        let deviceID = credentialProviderDeviceID
        let vault = runnerCredentialVault
        await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID).deleteLocalMaterial(for: tombstones)
            if let vault {
                for stone in tombstones { vault.remove(stone.kind) }
            }
        }.value
        // A deleted kind must not be "mirrored back" from a digest ghost.
        for stone in tombstones { credentialMirrorDigests[stone.kind] = nil }
        print("nucleic: credential deleted mesh-wide: "
            + Set(tombstones.map(\.kind.rawValue)).sorted().joined(separator: ", "))
        await rebroadcastAgentAuthStatus()
    }

    public func credentialNeed(
        tombstones: [CredentialTombstone]
    ) async -> WireCredentialNeed? {
        await credentialNeed()
    }

    /// A device sealed credentials to this host (`ClientMsg.credentialProvision`). The app's
    /// landing path reports per-record outcomes only in its log — and the node discards this
    /// result — so the envelope's kinds are the honest summary of what was attempted.
    public func landCredentialProvision(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        await receiveCredentialProvision(envelope, from: deviceID)
        return HydrangeaCredentialLandingResult(landedKinds: envelope.records.map(\.kind))
    }

    /// Provenance for every credential read/write: the sync host identity when it has been
    /// resolved, else the same durable host identity `startPeerClient` passes today.
    private var credentialProviderDeviceID: String {
        syncHostID ?? syncHostName
    }
}

/// `HydrangeaRequestOptions` carries a wire-friendly `Double`, so the app's existing
/// `Duration` timeouts (180s clone, 10s dispatch) cross the boundary without being restated.
extension Duration {
    var hydrangeaSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// Renders a delegated intelligence job on this Mac's provider (HYDRANGEA_RUNNER §5). The
/// heuristic fallback answers with an error result, so a runner falls back immediately.
struct HydrangeaAppStoreIntelligenceExecutor: HydrangeaIntelligenceExecutor {
    weak var store: AppStore?

    func execute(_ request: WireIntelligenceRequest) async -> WireIntelligenceResult {
        let provider: any IntelligenceProviding = await store?.intelligence ?? HeuristicIntelligence()
        return await IntelligenceDelegateExecutor.execute(request, provider: provider)
    }
}

/// Mesh casting stays app-owned during 2b: the node subscribes dialed peers with the app's
/// cursors and routes what arrives into the app's single ingest path.
struct HydrangeaAppStoreCastMigrationPort: HydrangeaNodeCastMigrationPort {
    weak var store: AppStore?

    func subscriptionCursors() async -> [CastCursor] {
        await store?.castSubscribeCursors() ?? []
    }

    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {
        await store?.ingestPeerCasts(event, from: deviceID)
    }
}

/// Transcript revert/undo stays app-owned during 2b: a peer's revert drops the reverted tail
/// from any mirror this Mac holds for it.
struct HydrangeaAppStoreRevertMigrationPort: HydrangeaNodeRevertMigrationPort {
    weak var store: AppStore?

    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async {
        await store?.applyPeerRevert(
            sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch, from: deviceID)
    }
}
