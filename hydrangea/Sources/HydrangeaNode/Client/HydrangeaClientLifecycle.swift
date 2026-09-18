import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaTransfer

final class HydrangeaCommittedClient: @unchecked Sendable {
    let generationID: UInt64
    let revision: UInt64
    let runtime: any HydrangeaPeerClientRuntime
    let discovery: (any HydrangeaLANDiscoveryRuntime)?
    let pathMonitor: (any HydrangeaPathMonitorRuntime)?
    let appliedPinPlacementCache = HydrangeaAppliedPinPlacementCache()
    var presenceTask: Task<Void, Never>?
    var lanAddressTask: Task<Void, Never>?
    var tailnetAddressTask: Task<Void, Never>?
    var hydrangeaReconcileTask: Task<Void, Never>?
    var replicationGeneration: HydrangeaReplicationGeneration?
    /// Non-nil only when a `TranscriptMirrorStore` was injected for this generation; every other
    /// route leaves it nil, which is what makes node-side mirroring inert there.
    var mirrorPolicy: HydrangeaMirrorPolicy?

    init(
        generationID: UInt64,
        revision: UInt64,
        runtime: any HydrangeaPeerClientRuntime,
        discovery: (any HydrangeaLANDiscoveryRuntime)?,
        pathMonitor: (any HydrangeaPathMonitorRuntime)?
    ) {
        self.generationID = generationID
        self.revision = revision
        self.runtime = runtime
        self.discovery = discovery
        self.pathMonitor = pathMonitor
    }
}

extension HydrangeaNode {
    func startCommittedClient(
        server: HydrangeaCommittedServer,
        expectedRevision: UInt64
    ) async {
        let generationID = server.generationID
        guard currentCommittedServer(expectedGenerationID: generationID) != nil,
              desiredRevision == expectedRevision,
              committedClient == nil,
              !Task.isCancelled
        else { return }
        startingClientGenerationID = generationID
        let diagnosticsLog = self.diagnosticsLog
        let nodeClock = serverDependencies.clock
        await server.transports.startRendezvousPublisher { message in
            diagnosticsLog.append(subsystem: .server, message: message, at: nodeClock.now())
        }
        await publishClientDiagnostics(
            state: .starting,
            generationID: generationID,
            peerCount: 0,
            lastError: nil)

        let discovery: (any HydrangeaLANDiscoveryRuntime)?
        if server.transports.committedTransportIsActive(.lan) {
            discovery = await serverDependencies.clientDependencies.discoveryFactory.makeRuntime(
                generationID)
            await discovery?.start()
        } else {
            discovery = nil
        }

        let config = PeerClient.Config(
            deviceID: server.identity.hostID,
            deviceLabel: server.configuration.hostName,
            releaseChannel: server.configuration.releaseChannel,
            selfKind: server.configuration.selfKind,
            intelligenceProfile: serverDependencies.clientDependencies.intelligenceProfile,
            directEnabled: server.configuration.transports.directPathEnabled,
            mirrorsHydrangea: true,
            alwaysOn: server.configuration.selfKind == .cloud,
            revokeRelayMembership: { deviceID in
                do { try await server.transports.revokeRelayMembership(deviceID: deviceID) }
                catch {
                    diagnosticsLog.append(
                        subsystem: .server,
                        message: "relay membership revoke failed for \(deviceID): "
                            + error.localizedDescription,
                        at: nodeClock.now())
                }
            })

        let runtime: any HydrangeaPeerClientRuntime
        do {
            runtime = try await serverDependencies.clientDependencies.peerRuntimeFactory
                .makeRuntimeWithStorageAdvertisement(
                generationID,
                server.identity,
                server.store,
                discovery,
                config,
                storageAdvertisement: { [durabilityRuntimeBox] in
                    await durabilityRuntimeBox.withRuntime { runtime in
                        guard let advertisement = await runtime.currentStorageAdvertisement()
                        else { return nil }
                        return toWire(advertisement)
                    } ?? nil
                })
        } catch {
            await discovery?.stop()
            guard clientStartIsCurrent(
                generationID: generationID,
                revision: expectedRevision)
            else { return }
            startingClientGenerationID = nil
            await publishClientDiagnostics(
                state: .off,
                generationID: nil,
                peerCount: 0,
                lastError: HydrangeaNodeFailure(
                    code: .transportFailed,
                    message: "Couldn't construct the Hydrangea mesh client: \(error.localizedDescription)"))
            return
        }

        await installClientHandlers(runtime, generationID: generationID)
        seedRunnerPresence(await serverDependencies.clientDependencies.castMigrationPort
            .runnerPresenceSnapshot())
        guard clientStartIsCurrent(
            generationID: generationID,
            revision: expectedRevision)
        else {
            await runtime.stop()
            await discovery?.stop()
            return
        }

        await runtime.setHydrangeaHeadObserver { [weak self] head, deviceID in
            await self?.receiveNodeOwnedHydrangeaHead(
                head,
                from: deviceID,
                generationID: generationID)
        }

        await runtime.setLocalAddresses(await server.transports.localAddresses(
            identityHostID: server.identity.hostID))
        let presenceStream: AsyncStream<[PeerClient.PeerPresence]>
        do {
            presenceStream = try await runtime.start()
        } catch {
            await runtime.stop()
            await discovery?.stop()
            guard clientStartIsCurrent(
                generationID: generationID,
                revision: expectedRevision)
            else { return }
            startingClientGenerationID = nil
            await publishClientDiagnostics(
                state: .off,
                generationID: nil,
                peerCount: 0,
                lastError: HydrangeaNodeFailure(
                    code: .transportFailed,
                    message: "Couldn't start the Hydrangea mesh client: \(error.localizedDescription)"))
            return
        }

        let pathMonitor = await serverDependencies.clientDependencies.pathMonitorFactory.makeRuntime(
            generationID,
            { [weak self] in
                Task { await self?.clientNetworkPathChanged(generationID: generationID) }
            })
        guard clientStartIsCurrent(
            generationID: generationID,
            revision: expectedRevision)
        else {
            await pathMonitor?.stop()
            await runtime.stop()
            await discovery?.stop()
            return
        }

        let committed = HydrangeaCommittedClient(
            generationID: generationID,
            revision: expectedRevision,
            runtime: runtime,
            discovery: discovery,
            pathMonitor: pathMonitor)
        // Commit point: there must be no suspension between the final guard and publication.
        committedClient = committed
        startingClientGenerationID = nil
        nextPeerSequence = 0
        await serverDependencies.transferTransport.install(
            runtime: runtime, generationID: generationID)

        let replication = HydrangeaReplicationGeneration(
            generationID: generationID,
            runtime: runtime,
            durability: durabilityRuntimeBox,
            isCurrent: { [weak self] generationID in
                await self?.currentCommittedClient(
                    expectedGenerationID: generationID) != nil
            },
            peers: { [weak self] generationID in
                await self?.replicationPeers(generationID: generationID) ?? []
            })
        committed.replicationGeneration = replication
        currentReplicationGeneration = replication
        await replication.activate()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            await replication.retire()
            return
        }
        committed.hydrangeaReconcileTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do { try await self.serverDependencies.clock.sleep(.seconds(90)) }
                catch { return }
                guard !Task.isCancelled else { return }
                await self.periodicHydrangeaReconcile(generationID: generationID)
            }
        }
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: activeDurabilityProducerGenerationID,
            replicationGenerationID: generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil)

        // Transcript mirroring is generation-scoped policy over a borrowed store: constructed only
        // when one was injected, started before presence flows, stopped with the generation.
        if let mirrorStore = serverDependencies.clientDependencies.mirrorStore {
            let policy = HydrangeaMirrorPolicy(
                store: mirrorStore,
                fetch: { sessionID, afterSeq, deviceID in
                    await runtime.fetchTranscript(
                        sessionID, afterSeq: afterSeq, from: deviceID)
                })
            committed.mirrorPolicy = policy
            await policy.start()
        }

        // `PeerClient.start()` may have emitted already. Nobody drains its buffered stream until
        // after the commit above, so a half-installed client can never reach app state.
        committed.presenceTask = Task { [weak self] in
            for await peers in presenceStream {
                guard !Task.isCancelled else { return }
                await self?.receivePeerPresence(peers, generationID: generationID)
            }
        }
        if server.transports.committedTransportIsActive(.lan) {
            committed.lanAddressTask = Task { [weak self] in
                await self?.repushLANAddressWhenAssigned(generationID: generationID)
            }
        }
        if server.transports.committedTransportIsActive(.tailnet) {
            committed.tailnetAddressTask = Task { [weak self] in
                guard let self else { return }
                let stream = await self.serverDependencies.tailnetFactory.statusStream()
                for await status in stream {
                    guard !Task.isCancelled else { return }
                    if status.state == .active {
                        await self.republishLocalAddresses(generationID: generationID)
                    }
                }
            }
        }
        await pathMonitor?.start()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await publishClientDiagnostics(
            state: .running,
            generationID: generationID,
            peerCount: 0,
            lastError: nil)
        await serverDependencies.migrationHook.nodeClientDidCommit(
            HydrangeaNodeClientLease(
                generationID: generationID,
                node: self))
    }

    private func installClientHandlers(
        _ runtime: any HydrangeaPeerClientRuntime,
        generationID: UInt64
    ) async {
        await runtime.setMeshRosterHandler { [weak self] push, deviceID in
            await self?.mergeClientMeshRoster(
                push,
                from: deviceID,
                generationID: generationID)
        }
        await runtime.setRunnerPoolCredentialHandler { [weak self] credential in
            await self?.mergeRunnerPoolCredential(
                credential,
                generationID: generationID)
        }
        await runtime.setCredentialHandlers(
            manifest: { [weak self] in
                await self?.clientCredentialManifest(generationID: generationID)
            },
            seal: { [weak self] need in
                await self?.clientSealCredentials(need, generationID: generationID)
            },
            landUpdate: { [weak self] envelope in
                await self?.clientLandCredentialUpdate(
                    envelope,
                    generationID: generationID)
            },
            landRevocation: { [weak self] tombstones, deviceID in
                await self?.clientLandCredentialRevocation(
                    tombstones,
                    from: deviceID,
                    generationID: generationID)
            })
        // The same sealing path, told which authenticated peer asked — the only one that can
        // answer a recipient-restricted kind (slice-4 §3.3).
        await runtime.setAuthenticatedCredentialSealHandler {
            [weak self] need, deviceID, kind in
            await self?.clientSealCredentials(
                need,
                requestedBy: deviceID,
                kind: kind,
                generationID: generationID)
        }
        // The same landing path, told which authenticated peer pushed — the only one that can land
        // a kind whose aggregate is keyed by its producer (slice-4 §3.2, §6.3).
        await runtime.setAuthenticatedCredentialUpdateHandler {
            [weak self] envelope, deviceID, kind in
            await self?.clientLandCredentialUpdate(
                envelope,
                from: deviceID,
                kind: kind,
                generationID: generationID)
        }
        await runtime.setIntelligenceExecutor { [weak self] request in
            await self?.executeIntelligence(request, generationID: generationID)
                ?? WireIntelligenceResult(
                    id: request.id,
                    error: "Hydrangea client generation is no longer active")
        }
        await runtime.setCastHandlers(
            cursors: { [weak self] in
                await self?.clientCastCursors(generationID: generationID) ?? []
            },
            ingest: { [weak self] event, deviceID in
                await self?.clientIngestCast(
                    event,
                    from: deviceID,
                    generationID: generationID)
            })
        await runtime.setRevertHandler {
            [weak self] sessionID, throughSeq, revertEpoch, deviceID in
            await self?.clientApplyRevert(
                sessionID: sessionID,
                throughSeq: throughSeq,
                revertEpoch: revertEpoch,
                from: deviceID,
                generationID: generationID)
        }
        await runtime.setChatStartedHandler { [weak self] outcome, deviceID in
            await self?.receiveChatStarted(
                outcome,
                from: deviceID,
                generationID: generationID)
        }
        await runtime.setProjectCreatedHandler { [weak self] outcome, deviceID in
            await self?.receiveProjectCreated(
                outcome,
                from: deviceID,
                generationID: generationID)
        }
        await runtime.setAppMessageHandler { [weak self] namespace, body, deviceID in
            await self?.receiveAppMessage(
                namespace: namespace, body: body, from: deviceID,
                generationID: generationID)
        }
    }

    /// Whether app messages are routable over the link this event arrived on, judged against the
    /// peer roster this node publishes. The mesh client applies the authoritative per-connection
    /// gate on the negotiated capability; this is the node's own second check, so an app event
    /// never reaches the embedder over a peer that advertises the bit as off.
    ///
    /// A peer the roster does not know *yet* is not a peer that declined — the roster lands a beat
    /// after the welcome that negotiated the bit — so an unknown peer is left to the mesh gate
    /// rather than dropped here, which would lose the first event of every connection.
    private func routesAppMessages(_ deviceID: String, generationID: UInt64) -> Bool {
        guard peerSnapshot?.generationID == generationID,
              let peer = peerSnapshot?.peers.first(where: { $0.deviceID == deviceID })
        else { return true }
        return peer.canRouteAppMessages
    }

    private func receiveAppMessage(
        namespace: String, body: JSONValue, from deviceID: String, generationID: UInt64
    ) {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        guard routesAppMessages(deviceID, generationID: generationID) else { return }
        eventsContinuation.yield(.appEvent(
            peerDeviceID: deviceID,
            message: HydrangeaAppMessage(namespace: namespace, body: body)))
    }

    func stopCommittedClient(_ committed: HydrangeaCommittedClient) async {
        await serverDependencies.transferTransport.retire(
            generationID: committed.generationID)
        committed.presenceTask?.cancel()
        committed.lanAddressTask?.cancel()
        committed.tailnetAddressTask?.cancel()
        committed.hydrangeaReconcileTask?.cancel()
        await committed.mirrorPolicy?.stop()
        await committed.presenceTask?.value
        await committed.lanAddressTask?.value
        await committed.tailnetAddressTask?.value
        await committed.hydrangeaReconcileTask?.value
        if let replication = committed.replicationGeneration {
            await replication.retire()
            if currentReplicationGeneration === replication {
                currentReplicationGeneration = nil
            }
        }
        await publishDurabilityDiagnostics(
            state: activeDurabilityProducerGenerationID == nil ? .off : .running,
            producerGenerationID: activeDurabilityProducerGenerationID,
            replicationGenerationID: nil,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil)
        await committed.pathMonitor?.stop()
        await committed.discovery?.stop()
        await committed.runtime.stop()
        await publishEmptyPeerSnapshot(generationID: committed.generationID)
        await publishClientDiagnostics(
            state: .off,
            generationID: nil,
            peerCount: 0,
            lastError: nil)
    }

    func currentCommittedClient(
        expectedGenerationID: UInt64? = nil
    ) -> HydrangeaCommittedClient? {
        guard let committedClient,
              committedServer?.generationID == committedClient.generationID,
              committedClient.revision == desiredRevision,
              expectedGenerationID == nil
                || expectedGenerationID == committedClient.generationID
        else { return nil }
        return committedClient
    }

    private func clientStartIsCurrent(generationID: UInt64, revision: UInt64) -> Bool {
        !Task.isCancelled
            && startingClientGenerationID == generationID
            && desiredRevision == revision
            && currentCommittedServer(expectedGenerationID: generationID) != nil
            && committedClient == nil
    }

    private func receivePeerPresence(
        _ presences: [PeerClient.PeerPresence],
        generationID: UInt64
    ) async {
        guard let committed = currentCommittedClient(expectedGenerationID: generationID)
        else { return }
        let peers = presences.map(MeshPeer.init)
        publishPeerSnapshot(peers, generationID: generationID)
        let roster = HydrangeaPlacementRosterSnapshot(
            members: peers.map(\.hydrangeaPlacementAdvertisement))
        await durabilityRuntimeBox.replacePlacementRoster(roster)
        await diagnostics.replaceDurabilityPeers(peers.map(\.deviceID))
        if let replication = currentReplicationGeneration {
            await replication.reconcile(peers)
        }
        if let mirrorPolicy = committed.mirrorPolicy, let snapshot = peerSnapshot {
            await mirrorPolicy.reconcile(from: snapshot)
        }
        requestDispatchDrain()
        scheduleRebalanceSweep()
        await publishClientDiagnostics(
            state: .running,
            generationID: generationID,
            peerCount: peers.count,
            lastError: nil)
    }

    func publishPeerSnapshot(_ peers: [MeshPeer], generationID: UInt64) {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        nextPeerSequence &+= 1
        let snapshot = HydrangeaPeerSnapshot(
            generationID: generationID,
            sequence: nextPeerSequence,
            peers: peers)
        peerSnapshot = snapshot
        eventsContinuation.yield(.peersChanged(snapshot))
    }

    private func publishEmptyPeerSnapshot(generationID: UInt64) async {
        nextPeerSequence &+= 1
        let snapshot = HydrangeaPeerSnapshot(
            generationID: generationID,
            sequence: nextPeerSequence,
            peers: [])
        peerSnapshot = snapshot
        await diagnostics.replaceDurabilityPeers([])
        eventsContinuation.yield(.peersChanged(snapshot))
    }

    private func publishClientDiagnostics(
        state: HydrangeaClientState,
        generationID: UInt64?,
        peerCount: Int,
        lastError: HydrangeaNodeFailure?
    ) async {
        let snapshot = HydrangeaClientDiagnostics(
            state: state,
            generationID: generationID,
            peerCount: peerCount,
            lastError: lastError)
        await diagnostics.replaceClientSnapshot(snapshot)
        eventsContinuation.yield(.clientDiagnosticsChanged(snapshot))
    }

    private func repushLANAddressWhenAssigned(generationID: UInt64) async {
        for _ in 0..<50 {
            guard currentCommittedClient(expectedGenerationID: generationID) != nil,
                  let server = currentCommittedServer(expectedGenerationID: generationID),
                  !Task.isCancelled
            else { return }
            if server.transports.committedLANPort != nil {
                await republishLocalAddresses(generationID: generationID)
                return
            }
            do { try await serverDependencies.clock.sleep(.milliseconds(100)) }
            catch { return }
        }
    }

    func republishLocalAddresses(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID),
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        let addresses = await server.transports.localAddresses(
            identityHostID: server.identity.hostID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await client.runtime.setLocalAddresses(addresses)
        await server.transports.publishRendezvousNow()
    }

    func clientNetworkPathChanged(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID),
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        server.transports.networkPathChanged()
        // DNS-SD route selection is path-sensitive. Recreate local and configured-domain browsers
        // before asking the peer client to re-evaluate its authenticated transport candidates.
        await client.discovery?.restart()
        await client.runtime.networkPathChanged()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await republishLocalAddresses(generationID: generationID)
    }

    func replicationPeers(generationID: UInt64) -> [MeshPeer] {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil,
              peerSnapshot?.generationID == generationID
        else { return [] }
        return peerSnapshot?.peers ?? []
    }

    private func periodicHydrangeaReconcile(generationID: UInt64) async {
        guard let replication = currentReplicationGeneration,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        await replication.reconcile(replicationPeers(generationID: generationID))
    }

    private func receiveNodeOwnedHydrangeaHead(
        _ head: HydrangeaHead,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard let replication = currentReplicationGeneration,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        let peers = replicationPeers(generationID: generationID)
        await replication.observe(head, from: deviceID, peers: peers)
        guard currentReplicationGeneration === replication,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        eventsContinuation.yield(.headAdvanced(head))
    }
}

private func toWire(
    _ advertisement: HydrangeaStorageAdvertisement
) -> WireHydrangeaStoragePresence {
    WireHydrangeaStoragePresence(
        hydrangeaStorageMode: advertisement.role == .all ? .all : .optimize,
        hydrangeaRemainingBudgetBytes: advertisement.advertisedRemainingBytes,
        hydrangeaAcceptsNewPlacements: advertisement.acceptsNewPlacements,
        hydrangeaAlwaysOn: advertisement.alwaysOn)
}

extension MeshPeer {
    /// Storage presence is the conservative placement capability: peers without an advertisement
    /// are ineligible, and only mirror-capable durability nodes produce one.
    /// `MeshPeer` carries no `canMirrorHydrangea`/`alwaysOn` of its own, so presence of the storage
    /// block is the only capability signal available here.
    var hydrangeaPlacementAdvertisement: HydrangeaPlacementPeerAdvertisement {
        let storage = hydrangeaStorage
        return HydrangeaPlacementPeerAdvertisement(
            deviceID: deviceID,
            canMirrorHydrangea: storage != nil,
            allCopies: storage?.hydrangeaStorageMode == .all,
            alwaysOn: storage?.hydrangeaAlwaysOn ?? false,
            acceptsNewPlacements: storage?.hydrangeaAcceptsNewPlacements ?? false,
            advertisedRemainingBytes: storage?.hydrangeaRemainingBudgetBytes)
    }
}

extension MeshPeer {
    init(_ presence: PeerClient.PeerPresence) {
        self.init(
            deviceID: presence.deviceID,
            label: presence.label,
            kind: presence.kind,
            connected: presence.connected,
            transport: presence.transport,
            grantedScope: presence.grantedScope,
            remotePeers: presence.remotePeers,
            sessions: presence.sessions,
            dashboard: presence.dashboard,
            appFacets: presence.appFacets,
            canReceiveSessionTransfer: presence.canReceiveSessionTransfer,
            canAcknowledgeDispatch: presence.canAcknowledgeDispatch,
            canTransferOnRequest: presence.canTransferOnRequest,
            canStartChatDirect: presence.canStartChatDirect,
            canStartChatOnRequestingDevice: presence.canStartChatOnRequestingDevice,
            canResolveProcessStall: presence.canResolveProcessStall,
            canSkipToolCall: presence.canSkipToolCall,
            canRevertSession: presence.canRevertSession,
            canStopBackgroundWatches: presence.canStopBackgroundWatches,
            canReleaseLocks: presence.canReleaseLocks,
            canServeTreeApprovals: presence.canServeTreeApprovals,
            canRouteAppMessages: presence.canRouteAppMessages,
            canServeUnifiedProjection: presence.canServeUnifiedProjection,
            canMaterializeProjects: presence.canMaterializeProjects,
            hydrangeaStorage: presence.hydrangeaStorage,
            lastError: presence.lastError)
    }
}
