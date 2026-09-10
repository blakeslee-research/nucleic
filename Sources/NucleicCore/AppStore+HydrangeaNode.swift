import Foundation
import NucleicProtocol

/// Narrow node-owned settings facade. It exists so app consumers cannot accidentally regain a
/// direct UserDefaults authority while the legacy mirror remains writable for rollback.
public struct HydrangeaSettingsNodeStore: Sendable {
    private let loadSnapshot: @Sendable () async throws -> HydrangeaSettingsSnapshot
    private let applyPatch:
        @Sendable (HydrangeaSettingsPatch) async throws -> HydrangeaSettingsSnapshot

    init(node: HydrangeaNode) {
        self.init(
            loadSnapshot: { try await node.settings() },
            applyPatch: { try await node.applySettings($0) })
    }

    init(
        loadSnapshot: @escaping @Sendable () async throws -> HydrangeaSettingsSnapshot,
        applyPatch: @escaping @Sendable (HydrangeaSettingsPatch) async throws
            -> HydrangeaSettingsSnapshot
    ) {
        self.loadSnapshot = loadSnapshot
        self.applyPatch = applyPatch
    }

    public func load() async throws -> HydrangeaSettingsSnapshot {
        try await loadSnapshot()
    }

    public func apply(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        try await applyPatch(patch)
    }
}

@MainActor
extension AppStore {
    // Test seam: lifecycle matrix tests replace real node factories while production stays live.
    static var hydrangeaNodeServerDependenciesOverride:
        ((AppStore, HydrangeaNodeServerDependencies) -> HydrangeaNodeServerDependencies)?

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

    /// App-supplied client wiring. The peer-runtime, LAN-discovery and path-monitor factories
    /// stay on their live defaults (they already wrap `PeerClient`, `LANBrowser` and
    /// `MeshPathMonitor`); what only the app can provide is this device's intelligence profile
    /// and the cast/revert ports whose storage stays app-owned through 2b.
    func hydrangeaNodeClientDependencies() -> HydrangeaNodeClientDependencies {
        var dependencies = HydrangeaNodeClientDependencies.live
        dependencies.intelligenceProfile = meshIntelligenceProfile
        dependencies.castMigrationPort = HydrangeaAppStoreCastMigrationPort(store: self)
        dependencies.revertMigrationPort = HydrangeaAppStoreRevertMigrationPort(store: self)
        // The app keeps constructing and owning the one `TranscriptMirrorStore`; the node borrows
        // that same actor instance for the generation it starts.
        dependencies.mirrorStore = mirrorStore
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
        // The credential/intelligence delegates the node routes every credential and intelligence
        // call to once its generation commits.
        let delegates = HydrangeaNode.Delegates(
            host: self,
            durability: self,
            dispatch: self,
            appMessages: self,
            credentials: self,
            intelligence: HydrangeaAppStoreIntelligenceExecutor(store: self),
            transferPayloads: self)
        let durabilityRuntimeFactory = HydrangeaDurabilityRuntimeFactory.live
        let transfer = hydrangeaNodeTransferDependencies()
        let liveDependencies = HydrangeaNodeServerDependencies(
            identityLoader: .live(
                secretStore: hydrangeaPersistenceRuntime.identitySecretStore),
            pairedStoreFactory: .live,
            pairedStoreURL: hydrangeaPersistenceRuntime.pairedDevicesURL,
            listenerFactory: .live,
            tailnetFactory: .live,
            relayFactory: .live(
                secretStore: hydrangeaPersistenceRuntime.identitySecretStore),
            hostFactory: .live,
            clock: .continuous,
            persistenceRuntime: hydrangeaPersistenceRuntime,
            hostBridge: self,
            migrationHook: self,
            supplementalListeners: additionalListeners,
            clientDependencies: hydrangeaNodeClientDependencies(),
            durabilityRuntimeFactory: durabilityRuntimeFactory,
            durabilityEscrow: .live,
            ownerDeviceIDProvider: hydrangeaOwnerDeviceIDProvider,
            transferPersistence: transfer.persistence,
            transferRepository: transfer.repository,
            transferMirrorSource: transfer.mirrorSource,
            transferClaimProjection: self,
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: transfer.stagingRoot,
            // Borrowed on the same terms as `lockEngine` below: one `TranscriptMirrorStore` per
            // process, constructed by the app, handed to the node for the generation it starts.
            mirrorStore: mirrorStore,
            // BORROWED, never constructed (HYDRANGEA_SDK_DESIGN §3.2): the app's single
            // `HydrangeaLockManager` is what makes LOCKING §11 `reservedBySession` re-entrancy work
            // across two Orchestra siblings, so the node must arbitrate on the very same table the
            // ~35 app-side call sites drive. `lockEngine` is deliberately undefaulted upstream, so
            // dropping this line is a compile error rather than a silent second lock table.
            lockEngine: lockManager)
        let dependencies = Self.hydrangeaNodeServerDependenciesOverride?(
            self, liveDependencies) ?? liveDependencies
        let node: HydrangeaNode
        do {
            try HydrangeaNode.validate(configuration: configuration, delegates: delegates)
            node = HydrangeaNode(
                configuration: configuration,
                delegates: delegates,
                serverDependencies: dependencies)
        } catch {
            // Unreachable: the full app always installs itself as the dispatch delegate. A throw
            // means the required construction ledger regressed during a merge.
            preconditionFailure("Hydrangea node configuration rejected: \(error)")
        }
        hydrangeaNode = node
        hydrangeaSettingsNodeStore = HydrangeaSettingsNodeStore(node: node)
        hydrangeaDurabilityPort = node.durabilityPort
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
                guard !retiredMacPairRequestIDs.contains(request.requestID) else { break }
                if macPairApprovalState.request?.requestID == request.requestID { break }
                guard case .closed = macPairApprovalState else { break }
                let projected = MacPairRequest(
                    requestID: request.requestID,
                    deviceID: request.deviceID,
                    label: request.label,
                    staticPublicKey: request.staticPublicKey)
                macPairApprovalState = .awaiting(projected)
                pendingMacPairRequest = projected
                broadcast(.macPairRequested(WireMacPairRequest(
                    deviceID: request.deviceID,
                    label: request.label,
                    requestID: request.requestID)))
            case .inboundPairingClosed(let requestID, let reason):
                retireMacPairRequestID(requestID)
                guard let request = macPairApprovalState.request,
                      request.requestID == requestID
                else { break }
                broadcast(.macPairResolved(
                    deviceID: request.deviceID,
                    approved: reason == .approved))
                macPairApprovalState = .closed
                pendingMacPairRequest = nil
            case .pairedDevicesChanged(let devices):
                pairedDevices = devices.map(PairedDevice.init)
            case .clientDiagnosticsChanged(let diagnostics):
                foldHydrangeaClientDiagnostics(diagnostics)
            case .peersChanged(let peers):
                await foldHydrangeaPeerSnapshot(peers)
            case .runnerPresenceChanged(let hostID, let presence):
                await foldHydrangeaRunnerPresence(hostID: hostID, presence: presence)
            case .runnerPresenceRemoved(let hostID):
                await foldHydrangeaRunnerPresenceRemoval(hostID: hostID)
            case .dispatchOutcome(let outcome):
                // Diagnostics only: a matched outcome has already resumed the node-internal
                // waiter that `startDispatchedChat`/`createRemoteProject` is suspended on, so
                // the app must not re-deliver it (that would double-settle the request).
                foldHydrangeaDispatchOutcome(outcome)
            case .appEvent(let peerDeviceID, let message):
                // Layer 1 still retains the opaque body, while the product router gets the same
                // event for accepted/terminal correlation and projection invalidation handling.
                await projectionReceiveAppEvent(message, from: peerDeviceID)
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
            case .settingsChanged(let settings):
                foldHydrangeaSettings(settings)
            case .identityResolved(let hostID):
                verifiedHydrangeaIdentityMemo.hostID = hostID
                verifiedHydrangeaIdentityMemo.checked = true
                verifiedHydrangeaIdentityMemo.fingerprintChecked = false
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

    /// Load after startup reconciliation, when the mutable legacy representation has already won
    /// any downgrade conflict and the settings gate is verified.
    func refreshHydrangeaSettings() async {
        guard let hydrangeaSettingsNodeStore,
              let snapshot = try? await hydrangeaSettingsNodeStore.load()
        else { return }
        foldHydrangeaSettings(snapshot)
    }

    public func applyHydrangeaSettings(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        let node = hydrangeaNode ?? hydrangeaNodeForStart(additionalListeners: [])
        await node.start()
        guard let hydrangeaSettingsNodeStore else {
            throw HydrangeaPersistenceError.notPrepared([.settings])
        }
        let snapshot = try await hydrangeaSettingsNodeStore.apply(patch)
        foldHydrangeaSettings(snapshot)
        return snapshot
    }

    private func foldHydrangeaSettings(_ snapshot: HydrangeaSettingsSnapshot) {
        guard snapshot.revision >= hydrangeaSettings.revision else { return }
        guard snapshot != hydrangeaSettings else { return }
        hydrangeaSettings = snapshot
        hydrangeaFullStorageEnabled = snapshot.storageMode == .all
        hydrangeaSettingsChangedHook?(snapshot)
    }
}

extension AppStore {
    public func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    public func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    public func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    public func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    public func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    public func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
}

// MARK: - Phase 6 dispatch host boundary

extension AppStore: HydrangeaDispatchDelegate, HydrangeaSessionDiagnosticsProviding {
    public func runDispatchedChat(
        _ request: StartChatRequest,
        requestID: String
    ) async -> WireChatStarted {
        await startChatAcknowledged(request, requestID: requestID)
    }

    public func presenceCard() async -> RunnerPresence {
        guard let card = await localRunnerPresence() else {
            preconditionFailure("The AppStore presence builder unexpectedly returned no card")
        }
        return card
    }

    public nonisolated var dispatchStore: any MeshDispatchPersisting {
        hydrangeaDispatchStore
    }

    public func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate] {
        await nodeRebalanceCandidates()
    }

    public func didRebalanceSession(
        _ id: SessionID,
        to hostID: String,
        ackPending: Bool
    ) async {
        await recordNodeRebalance(id, to: hostID, ackPending: ackPending)
    }

    public func hydrangeaSessionDiagnosticsSnapshot() async -> [HydrangeaSessionDiagnostic] {
        await hydrangeaSessionDiagnosticsSnapshotForNode()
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
    /// runs exactly the consumer body the app has always run on a presence change — the app
    /// stays the event consumer while the node owns the presence stream.
    func foldHydrangeaPeerSnapshot(_ snapshot: HydrangeaPeerSnapshot) async {
        let peers = snapshot.peers.map(PeerClient.PeerPresence.init)
        recordMeshPeerChanges(from: meshPeers, to: peers)
        meshPeers = peers
        // Unified projection (design §10.12): every peer's rows, dashboard, capabilities and
        // opaque facets are applied to the one schema-blind store the viewer folds from.
        // `meshPeers` stays populated for its remaining readers, but no surface derives a
        // session row from it any more.
        await projectionFoldPeers(peers, transportGeneration: snapshot.generationID)
        await refreshHydrangeaMirrors()
        trackCloudRunnerDisconnects(peers)
        // No transcript-sync reconcile here: the node's mirror policy is reconciled from this very
        // snapshot inside the client runtime, so folding it here too would run the reconcile twice
        // over one store. The cloud-runner mirror refresh two lines above is an unrelated concept.
    }

    /// Idempotent UI projection of node-owned runner cards. The app remains the rendering mirror;
    /// scheduler side effects stay entirely in the node on this route.
    func foldHydrangeaRunnerPresence(hostID: String, presence: RunnerPresence) async {
        let previous = runnerPresenceByHost[hostID]
        guard previous != presence else { return }
        runnerPresenceByHost[hostID] = presence
        let cap = presence.maxConcurrent.map(String.init) ?? "∞"
        meshDiag(.presence,
            "presence: \(meshHostLabel(hostID)) \(presence.activeSessionCount)/\(cap) active",
            detail: "dispatch \(presence.acceptsMeshDispatch ? "on" : "off")"
                + " · \(presence.projects.count) project(s)"
                + (presence.canCreateProjects ? " · can clone" : ""))
        await refreshHydrangeaMirrors()
    }

    func foldHydrangeaRunnerPresenceRemoval(hostID: String) async {
        guard runnerPresenceByHost.removeValue(forKey: hostID) != nil else { return }
        await refreshHydrangeaMirrors()
    }

    /// Diagnostics only. The node emits this *after* resuming the waiter the corresponding
    /// `startDispatchedChat`/`createRemoteProject` call is suspended on, so the app must not
    /// deliver it anywhere — the app keeps no waiter maps at all.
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

    /// The node owns `PeerClient`, LAN discovery, path monitoring and the presence/address
    /// tasks for this generation, so the app tears down only what it installed in
    /// `nodeClientDidCommit` plus its own cloud-prune bookkeeping. `meshPeers` is cleared by the
    /// node's closing empty peer snapshot.
    func stopHydrangeaNodeOwnedClientSlice() async {
        syncStopRequested = true
        transcriptSyncTicker?.cancel()
        transcriptSyncTicker = nil
        transcriptSyncCoordinator = nil
        cloudTombstonePruneTask?.cancel()
        cloudTombstonePruneTask = nil
        cloudPeerDisconnectedSince = [:]
        hydrangeaNodeClientLease = nil
        lastGossipedRoster = nil
    }
}

extension AppStore: HydrangeaNodeMigrationHook {
    /// The node commits a fresh generation on every transport restart, so this — not
    /// `startSyncServer` — is what keeps `syncHostID`/`syncHost`/`syncPairedStore` current.
    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let snapshot = await hydrangeaNode?.diagnostics.serverSnapshot()
        await foldHydrangeaNode(snapshot: snapshot, lease: lease)
    }

    /// Retains the leased client surface for this generation. Hydrangea replication, its head
    /// observer, its reconcile task and the transcript mirror slice (with its 90 s cadence) all
    /// live inside the node, over the store it borrows from the app.
    func nodeClientDidCommit(_ lease: HydrangeaNodeClientLease) async {
        hydrangeaNodeClientLease = lease
        syncStopRequested = false
        // Mesh dispatch: (re)announce this host's presence card now the mesh is up.
        publishRunnerPresence()
    }

    func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {
        await stopHydrangeaNodeOwnedClientSlice()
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

    public func storageInventory() async -> HydrangeaStorageInventorySnapshot? {
        let capturedAt = Date()
        guard let rows = await hydrangeaStorageInventoryRows() else {
            return HydrangeaStorageInventorySnapshot(
                capturedAt: capturedAt,
                isComplete: false,
                ownedProjectUUIDs: [],
                openProjectUUIDs: [],
                sessions: [])
        }
        func projectUUID(_ projectID: ProjectID) -> UUID {
            UUID(uuidString: projectID.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: projectID.rawValue)
        }

        let owned = Set(rows.projects.map { projectUUID($0.id) })
        var sessions = rows.sessions.map { session in
            HydrangeaStorageInventorySnapshot.Session(
                sessionID: session.id.rawValue,
                projectUUID: projectUUID(session.projectID),
                isOpen: session.id == openSessionID,
                lastActiveAt: session.updatedAt)
        }
        var openProjects = Set(sessions.filter(\.isOpen).map(\.projectUUID))
        // A viewed remote session is absent from the local database inventory. Add its view-state
        // projection explicitly so the project stays protected on the viewing Mac too.
        if let openSessionID, let openSession,
           !sessions.contains(where: { $0.sessionID == openSessionID.rawValue })
        {
            let project = projectUUID(openSession.projectID)
            sessions.append(.init(
                sessionID: openSessionID.rawValue,
                projectUUID: project,
                isOpen: true,
                lastActiveAt: openSession.updatedAt))
            openProjects.insert(project)
        }
        return HydrangeaStorageInventorySnapshot(
            capturedAt: capturedAt,
            isComplete: true,
            ownedProjectUUIDs: owned,
            openProjectUUIDs: openProjects,
            sessions: sessions.sorted { $0.sessionID < $1.sessionID })
    }

    public func retentionInventory() async -> [HydrangeaRetentionProjectInventory] {
        let persistedProjects = (projects + archivedProjects).sorted {
            $0.id.rawValue < $1.id.rawValue
        }
        var rows: [HydrangeaRetentionProjectInventory] = []
        rows.reserveCapacity(persistedProjects.count)
        for project in persistedProjects {
            let projectUUID = UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
            let projectLifecycle: HydrangeaRetentionProjectInventory.Lifecycle =
                project.isArchived ? .archived : .active
            let persistedSessions = await sessions(for: project.id)
            rows.append(.init(
                projectUUID: projectUUID,
                lifecycle: projectLifecycle,
                sessions: persistedSessions.map {
                    .init(
                        sessionID: $0.id.rawValue,
                        lifecycle: ($0.archived || project.isArchived) ? .archived : .active)
                }))
        }
        return rows.sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString }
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
            // The opaque application facets (`com.nucleic.projection` among them) are the product
            // half of unified-projection readiness (§10.7). Dropping them here read as "no peer
            // has ever advertised the facet", which hard-blocks every peer's rows.
            appFacets: peer.appFacets,
            canReceiveSessionTransfer: peer.canReceiveSessionTransfer,
            canAcknowledgeDispatch: peer.canAcknowledgeDispatch,
            canTransferOnRequest: peer.canTransferOnRequest,
            // Both of these had to be folded back too: with the node owning the client, this is
            // the *only* path `meshPeers` is written by, so a capability dropped here reads as
            // "the peer can't do it" everywhere — which is what silently pushed every remote
            // start onto the legacy `startChat` arm even against a peer that answers directly.
            canStartChatDirect: peer.canStartChatDirect,
            canStartChatOnRequestingDevice: peer.canStartChatOnRequestingDevice,
            canResolveProcessStall: peer.canResolveProcessStall,
            // Same argument, one capability at a time: each of these gates a verb the viewer
            // offers on a peer-owned chat, and `canServeUnifiedProjection` is the generic half of
            // the projection readiness gate — an unforwarded `false` there hides the peer's whole
            // sidebar behind an "Update Nucleic" row.
            canSkipToolCall: peer.canSkipToolCall,
            canRevertSession: peer.canRevertSession,
            canStopBackgroundWatches: peer.canStopBackgroundWatches,
            canReleaseLocks: peer.canReleaseLocks,
            canServeTreeApprovals: peer.canServeTreeApprovals,
            canRouteAppMessages: peer.canRouteAppMessages,
            canServeUnifiedProjection: peer.canServeUnifiedProjection,
            hydrangeaStorage: peer.hydrangeaStorage,
            lastError: peer.lastError)
    }
}

/// The app-owned half of the credential mesh. The node owns
/// tombstone merge/record/gossip; this delegate only reads, seals,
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
            CredentialProvider(deviceID: deviceID, tombstones: tombstones).manifest()
        }.value
    }

    public func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        let deviceID = credentialProviderDeviceID
        return await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID, tombstones: tombstones)
                .sealedEnvelope(for: need)
        }.value
    }

    /// A runner mirrored a rotated credential back (`credentialUpdate`).
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        let deviceID = credentialProviderDeviceID
        let landed = await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID, tombstones: tombstones)
                .landUpdate(envelope)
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
    /// resolved, else this device's durable host identity.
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

    func runnerPresenceSnapshot() async -> [String: RunnerPresence] {
        await store?.nodeRunnerPresenceSnapshot() ?? [:]
    }

    func publishRunnerPresence(_ presence: RunnerPresence) async {
        await store?.publishNodeRunnerPresence(presence)
    }

    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] {
        await store?.nodeQueuedDispatchContexts() ?? []
    }

    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async {
        await store?.foldNodeQueuedDispatchResolutions(resolutions)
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
