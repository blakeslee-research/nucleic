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
    var presencePumpTask: Task<Void, Never>?
    /// Replication and transcript mirroring reached from presence. Each is a latest-wins lane, so
    /// a slow heads fetch never holds up the next `.peersChanged`.
    let replicationReconciles = HydrangeaLatestWinsLane<[MeshPeer]>()
    let mirrorReconciles = HydrangeaLatestWinsLane<HydrangeaPeerSnapshot>()
    /// What the last submission to each lane depended on. Presence re-emits on every remote
    /// session update; only a change to these keys is worth another reconcile.
    var lastReplicationKey: HydrangeaReplicationPresenceKey?
    var lastMirrorKey: [HydrangeaMirrorPresenceKey]?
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

/// A serial lane that runs only the newest submitted value: while one run is in flight, later
/// submissions replace each other and the survivor runs next. `submit` is synchronous so the
/// caller's order is the lane's order; an actor hop per submission could reorder them.
final class HydrangeaLatestWinsLane<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (value: Value, run: @Sendable (Value) async -> Void)?
    private var worker: Task<Void, Never>?
    private var closed = false

    func submit(_ value: Value, run: @escaping @Sendable (Value) async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        pending = (value, run)
        guard worker == nil else { return }
        worker = Task { await self.drain() }
    }

    private func drain() async {
        while let next = takePending() {
            await next.run(next.value)
        }
    }

    /// Clears `worker` under the same lock that finds nothing pending, so a submission either
    /// lands before this and is run, or sees no worker and starts one.
    private func takePending() -> (value: Value, run: @Sendable (Value) async -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let next = pending else {
            worker = nil
            return nil
        }
        pending = nil
        return next
    }

    /// Drops anything pending and waits out the run in flight, so nothing reaches a retired
    /// generation after this returns.
    func close() async {
        let worker: Task<Void, Never>? = lock.withLock {
            closed = true
            pending = nil
            return self.worker
        }
        await worker?.value
    }
}

/// The presence fields replication reads: candidates and connection state, the placement
/// roster, and which replication generation they were handed to.
struct HydrangeaReplicationPresenceKey: Equatable {
    struct Peer: Equatable {
        let deviceID: String
        let connected: Bool
        let transport: SyncTransportHint?
        let placement: HydrangeaPlacementPeerAdvertisement
    }

    let replication: ObjectIdentifier?
    let peers: [Peer]

    init(replication: HydrangeaReplicationGeneration?, peers: [MeshPeer]) {
        self.replication = replication.map(ObjectIdentifier.init)
        self.peers = peers.map {
            Peer(
                deviceID: $0.deviceID,
                connected: $0.connected,
                transport: $0.transport,
                placement: $0.hydrangeaPlacementAdvertisement)
        }
    }
}

/// The presence fields `HydrangeaMirrorPolicy` reads: direct-candidate eligibility and each
/// connected peer's session heads.
struct HydrangeaMirrorPresenceKey: Equatable {
    struct Session: Equatable {
        let sessionID: SessionID
        let lastSeq: UInt64
        let revertEpoch: UInt64?
        let archived: Bool
    }

    let deviceID: String
    let connected: Bool
    let transport: SyncTransportHint?
    let sessions: [Session]

    init(_ peer: MeshPeer) {
        deviceID = peer.deviceID
        connected = peer.connected
        transport = peer.transport
        sessions = peer.sessions.map {
            Session(
                sessionID: $0.sessionID,
                lastSeq: $0.lastSeq,
                revertEpoch: $0.revertEpoch,
                archived: $0.archived)
        }
    }
}

extension HydrangeaNode {
    func startCommittedClient(
        server: HydrangeaCommittedServer,
        expectedRevision: UInt64
    ) async {
        let generationID = server.generationID
        guard servingCommittedServer(expectedGenerationID: generationID) != nil,
              desiredRevision == expectedRevision,
              committedClient == nil,
              !Task.isCancelled
        else { return }
        startingClientGenerationID = generationID
        let diagnosticsLog = self.diagnosticsLog
        let nodeClock = serverDependencies.clock
        // The durable runner-presence read starts now, OFF the node actor and the pool, and nothing
        // in this start waits for it: the 1035 launch's read took 16.3 s while it queued behind
        // the node actor and the cooperative pool, and `runtime.start()` (the dial) sat behind
        // it. It lands through `applyPresenceSeed`, a newer-wins merge (`seedRunnerPresence`), and
        // only the first outbound presence publish waits for it, bounded
        // (`presenceSeedPublishBound`). Nothing waits on the app's main actor either (the port's
        // snapshot reads the cast store directly).
        let castPort = serverDependencies.clientDependencies.castMigrationPort
        presenceLiveTouchedHosts = []
        presencePublishedBeforeSeed = false
        presenceSeedGenerationID = generationID
        let laps = nodeStartLaps
        laps?.expectPresenceSeed()
        // The read is KICKED here, synchronously and before any await, on the store's own reader
        // queue (the port's `runnerPresenceSnapshotOnReaderQueue`, GRDB `asyncRead`): it begins
        // whatever the cooperative pool is doing. The 1037 launch's detached task never started
        // for 17.5 s while the durability pass held the pool (SQL 0 ms). The store's `deliver`
        // callback, on that queue, only yields the result into a one-shot stream; the task below
        // awaits the stream, so the pool's one step is the hop after the data exists.
        let (seedReads, seedDelivery) = AsyncStream.makeStream(
            of: HydrangeaRunnerPresenceSeedRead.self)
        let spawned = ContinuousClock().now
        castPort.runnerPresenceSnapshotOnReaderQueue { read in
            seedDelivery.yield(read)
            seedDelivery.finish()
        }
        let kicked = ContinuousClock().now
        presenceSeedTask = Task.detached(priority: .userInitiated) { [weak self] in
            // The read's time is split by stamps taken on the store's reader queue:
            // `client.presenceSeedSchedule` is the spawn to the kick returning (the synchronous
            // dispatch: near 0 whatever the load, by construction), `client.presenceSeedAcquire`
            // the kick returning to the store's read closure starting (the dispatch and the
            // reader acquisition), `client.presenceSeedRead` the SQL inside it, and
            // `client.presenceSeedWait` the total beyond the SQL (the spawn to the read's
            // delivery, minus the SQL). The landing instant is the store's delivery stamp, so
            // `applyPresenceSeed` measures the cooperative hop and the node actor's own queue as
            // `client.presenceSeedHop`.
            var reads = seedReads.makeAsyncIterator()
            let read = await reads.next()
                ?? HydrangeaRunnerPresenceSeedRead(presence: [:], sqlMilliseconds: nil)
            let delivered = read.deliveredAt ?? ContinuousClock().now
            func milliseconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int {
                max(0, HydrangeaNodeStartLaps.milliseconds(from: from, to: to))
            }
            let elapsed = milliseconds(spawned, delivered)
            let sql = min(read.sqlMilliseconds ?? elapsed, elapsed)
            laps?.presenceSeedReturned(
                readMilliseconds: sql,
                waitMilliseconds: elapsed - sql,
                scheduleMilliseconds: milliseconds(spawned, kicked),
                acquireMilliseconds: read.enteredAt.map { milliseconds(kicked, $0) },
                returnedAt: delivered)
            if let self {
                await self.applyPresenceSeed(read.presence, generationID: generationID, laps: laps)
            } else {
                laps?.presenceSeedLanded()
            }
        }
        await server.transports.startRendezvousPublisher { message in
            diagnosticsLog.append(subsystem: .server, message: message, at: nodeClock.now())
        }
        nodeStartLaps?.lap("client.rendezvous")
        await publishClientDiagnostics(
            state: .starting,
            generationID: generationID,
            peerCount: 0,
            lastError: nil)
        nodeStartLaps?.lap("client.starting")

        let discovery: (any HydrangeaLANDiscoveryRuntime)?
        if server.transports.committedTransportIsActive(.lan) {
            discovery = await serverDependencies.clientDependencies.discoveryFactory.makeRuntime(
                generationID)
            await discovery?.start()
        } else {
            discovery = nil
        }
        nodeStartLaps?.lap("client.discovery")

        var config = PeerClient.Config(
            deviceID: server.identity.hostID,
            deviceLabel: server.configuration.hostName,
            releaseChannel: server.configuration.releaseChannel,
            selfKind: server.configuration.selfKind,
            intelligenceProfile: serverDependencies.clientDependencies.intelligenceProfile,
            directEnabled: server.configuration.transports.directPathEnabled,
            mirrorsHydrangea: true,
            // The rule `HydrangeaNodeHostCondition` uses: a `headless` daemon advertises it too.
            alwaysOn: server.configuration.selfKind == .cloud
                || server.configuration.alwaysOnHint,
            // §7.2's sole emit knob, behind the `v2Emit` cutover switch (off by default, which
            // keeps the pre-cutover `defaultOutboundVersion` offer).
            outboundProtocolVersion: HydrangeaCutoverActivation.v2Emit
                ? SyncProtocol.version : SyncProtocol.defaultOutboundVersion,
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
        // True in production; the node's test seam stands in for a build that predates guests.
        config.advertisesCanHoldGuests = advertisesCanHoldGuests
        // Tenancy plan §7.1 (decision s): sent as `WireClientCapabilities.canEnforceGuests`, so a
        // host this node dials gossips it guest roster entries. The same seam as the line above.
        config.advertisesCanEnforceGuests = advertisesCanEnforceGuests
        config.advertisesCanHoldVaultEntries = advertisesCanHoldVaultEntries
        // Bridged direct: a bridged leg rides the direct-path mux, so it follows that setting too.
        config.bridgeEnabled = server.configuration.transports.directPathEnabled
            && BridgePathSetting.enabled()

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
                },
                pathHeartbeat: PeerClient.PathHeartbeatConfig(
                    hub: server.transports.pathHeartbeats,
                    interval: .milliseconds(
                        server.configuration.subSecondDetection.heartbeatMilliseconds)))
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

        nodeStartLaps?.lap("client.runtimeMake")
        await installClientHandlers(runtime, generationID: generationID)
        nodeStartLaps?.lap("client.handlers")
        // Not seeded here any more: the read (spawned at the top of this function) lands whenever
        // the store answers, merged newer-wins by `applyPresenceSeed`, so a slow store never
        // delays `runtime.start()`. This lap is only what remains of the seed on the critical
        // path (near 0 whatever the load); the read's own time is `client.presenceSeedRead`
        // (SQL) and `client.presenceSeedWait` (scheduling).
        nodeStartLaps?.lap("client.presenceSeed")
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
        // Bridged direct (plan §3.3): the host forwards its clients' bridge streams through this
        // client's own non-relay sessions. Cleared when the client stops.
        await server.host.setBridgeUplink(await runtime.bridgeUplink())
        nodeStartLaps?.lap("client.observer")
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

        nodeStartLaps?.lap("client.runtimeStart")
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

        nodeStartLaps?.lap("client.pathMonitor")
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
        nodeStartLaps?.lap("client.transferInstall")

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
        nodeStartLaps?.lap("client.replication")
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
        // Carried-over storage figures, flagged stale, as the producer's own `.running` publish
        // does: the per-project store walk behind a measured publish was 654 ms of the 1034
        // host's node start (`client.durabilityDiagnostics`), and nothing the client serves reads
        // it. The producer's measured follow-up and its 10 s passes publish the real figures.
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: activeDurabilityProducerGenerationID,
            replicationGenerationID: generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil,
            storage: .carryOver)
        nodeStartLaps?.lap("client.durabilityDiagnostics")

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
        nodeStartLaps?.lap("client.mirror")

        // `PeerClient.start()` may have emitted already. Nobody drains its buffered stream until
        // after the commit above, so a half-installed client can never reach app state. Every
        // emission is the complete presence list, so the pump keeps only the newest one: a burst
        // of remote session updates folds into one snapshot rather than a queue of stale ones.
        let latestPresence = AsyncStream<[PeerClient.PeerPresence]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        committed.presencePumpTask = Task {
            for await peers in presenceStream {
                guard !Task.isCancelled else { break }
                latestPresence.continuation.yield(peers)
            }
            latestPresence.continuation.finish()
        }
        committed.presenceTask = Task { [weak self] in
            for await peers in latestPresence.stream {
                guard !Task.isCancelled else { return }
                await self?.receivePeerPresence(peers, generationID: generationID)
            }
        }
        if server.transports.committedTransportIsActive(.lan) {
            // Subscribed before the task starts, so a restart during the first push isn't missed.
            let listenerRestarts = server.transports.listenerRestarts
            committed.lanAddressTask = Task { [weak self] in
                await self?.repushLANAddressWhenAssigned(generationID: generationID)
                // The host rebound a dead LAN listener, maybe on a new port: peers must learn it.
                for await _ in listenerRestarts {
                    guard !Task.isCancelled, let self else { return }
                    await self.repushLANAddressWhenAssigned(generationID: generationID)
                }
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
        nodeStartLaps?.lap("client.pathMonitorStart")
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await publishClientDiagnostics(
            state: .running,
            generationID: generationID,
            peerCount: 0,
            lastError: nil)
        nodeStartLaps?.lap("client.running")
        // Not ordered behind the server-commit follow-up: `nodeClientDidCommit` stores the lease
        // and schedules the presence card (a fire-and-forget task over `localRunnerPresence`,
        // which falls back to the host name until the fold lands); awaiting the fold here would
        // put it back on `start()`'s critical path. When the fold has not landed, this
        // generation is left for the follow-up, which then schedules one presence publication
        // (a card published while `syncHost` was nil must not be the last word), and the laps
        // line counts it as `clientBeforeFold`.
        if serverCommitFoldedGeneration != generationID {
            clientCommittedBeforeFoldGeneration = generationID
            nodeStartLaps?.count("clientBeforeFold")
        }
        await serverDependencies.migrationHook.nodeClientDidCommit(
            HydrangeaNodeClientLease(
                generationID: generationID,
                node: self))
        nodeStartLaps?.lap("client.commitHook")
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
        await installReceivedGrantHandler(runtime, generationID: generationID)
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
        committed.presencePumpTask?.cancel()
        committed.presenceTask?.cancel()
        committed.lanAddressTask?.cancel()
        committed.tailnetAddressTask?.cancel()
        committed.hydrangeaReconcileTask?.cancel()
        await committed.replicationReconciles.close()
        await committed.mirrorReconciles.close()
        await committed.mirrorPolicy?.stop()
        await committed.presencePumpTask?.value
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
        if let server = committedServer, server.generationID == committed.generationID {
            await server.host.setBridgeUplink(nil)
        }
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

    /// Lands the detached durable presence read for `generationID`. A seed for a generation that
    /// is no longer the starting or committed one is dropped (one diagnostics line); otherwise it
    /// is merged newer-wins (`seedRunnerPresence`). Either way the pending marker clears, parked
    /// publishers resume, and a publish that went out before the seed is repeated once. `laps`
    /// is told in the same actor turn (its `Read`/`Wait` were recorded before the hop), so the
    /// start's held laps line prints as soon as the seed is in.
    func applyPresenceSeed(
        _ presence: [String: RunnerPresence],
        generationID: UInt64,
        laps: HydrangeaNodeStartLaps?
    ) {
        // First thing on the node actor: the time since the read returned off it is the hop.
        laps?.presenceSeedEnteredNode()
        defer { laps?.presenceSeedLanded() }
        // A newer generation's seed owns the marker; this one is superseded and just drops.
        guard presenceSeedGenerationID == generationID else {
            diagnosticsLog.append(
                subsystem: .server,
                message: "presence seed for generation \(generationID) dropped: superseded",
                at: serverDependencies.clock.now())
            return
        }
        presenceSeedTask = nil
        presenceSeedGenerationID = nil
        let current = startingClientGenerationID == generationID
            || committedClient?.generationID == generationID
        if current {
            seedRunnerPresence(presence)
        } else {
            diagnosticsLog.append(
                subsystem: .server,
                message: "presence seed for generation \(generationID) dropped: generation ended",
                at: serverDependencies.clock.now())
        }
        let waiters = presenceSeedWaiters
        presenceSeedWaiters = [:]
        for waiter in waiters.values { waiter.resume() }
        if current, presencePublishedBeforeSeed {
            presencePublishedBeforeSeed = false
            // Its own task: the publish hops to the app, and the laps line must not wait on that.
            Task { await publishPresenceNow() }
        }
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
        await diagnostics.replaceDurabilityPeers(peers.map(\.deviceID))
        // Replication and mirroring run on their own lanes: a heads fetch to a slow peer must
        // not delay the next snapshot, which is how a new remote chat reaches the app.
        submitPresenceReplication(peers, committed: committed)
        submitPresenceMirror(committed: committed)
        requestDispatchDrain()
        scheduleRebalanceSweep()
        await publishClientDiagnostics(
            state: .running,
            generationID: generationID,
            peerCount: peers.count,
            lastError: nil)
    }

    private func submitPresenceReplication(
        _ peers: [MeshPeer], committed: HydrangeaCommittedClient
    ) {
        let key = HydrangeaReplicationPresenceKey(
            replication: currentReplicationGeneration, peers: peers)
        guard committed.lastReplicationKey != key else { return }
        committed.lastReplicationKey = key
        let generationID = committed.generationID
        committed.replicationReconciles.submit(peers) { [weak self] peers in
            await self?.reconcilePresenceReplication(peers, generationID: generationID)
        }
    }

    private func reconcilePresenceReplication(
        _ peers: [MeshPeer], generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        let roster = HydrangeaPlacementRosterSnapshot(
            members: peers.map(\.hydrangeaPlacementAdvertisement))
        await durabilityRuntimeBox.replacePlacementRoster(roster)
        guard let replication = currentReplicationGeneration,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        await replication.reconcile(peers)
    }

    private func submitPresenceMirror(committed: HydrangeaCommittedClient) {
        guard let mirrorPolicy = committed.mirrorPolicy,
              let snapshot = peerSnapshot,
              snapshot.generationID == committed.generationID
        else { return }
        let key = snapshot.peers.map(HydrangeaMirrorPresenceKey.init)
        guard committed.lastMirrorKey != key else { return }
        committed.lastMirrorKey = key
        committed.mirrorReconciles.submit(snapshot) { snapshot in
            await mirrorPolicy.reconcile(from: snapshot)
        }
    }

    func publishPeerSnapshot(_ peers: [MeshPeer], generationID: UInt64) {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        nextPeerSequence &+= 1
        let snapshot = HydrangeaPeerSnapshot(
            generationID: generationID,
            sequence: nextPeerSequence,
            peers: peers)
        peerSnapshot = snapshot
        viewChanges.bump()
        eventsContinuation.yield(.peersChanged(snapshot))
    }

    private func publishEmptyPeerSnapshot(generationID: UInt64) async {
        nextPeerSequence &+= 1
        let snapshot = HydrangeaPeerSnapshot(
            generationID: generationID,
            sequence: nextPeerSequence,
            peers: [])
        peerSnapshot = snapshot
        viewChanges.bump()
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
        // T3 backstop (tenancy plan §7.1.2 table F, decision 15): a guest pin is never a
        // durability placement member, whatever kind it declares. Outbound presence holds no
        // guest (Macs never dial one); this list is checked on its own regardless.
        let guests = guestPinIDsFromSnapshot()
        return (peerSnapshot?.peers ?? []).filter { !guests.contains($0.deviceID) }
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
        convergenceService?.noteHeadAdvanced(head, from: deviceID)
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
            canRouteIntelligence: presence.canRouteIntelligence,
            hydrangeaStorage: presence.hydrangeaStorage,
            lastError: presence.lastError,
            dialFailure: presence.dialFailure,
            directOutcome: presence.directOutcome,
            // Canary 1042: dropping this read every peer as "list not received" in the app.
            sessionListReceived: presence.sessionListReceived)
        // Tenancy T4: package marks the node view layer reads from the same snapshot.
        self.dashboardReceived = presence.dashboardReceived
        self.canSyncTranscripts = presence.canSyncTranscripts
    }
}
